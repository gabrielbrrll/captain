import AppKit
import Darwin
import Foundation

enum Status: String {
    case steady = "STEADY", watch = "WATCH", pressure = "PRESSURE"
    var rank: Int { self == .pressure ? 2 : self == .watch ? 1 : 0 }
}

func worst(_ a: Status, _ b: Status) -> Status { a.rank >= b.rank ? a : b }

struct AppInfo {
    let name: String
    let appPid: pid_t?   // PID of the user-facing NSRunningApplication, if any
    var rssMB: Double
    var cpu: Double
    var pids: [Int32]
    let quittable: Bool
}

// MARK: - Dynamic process-name resolution
//
// We resolve raw process names ("Google Chrome Helper", "Cursor Helper (GPU)",
// "com.apple.WebKit.WebContent") to their user-facing app name ("Google Chrome",
// "Cursor", "Safari") at runtime via NSRunningApplication, walking to the parent
// PID for helper subprocesses. Results are cached so we only pay the lookup cost
// the first time we see each process name.

private let nameCacheQ = DispatchQueue(label: "binnacle.namecache")
private var _nameCache: [String: String] = [:]

private func cacheLookup(_ name: String) -> String? {
    nameCacheQ.sync { _nameCache[name] }
}

/// Populate the cache for any unseen process names in `procs`. Cheap on repeat
/// calls (only un-cached names hit the OS).
func refreshNameCache(_ procs: [Proc]) {
    var pending: [(String, String)] = []
    let unknown: [Proc] = nameCacheQ.sync {
        procs.filter { _nameCache[$0.name] == nil }
    }
    for p in unknown {
        if let display = liveLocalizedName(p.pid) {
            pending.append((p.name, display))
        }
    }
    if !pending.isEmpty {
        nameCacheQ.sync { for (k, v) in pending { _nameCache[k] = v } }
    }
}

/// Resolve a live PID to its user-facing app name. Walks to parent PID for
/// helper subprocesses (which never have their own NSRunningApplication).
private func liveLocalizedName(_ pid: Int32) -> String? {
    if let app = NSRunningApplication(processIdentifier: pid),
       let d = app.localizedName, !d.isEmpty { return d }
    if let ppid = parentPid(pid),
       let app = NSRunningApplication(processIdentifier: ppid),
       let d = app.localizedName, !d.isEmpty { return d }
    return nil
}

/// Return the live parent PID of `pid`, or nil if it can't be read.
private func parentPid(_ pid: Int32) -> Int32? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.size
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    let ret = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
    guard ret == 0, size > 0 else { return nil }
    return info.kp_eproc.e_ppid
}

let STATUS_EMOJI: [Status: String] = [.steady: "🟢", .watch: "🟡", .pressure: "🔴"]
let PRESSURE_LABEL = [
    "MEM_PRESSURE": "Memory pressure", "CPU_SUSTAINED": "CPU maxed out",
    "THERMAL_THROTTLE": "Overheating",
    // legacy kinds (older DB rows) still get a friendly label
    "SWAP_PRESSURE": "Swapping to disk", "MEM_LOW": "Low memory",
]
let NONQUIT: Set<String> = ["mds_stores", "mdworker_shared", "WindowServer",
    "kernel_task", "launchd", "loginwindow", "mds", "Python"]

// Static fallback for processes that NSRunningApplication can't resolve — CLI tools
// and emulators that aren't proper app bundles. Everything else (browsers, editors,
// messaging, IDEs, etc.) resolves dynamically at runtime; see refreshNameCache /
// liveLocalizedName above. Adding apps here is a maintenance trap — only add when
// the dynamic path can't possibly work.
private let APP_MAP: [String: (String, String?)] = [
    "claude": ("Claude (CLI)", nil),
    "node": ("Node", nil),
    "qemu-system-aarch64": ("Android emulator", nil),
]

/// Display-only name resolution for callers that don't have a live PID (DB rows,
/// JSON detail blobs in events). Tries the runtime cache first — anything seen
/// alive since launch resolves to its NSRunningApplication.localizedName.
/// Falls back to the static map, then the "* Helper" heuristic, then the raw name.
func appIdentity(_ name: String) -> (display: String, applescript: String?) {
    if let display = cacheLookup(name) { return (display, display) }
    if let m = APP_MAP[name] { return (m.0, m.1) }
    if name.hasPrefix("Firefox") { return ("Firefox", "Firefox") }
    if name.hasPrefix("Google Chrome") { return ("Chrome", "Google Chrome") }
    if name.hasSuffix(" Helper") || name.contains(" Helper (") {
        let base = String(name.components(separatedBy: " Helper")[0])
        return (base, base)
    }
    return (name, nil)
}

