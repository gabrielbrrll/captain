import Foundation

enum Status: String {
    case steady = "STEADY", watch = "WATCH", pressure = "PRESSURE"
    var rank: Int { self == .pressure ? 2 : self == .watch ? 1 : 0 }
}

func worst(_ a: Status, _ b: Status) -> Status { a.rank >= b.rank ? a : b }

struct AppInfo {
    let name: String
    let applescript: String?
    var rssMB: Double
    var cpu: Double
    var pids: [Int32]
    let quittable: Bool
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

// process basename -> (friendly name, AppleScript name or nil). Cosmetic only:
// anything not listed falls back to its real process name.
private let APP_MAP: [String: (String, String?)] = [
    "plugin-container": ("Firefox", "Firefox"), "firefox": ("Firefox", "Firefox"),
    "Firefox": ("Firefox", "Firefox"),
    "Google Chrome Helper": ("Chrome", "Google Chrome"),
    "Google Chrome": ("Chrome", "Google Chrome"),
    "Safari": ("Safari", "Safari"), "com.apple.WebKit.WebContent": ("Safari", "Safari"),
    "com.apple.dt.SKAgent": ("Xcode", "Xcode"), "Xcode": ("Xcode", "Xcode"),
    "qemu-system-aarch64": ("Android emulator", nil),
    "claude": ("Claude (CLI)", nil), "node": ("Node", nil),
    "Code Helper": ("VS Code", "Visual Studio Code"),
    "Discord": ("Discord", "Discord"), "Obsidian": ("Obsidian", "Obsidian"),
    "Slack": ("Slack", "Slack"), "Spotify": ("Spotify", "Spotify"),
    "Ghostty": ("Ghostty", "Ghostty"), "Mail": ("Mail", "Mail"),
    "Photos": ("Photos", "Photos"), "Final Cut Pro": ("Final Cut Pro", "Final Cut Pro"),
    "TGOnDeviceInferenceProviderService": ("Telegram AI", nil),
    "Telegram": ("Telegram", "Telegram"),
]

func appIdentity(_ name: String) -> (display: String, applescript: String?) {
    if let m = APP_MAP[name] { return (m.0, m.1) }
    if name.hasPrefix("Firefox") { return ("Firefox", "Firefox") }
    if name.hasPrefix("Google Chrome") { return ("Chrome", "Google Chrome") }
    if name.hasSuffix(" Helper") || name.contains(" Helper (") {
        let base = String(name.components(separatedBy: " Helper")[0])
        return (base, base)
    }
    return (name, nil)
}

func aggregateApps(_ procs: [Proc]) -> [AppInfo] {
    var map: [String: AppInfo] = [:]
    for p in procs {
        let id = appIdentity(p.name)
        if var a = map[id.display] {
            a.rssMB += p.rssMB; a.cpu += p.cpu; a.pids.append(p.pid); map[id.display] = a
        } else {
            map[id.display] = AppInfo(name: id.display, applescript: id.applescript,
                rssMB: p.rssMB, cpu: p.cpu, pids: [p.pid],
                quittable: !NONQUIT.contains(id.display))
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
