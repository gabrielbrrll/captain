import AppKit
import Darwin
import Foundation
import IOKit.ps

struct Proc {
    let pid: Int32
    let rssMB: Double
    let cpu: Double
    let name: String
}

struct Sample {
    let ts: Int
    let freePct: Double?
    let swapUsedMB: Double
    let swapTotalMB: Double
    let pageoutRate: Double?
    let memPressure: Int        // macOS native: 1 normal, 2 warning, 4 critical
    let load1: Double?
    let cpuPct: Double?
    let thermalLimit: Int
    let onBattery: Bool
    let battPct: Int?
    let foreground: String?
    let procs: [Proc]
}

/// Memory/swap/CPU/battery/pressure come from native Mach/sysctl/IOKit (no spawn).
/// Per-process data still uses `ps` — it's the only way to see ALL processes
/// (libproc can't inspect root-owned daemons like mds_stores/WindowServer).
/// Thermal uses `pmset` throttled to ~30s since it changes slowly.
enum Metrics {
    private static var lastPageouts = -1
    private static var lastPageoutsTS = 0
    private static var prevCPU: (u: UInt64, s: UInt64, i: UInt64, n: UInt64)?
    private static var cachedThermal = 100
    private static var thermalTS = 0

    static func run(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func sysctlInt(_ name: String) -> Int {
        var size = 0
        if sysctlbyname(name, nil, &size, nil, 0) != 0 { return 0 }
        if size == 8 {
            var v: Int64 = 0
            if sysctlbyname(name, &v, &size, nil, 0) == 0 { return Int(v) }
        } else if size == 4 {
            var v: Int32 = 0
            if sysctlbyname(name, &v, &size, nil, 0) == 0 { return Int(v) }
        }
        return 0
    }

    static let memSize = sysctlInt("hw.memsize")
    static let ncpu = max(sysctlInt("hw.ncpu"), 1)

    private static func match(_ pattern: String, _ text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let r = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, range: r), m.numberOfRanges > 1,
              let g = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[g])
    }

    // MARK: native collectors

    private static func memory(_ now: Int) -> (Double?, Double?) {
        let host = mach_host_self()
        var pageSize: vm_size_t = 0
        host_page_size(host, &pageSize)
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        var vm = vm_statistics64_data_t()
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS, memSize > 0 else { return (nil, nil) }
        let avail = UInt64(vm.free_count) + UInt64(vm.inactive_count)
            + UInt64(vm.speculative_count) + UInt64(vm.purgeable_count)
        let freePct = (Double(avail) * Double(pageSize) / Double(memSize) * 100 * 10)
            .rounded() / 10
        var rate: Double? = nil
        let pageouts = Int(vm.pageouts)
        if lastPageouts >= 0 {
            let dt = max(now - lastPageoutsTS, 1)
            rate = (Double(max(pageouts - lastPageouts, 0)) / Double(dt) * 10).rounded() / 10
        }
        lastPageouts = pageouts
        lastPageoutsTS = now
        return (freePct, rate)
    }

    private static func swap() -> (Double, Double) {
        var xsw = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &xsw, &size, nil, 0) == 0 else { return (0, 0) }
        return (Double(xsw.xsu_used) / 1_048_576, Double(xsw.xsu_total) / 1_048_576)
    }

    private static func load1() -> Double? {
        var lp = [Double](repeating: 0, count: 3)
        return getloadavg(&lp, 3) > 0 ? (lp[0] * 100).rounded() / 100 : nil
    }

    /// System-wide busy % from HOST_CPU_LOAD_INFO tick deltas (nil on first call).
    private static func cpuTotal() -> Double? {
        let host = mach_host_self()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        var info = host_cpu_load_info_data_t()
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let u = UInt64(info.cpu_ticks.0), s = UInt64(info.cpu_ticks.1)
        let i = UInt64(info.cpu_ticks.2), n = UInt64(info.cpu_ticks.3)
        defer { prevCPU = (u, s, i, n) }
        guard let p = prevCPU else { return nil }
        let busy = (u &- p.u) &+ (s &- p.s) &+ (n &- p.n)
        let total = busy &+ (i &- p.i)
        guard total > 0 else { return nil }
        return (Double(busy) / Double(total) * 100 * 10).rounded() / 10
    }

    /// Per-process via `ps` (sees all processes incl. root daemons).
    private static func procs() -> [Proc] {
        let out = run("/bin/ps", ["-axro", "pid=,rss=,%cpu=,comm="])
        var procs: [Proc] = []
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4, let pid = Int32(parts[0]),
                  let rssKB = Double(parts[1]), let cpu = Double(parts[2]) else { continue }
            let name = (String(parts[3]) as NSString).lastPathComponent
            procs.append(Proc(pid: pid, rssMB: (rssKB / 1024 * 10).rounded() / 10,
                              cpu: cpu, name: name))
        }
        return procs
    }

    private static func thermal(_ now: Int) -> Int {
        if now - thermalTS < 30 { return cachedThermal }
        let out = run("/usr/bin/pmset", ["-g", "therm"])
        cachedThermal = Int(match(#"CPU_Speed_Limit\s*=\s*(\d+)"#, out) ?? "100") ?? 100
        thermalTS = now
        return cachedThermal
    }

    private static func battery() -> (Bool, Int?) {
        guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef],
              !list.isEmpty else { return (false, nil) }
        for src in list {
            if let d = IOPSGetPowerSourceDescription(snap, src)?.takeUnretainedValue()
                as? [String: Any] {
                let pct = d[kIOPSCurrentCapacityKey] as? Int
                let onBatt = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSBatteryPowerValue
                return (onBatt, pct)
            }
        }
        return (false, nil)
    }

    private static func foreground() -> String? {
        NSWorkspace.shared.frontmostApplication?.localizedName
    }

    private static func memoryPressure() -> Int {
        let v = sysctlInt("kern.memorystatus_vm_pressure_level")
        return v == 0 ? 1 : v
    }

    static func topProcs(_ procs: [Proc], rssN: Int = 8, cpuN: Int = 5) -> [Proc] {
        let byRSS = procs.sorted { $0.rssMB > $1.rssMB }.prefix(rssN)
        let byCPU = procs.sorted { $0.cpu > $1.cpu }.prefix(cpuN)
        var seen = Set<Int32>()
        var out: [Proc] = []
        for p in byRSS + byCPU where !seen.contains(p.pid) {
            seen.insert(p.pid); out.append(p)
        }
        return out
    }

    static func collect() -> Sample {
        let now = Int(Date().timeIntervalSince1970)
        let (freePct, rate) = memory(now)
        let (swapUsed, swapTotal) = swap()
        let (onBatt, batt) = battery()
        return Sample(ts: now, freePct: freePct, swapUsedMB: swapUsed,
                      swapTotalMB: swapTotal, pageoutRate: rate,
                      memPressure: memoryPressure(), load1: load1(),
                      cpuPct: cpuTotal(), thermalLimit: thermal(now), onBattery: onBatt,
                      battPct: batt, foreground: foreground(), procs: procs())
    }
}