/// Aggregate top processes into user-facing apps. For each Proc we look up the
/// live NSRunningApplication (or its parent for helpers) to get both the proper
/// display name AND the PID we can later call .terminate() on for a graceful quit.
func aggregateApps(_ procs: [Proc]) -> [AppInfo] {
    var map: [String: AppInfo] = [:]
    for p in procs {
        let (display, appPid): (String, pid_t?)
        if let app = NSRunningApplication(processIdentifier: p.pid),
           let d = app.localizedName, !d.isEmpty {
            (display, appPid) = (d, p.pid)
        } else if let ppid = parentPid(p.pid),
                  let app = NSRunningApplication(processIdentifier: ppid),
                  let d = app.localizedName, !d.isEmpty {
            (display, appPid) = (d, ppid)
        } else {
            (display, appPid) = (appIdentity(p.name).display, nil)
        }
        if var a = map[display] {
            a.rssMB += p.rssMB; a.cpu += p.cpu; a.pids.append(p.pid); map[display] = a
        } else {
            map[display] = AppInfo(name: display, appPid: appPid,
                rssMB: p.rssMB, cpu: p.cpu, pids: [p.pid],
                quittable: !NONQUIT.contains(display))
        }
    }
    return Array(map.values.sorted { $0.rssMB > $1.rssMB }.prefix(5))
}

func mbStr(_ v: Double) -> String {
    v >= 1024 ? String(format: "%.1f GB", v / 1024) : String(format: "%.0f MB", v)
}

private let CULPRIT_BY = ["CPU_SUSTAINED": "cpu_pct", "THERMAL_THROTTLE": "cpu_pct",
                          "MEM_PRESSURE": "rss_mb", "SWAP_PRESSURE": "rss_mb",
                          "MEM_LOW": "rss_mb"]

final class Engine {
    let cfg: Config
    let store: Store
    private var recentPerCore: [Double] = []
    private var notifyLast: [String: Int] = [:]

    init(store: Store, cfg: Config) { self.store = store; self.cfg = cfg }

    /// Map the OS memory-pressure level (1/2/4) to our status — the source of truth.
    func memStatus(_ level: Int) -> Status {
        level >= 4 ? .pressure : level >= 2 ? .watch : .steady
    }

    func status(_ s: Sample) -> Status {
        var st = memStatus(s.memPressure)
        let perCore = (s.load1 ?? 0) / Double(Metrics.ncpu)
        if perCore >= cfg.loadCritPerCore { st = worst(st, .pressure) }
        else if perCore >= cfg.loadWarnPerCore { st = worst(st, .watch) }
        if s.thermalLimit < cfg.thermalWarn { st = worst(st, .watch) }
        return st
    }

    /// Health key for a gauge row's tint.
    func gaugeHealth(_ key: String, _ s: Sample) -> String {
        switch key {
        case "memory", "swap":
            return s.memPressure >= 4 ? "crit" : s.memPressure >= 2 ? "warn" : "good"
        case "cpu":
            let pc = (s.load1 ?? 0) / Double(Metrics.ncpu)
            return pc >= cfg.loadCritPerCore ? "crit" : pc >= cfg.loadWarnPerCore ? "warn" : "good"
        case "power":
            return s.thermalLimit < cfg.thermalWarn ? "warn" : "good"
        default: return "good"
        }
    }

