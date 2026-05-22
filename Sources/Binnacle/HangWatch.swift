import Foundation

/// Scans ~/Library/Logs/DiagnosticReports for crash / hang / spin / jetsam reports
/// and records them — mirror of the Python hangwatch.
enum HangWatch {
    static let reportDir = (NSHomeDirectory() as NSString)
        .appendingPathComponent("Library/Logs/DiagnosticReports")
    static let legacyExts = ["hang", "spin", "cpu_resource", "wakeups_resource", "diag"]

    private static func classify(_ name: String, _ bugType: String) -> String? {
        let n = name.lowercased()
        if n.hasPrefix("jetsamevent") || bugType == "198" || bugType == "298" { return "MEM_KILL" }
        if n.contains("wakeup") { return "WAKEUPS" }
        if n.contains("cpu_resource") || n.contains("cpu-resource") { return "CPU_RESOURCE" }
        if n.contains("spin") { return "SPIN" }
        if n.contains("hang") || bugType == "142" || bugType == "188" { return "HANG" }
        if ["309", "109", "385", "?"].contains(bugType) { return "CRASH" }
        return nil
    }

    private static func parse(_ path: String) -> (process: String, durMs: Int?, kind: String)? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let base = (path as NSString).lastPathComponent
        if path.hasSuffix(".ips") {
            guard let nl = text.firstIndex(of: "\n") else { return nil }
            let headerStr = String(text[text.startIndex..<nl])
            guard let hd = headerStr.data(using: .utf8),
                  let header = try? JSONSerialization.jsonObject(with: hd) as? [String: Any]
            else { return nil }
            let bugType = "\(header["bug_type"] ?? "?")"
            guard let kind = classify(base, bugType) else { return nil }
            let body = (try? JSONSerialization.jsonObject(
                with: Data(text[text.index(after: nl)...].utf8))) as? [String: Any]
            var dur: Double? = (body?["duration"] as? NSNumber)?.doubleValue
            if dur == nil, let m = firstMatch(#""duration"\s*:\s*([\d.]+)"#, text) { dur = Double(m) }
            let process = (header["app_name"] as? String) ?? (header["name"] as? String)
                ?? (body?["procName"] as? String) ?? base.components(separatedBy: "-").first ?? base
            let durMs = dur.map { $0 < 1000 ? Int($0 * 1000) : Int($0) }
            return (process, durMs, kind)
        }
        // legacy plain-text
        let process = firstMatch(#"(?m)^(?:Process|Command):\s+(.+?)(?:\s+\[|\s*$)"#, text) ?? base
        let ext = (path as NSString).pathExtension
        let kind = ["hang": "HANG", "spin": "SPIN", "cpu_resource": "CPU_RESOURCE",
                    "wakeups_resource": "WAKEUPS", "diag": "RESOURCE"][ext] ?? "HANG"
        return (process, nil, kind)
    }

    static func scan(_ store: Store) {
        let fm = FileManager.default
        for dir in [reportDir, (reportDir as NSString).appendingPathComponent("Retired")] {
            guard let files = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for f in files where f.hasSuffix(".ips") || legacyExts.contains((f as NSString).pathExtension) {
                let path = (dir as NSString).appendingPathComponent(f)
                guard let p = parse(path) else { continue }
                let ts = ((try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date)
                    .map { Int($0.timeIntervalSince1970) } ?? Int(Date().timeIntervalSince1970)
                if store.insertHang(ts: ts, process: p.process, durationMs: p.durMs,
                                    path: path, kind: p.kind) {
                    let sev = p.kind == "MEM_KILL" ? "crit" : "warn"
                    let detail: [String: Any] = ["process": p.process,
                                                 "duration_ms": p.durMs as Any]
                    let json = (try? JSONSerialization.data(withJSONObject: detail))
                        .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                    store.insertEvent(ts, p.kind, sev, json)
                }
            }
        }
    }

    private static func firstMatch(_ pattern: String, _ text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let r = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, range: r), m.numberOfRanges > 1,
              let g = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[g])
    }
}
