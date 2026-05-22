import Foundation

/// Weekly markdown report — mirror of the Python digest.py.
enum Digest {
    static let dir: String = {
        let d = (NSHomeDirectory() as NSString).appendingPathComponent(".local/share/binnacle/digests")
        try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        return d
    }()

    static let advice = [
        "SWAP_PRESSURE": "Memory is overcommitted and the Mac is paging to disk (the usual cause of beachballs). Close or pause the heaviest apps when you don't need them at once.",
        "MEM_LOW": "Free memory ran low. Quitting one heavy app frees headroom.",
        "CPU_SUSTAINED": "CPU stayed saturated for several minutes. Identify the process below; if it isn't a build you started, investigate it.",
        "THERMAL_THROTTLE": "The CPU was throttled by heat. Check ventilation and runaway processes.",
    ]

    static func humanMin(_ m: Int) -> String {
        m < 60 ? "\(m)m" : (m % 60 == 0 ? "\(m / 60)h" : "\(m / 60)h \(m % 60)m")
    }

    static func build(_ store: Store, _ engine: Engine, sinceSeconds: Int) -> String {
        let days = sinceSeconds / 86400
        var out: [String] = []
        let n = store.scalarInt("SELECT COUNT(*) FROM samples WHERE ts>=?;",
                                Int(Date().timeIntervalSince1970) - sinceSeconds)
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH:mm"
        out.append("# Binnacle digest — \(df.string(from: Date()))")
        out.append("")
        out.append("Window: last \(days) day\(days == 1 ? "" : "s")  ·  \(n) samples")
        out.append("")

        if n == 0 {
            out.append("_No samples yet — the monitor needs to run for a while first._")
            return out.joined(separator: "\n")
        }

        // summary
        let trouble = store.trouble(sinceSeconds: sinceSeconds)
        let crashes = store.crashes(sinceSeconds: sinceSeconds)
        out.append("## Summary")
        out.append("")
        if trouble.isEmpty {
            out.append("- No resource-pressure events. Clean window.")
        } else {
            for tr in trouble {
                let label = PRESSURE_LABEL[tr.kind] ?? tr.kind
                out.append("- **\(label)**: \(humanMin(tr.total))"
                    + (tr.crit > 0 ? " (\(tr.crit) severe)" : ""))
            }
        }
        if !crashes.isEmpty {
            out.append("- Crashes/hangs recorded: **\(crashes.reduce(0) { $0 + $1.count })**")
        }
        out.append("")

        // heaviest by average memory
        out.append("## Heaviest processes (by avg memory)")
        out.append("")
        out.append("| process | avg RSS | peak RSS | avg CPU |")
        out.append("|---|--:|--:|--:|")
        for h in store.heaviestAvg(sinceSeconds: sinceSeconds) {
            out.append(String(format: "| %@ | %.0f MB | %.0f MB | %.1f%% |",
                              h.name, h.avg, h.max, h.cpu))
        }
        out.append("")

        // crashes
        if !crashes.isEmpty {
            out.append("## Crashes & hangs")
            out.append("")
            for c in crashes { out.append("- **\(c.process)** — \(c.kind) ×\(c.count)") }
            out.append("")
        }

        // recommendations
        out.append("## Recommendations")
        out.append("")
        let kinds = trouble.map { $0.kind }.filter { advice[$0] != nil }
        if kinds.isEmpty {
            out.append("Nothing to flag — usage stayed within limits.")
        } else {
            for kind in kinds {
                out.append("### \(PRESSURE_LABEL[kind] ?? kind)")
                out.append(advice[kind] ?? "")
                let cul = engine.culprits(kind, sinceSeconds: sinceSeconds)
                if !cul.isEmpty {
                    out.append("")
                    out.append("_Main driver: " + cul.map { "\($0.0) (\($0.2)%)" }
                        .joined(separator: ", ") + "_")
                }
                out.append("")
            }
        }
        return out.joined(separator: "\n")
    }

    /// Build, write to disk, return the file path.
    @discardableResult
    static func write(_ store: Store, _ engine: Engine, sinceSeconds: Int = 7 * 86400) -> String {
        let md = build(store, engine, sinceSeconds: sinceSeconds)
        let df = DateFormatter(); df.dateFormat = "yyyy-'W'ww"
        let path = (dir as NSString).appendingPathComponent(df.string(from: Date()) + ".md")
        try? md.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }
}