    func evaluate(_ s: Sample) {
        refreshNameCache(s.procs)
        let top = Metrics.topProcs(s.procs).prefix(6).map {
            ["name": $0.name, "rss_mb": $0.rssMB, "cpu_pct": $0.cpu] as [String: Any]
        }
        func fire(_ kind: String, _ sev: String, _ extra: [String: Any]) {
            var detail = extra; detail["top"] = top
            let json = (try? JSONSerialization.data(withJSONObject: detail))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            store.insertEvent(s.ts, kind, sev, json)
            if sev == "crit" { maybeNotify(kind, s.ts, Array(top)) }
        }

        // memory — driven entirely by the OS pressure level (RAM-size independent)
        let memExtra: [String: Any] = ["swap_used_mb": s.swapUsedMB, "free_pct": s.freePct ?? 0]
        if s.memPressure >= 4 { fire("MEM_PRESSURE", "crit", memExtra) }
        else if s.memPressure >= 2 { fire("MEM_PRESSURE", "warn", memExtra) }

        if s.thermalLimit < cfg.thermalWarn {
            fire("THERMAL_THROTTLE", "warn", ["thermal_limit_pct": s.thermalLimit])
        }

        let perCore = (s.load1 ?? 0) / Double(Metrics.ncpu)
        recentPerCore.append(perCore)
        if recentPerCore.count > 3 { recentPerCore.removeFirst() }
        if recentPerCore.count >= 3 {
            if recentPerCore.allSatisfy({ $0 >= cfg.loadCritPerCore }) {
                fire("CPU_SUSTAINED", "crit", ["per_core": perCore])
            } else if recentPerCore.allSatisfy({ $0 >= cfg.loadWarnPerCore }) {
                fire("CPU_SUSTAINED", "warn", ["per_core": perCore])
            }
        }
    }

    private func maybeNotify(_ kind: String, _ ts: Int, _ top: [[String: Any]]) {
        guard cfg.notificationsEnabled,
              ts - (notifyLast[kind] ?? 0) >= cfg.notifyThrottleSec else { return }
        notifyLast[kind] = ts
        let who = top.prefix(3).map { appIdentity(($0["name"] as? String) ?? "?").display }
            .joined(separator: ", ")
        let text: (String, String)
        switch kind {
        case "MEM_PRESSURE": text = ("Binnacle — memory pressure", "Memory is critical. Heaviest: \(who)")
        case "CPU_SUSTAINED": text = ("Binnacle — CPU pinned", "CPU maxed for minutes. Heaviest: \(who)")
        case "THERMAL_THROTTLE": text = ("Binnacle — thermal throttle", "CPU throttling on heat.")
        default: text = ("Binnacle", kind)
        }
        Notify.send(text.0, text.1)
    }

    func verdict(_ s: Sample, _ st: Status) -> String {
        let free = s.freePct ?? 100
        let swapGB = s.swapUsedMB / 1024
        let perCore = (s.load1 ?? 0) / Double(Metrics.ncpu)
        let procs = s.procs
        let topMem = procs.max { $0.rssMB < $1.rssMB }.map { appIdentity($0.name).display } ?? "?"
        let topCPU = procs.max { $0.cpu < $1.cpu }.map { appIdentity($0.name).display } ?? "?"
        switch st {
        case .pressure:
            if s.memPressure >= 4 {
                return String(format: "Pressure — memory critical, swap %.1f GB · %@", swapGB, topMem)
            }
            if perCore >= cfg.loadCritPerCore { return "Pressure — CPU pinned by \(topCPU)" }
            return "Pressure — CPU throttling on heat"
        case .watch:
            if s.memPressure >= 2 {
                return String(format: "Watch — memory tight, swap %.1f GB (%@)", swapGB, topMem)
            }
            if perCore >= cfg.loadWarnPerCore {
                return String(format: "Watch — CPU busy (%.1f/core, %@)", perCore, topCPU)
            }
            return "Watch — running warm"
        case .steady:
            return String(format: "All clear — %.0f%% RAM free", free)
        }
    }

    /// Apps that haven't been foreground in the window but are sitting on memory.
    /// Filters out unquittable system processes; aggregates by friendly app name.
    func idleHoarders(sinceSeconds: Int, minRssMB: Double = 200, topN: Int = 5)
        -> [(name: String, avg: Double, max: Double)] {
        var byApp: [String: (avg: Double, max: Double)] = [:]
        for h in store.idleHoarders(sinceSeconds: sinceSeconds, minRssMB: minRssMB) {
            let id = appIdentity(h.name)
            if NONQUIT.contains(id.display) { continue }
            let cur = byApp[id.display] ?? (avg: 0, max: 0)
            byApp[id.display] = (avg: cur.avg + h.avg, max: max(cur.max, h.max))
        }
        return byApp.map { (name: $0.key, avg: $0.value.avg, max: $0.value.max) }
            .filter { $0.avg >= minRssMB }
            .sorted { $0.avg > $1.avg }
            .prefix(topN)
            .map { $0 }
    }

