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

        // summary with week-over-week deltas
        let trouble = store.trouble(sinceSeconds: sinceSeconds)
        let prev = Dictionary(uniqueKeysWithValues:
            store.trouble(sinceSeconds: sinceSeconds, offsetSeconds: sinceSeconds)
                .map { ($0.kind, $0.total) })
        let crashes = store.crashes(sinceSeconds: sinceSeconds)
        let hoarders = engine.idleHoarders(sinceSeconds: sinceSeconds, topN: 8)
        let autostart = engine.autoStartHoarders(sinceSeconds: sinceSeconds, topN: 8)

        // ---- Do this now ----
        // Top 4 concrete actions ranked by impact. De-duped by app name so we don't
        // tell you to both quit and restart the same thing.
        var actions: [String] = []
        var named = Set<String>()
        for tr in trouble {
            guard actions.count < 4,
                  let top = engine.culprits(tr.kind, sinceSeconds: sinceSeconds, topN: 1).first,
                  !named.contains(top.0) else { continue }
            named.insert(top.0)
            let label = PRESSURE_LABEL[tr.kind] ?? tr.kind
            actions.append("**Restart \(top.0)** — drove \(top.2)% of \(label.lowercased()) events.")
        }
        for h in hoarders where actions.count < 4 && !named.contains(h.name) {
            named.insert(h.name)
            actions.append("**Quit \(h.name)** — \(mbStr(h.avg)) idle, never used in \(days) day\(days == 1 ? "" : "s").")
        }
        for a in autostart where actions.count < 4 && !named.contains(a.name) {
            named.insert(a.name)
            let pct = Int((a.presence * 100).rounded())
            actions.append("**Disable \(a.name) from Login Items** — autostarts (\(pct)% of the time) but never used. System Settings → General → Login Items.")
        }
        for c in crashes where actions.count < 4 && c.count >= 3 && !named.contains(c.process) {
            named.insert(c.process)
            actions.append("**Reinstall \(c.process)** — crashed \(c.count)× this window.")
        }
        if !actions.isEmpty {
            out.append("## Do this now")
            out.append("")
            for (i, a) in actions.enumerated() { out.append("\(i + 1). \(a)") }
            out.append("")
        }
        out.append("## Summary")
        out.append("")
        if trouble.isEmpty {
            out.append("- No resource-pressure events. Clean window.")
        } else {
            for tr in trouble {
                let label = PRESSURE_LABEL[tr.kind] ?? tr.kind
                let delta = tr.total - (prev[tr.kind] ?? 0)
                let arrow = delta > 0 ? " ▲ +\(humanMin(delta)) vs prev"
                    : delta < 0 ? " ▼ -\(humanMin(-delta)) vs prev"
                    : " — flat vs prev"
                out.append("- **\(label)**: \(humanMin(tr.total))"
                    + (tr.crit > 0 ? " (\(tr.crit) severe)" : "") + arrow)
            }
        }
        if !crashes.isEmpty {
            out.append("- Crashes/hangs recorded: **\(crashes.reduce(0) { $0 + $1.count })**")
        }
        out.append("")

        // idle hoarders — apps holding memory without being used
        if !hoarders.isEmpty {
            let totalGB = hoarders.reduce(0.0) { $0 + $1.avg } / 1024
            out.append("## Idle but holding memory")
            out.append("")
            out.append(String(format: "These apps never came to the foreground in the window — combined ≈ %.1f GB sitting idle. Quitting them is free RAM.", totalGB))
            out.append("")
            out.append("| app | avg RSS | peak RSS |")
            out.append("|---|--:|--:|")
            for h in hoarders {
                out.append(String(format: "| %@ | %.0f MB | %.0f MB |", h.name, h.avg, h.max))
            }
            out.append("")
        }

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