    /// Apps that autostart and stay resident without ever being used in the window.
    /// Filters system processes; aggregates by friendly app name.
    func autoStartHoarders(sinceSeconds: Int, minRssMB: Double = 200,
                           minPresenceFrac: Double = 0.5, topN: Int = 5)
        -> [(name: String, avg: Double, presence: Double)] {
        var byApp: [String: (avg: Double, presence: Double)] = [:]
        for h in store.autoStartHoarders(sinceSeconds: sinceSeconds,
                                         minRssMB: minRssMB,
                                         minPresenceFrac: minPresenceFrac) {
            let id = appIdentity(h.name)
            if NONQUIT.contains(id.display) { continue }
            let cur = byApp[id.display] ?? (avg: 0, presence: 0)
            byApp[id.display] = (avg: cur.avg + h.avg, presence: max(cur.presence, h.presence))
        }
        return byApp.map { (name: $0.key, avg: $0.value.avg, presence: $0.value.presence) }
            .filter { $0.avg >= minRssMB }
            .sorted { $0.avg > $1.avg }
            .prefix(topN)
            .map { $0 }
    }

    func culprits(_ kind: String, sinceSeconds: Int, topN: Int = 3) -> [(String, Int, Int)] {
        let by = CULPRIT_BY[kind] ?? "rss_mb"
        var counts: [String: Int] = [:]
        var total = 0
        for blob in store.eventDetails(kind: kind, sinceSeconds: sinceSeconds) {
            guard let d = blob.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let top = obj["top"] as? [[String: Any]], !top.isEmpty else { continue }
            let lead = top.max { ($0[by] as? Double ?? 0) < ($1[by] as? Double ?? 0) }
            let name = appIdentity((lead?["name"] as? String) ?? "?").display
            counts[name, default: 0] += 1
            total += 1
        }
        guard total > 0 else { return [] }
        return counts.sorted { $0.value > $1.value }.prefix(topN).map {
            ($0.key, $0.value, Int((Double($0.value) / Double(total) * 100).rounded()))
        }
    }

    /// Tips generated entirely from the user's own data — no hardcoded app names
    /// (except mds_stores, a universal macOS process).
    func tips(_ s: Sample, _ apps: [AppInfo],
              _ crashes: [(process: String, kind: String, count: Int)],
              diskFreeGB: Double?) -> [String] {
        var out: [String] = []
        var named = Set<String>()

        if let g = diskFreeGB, g < 15 {
            out.append(String(format: "Free up disk (only %.0f GB left)", g))
        }
        if let top = apps.first, top.rssMB >= 2048 {
            named.insert(top.name)
            // many-process apps (browsers, editors) reclaim more from a restart than a quit
            let verb = top.pids.count >= 10 ? "Restart" : "Quit"
            out.append("\(verb) \(top.name) — frees \(mbStr(top.rssMB))")
        }
        if let cpu = culprits("CPU_SUSTAINED", sinceSeconds: 86400, topN: 1).first,
           !named.contains(cpu.0) {
            named.insert(cpu.0)
            out.append("\(cpu.0) drove most CPU spikes — close it when idle")
        }
        if culprits("MEM_PRESSURE", sinceSeconds: 86400, topN: 3).contains(where: { $0.0 == "mds_stores" })
            || culprits("CPU_SUSTAINED", sinceSeconds: 86400, topN: 3).contains(where: { $0.0 == "mds_stores" }) {
            out.append("Spotlight is indexing — exclude build folders if it persists")
        }
        if let c = crashes.first, c.count >= 5 {
            out.append("\(String(c.process.prefix(18))) crashes often — reinstall it")
        }
        if out.isEmpty && s.memPressure >= 2 {
            out.append("Under memory pressure — quit your heaviest app above")
        }
        if out.isEmpty { out.append("Looking healthy — nothing to optimize right now") }
        return Array(out.prefix(4))
    }
}

func diskFreeGB() -> Double? {
    guard let v = try? FileManager.default.attributesOfFileSystem(forPath: "/")[.systemFreeSize]
        as? NSNumber else { return nil }
    return v.doubleValue / 1e9
}
