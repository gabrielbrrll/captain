import AppKit
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let store = Store()
    private let cfg = Config.load()
    private lazy var engine = Engine(store: store, cfg: cfg)

    private var menuOpen = false
    private var curStatus: Status?
    private var lastSample: Sample?
    private var lastPrune = 0
    private var currentApps: [AppInfo] = []

    // references to the live (fast-changing) rows for in-place updates
    private var verdictItem, memItem, swapItem, cpuItem, powItem, helmItem: NSMenuItem?

    private let gaugeSymbol = ["memory": "memorychip", "swap": "arrow.up.arrow.down",
                               "cpu": "cpu", "power": "bolt.fill"]

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.autoenablesItems = false
        menu.delegate = self

        // Prime synchronously so the very first click opens a fully-built menu
        // (no empty-menu window that needs a second click).
        let s = Metrics.collect()
        lastSample = s
        store.insertSample(s)
        store.insertProcSamples(s.ts, Metrics.topProcs(s.procs), foreground: s.foreground)
        engine.evaluate(s)
        updateStatusIcon(s)
        buildMenu(s)
        statusItem.menu = menu          // expose only after it's populated

        DispatchQueue.global(qos: .utility).async { [store] in HangWatch.scan(store) }
        Timer.scheduledTimer(withTimeInterval: cfg.sampleIntervalSec, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [store] _ in
            DispatchQueue.global(qos: .utility).async { HangWatch.scan(store) }
        }
    }

    // MARK: refresh pipeline (collect off-main, apply on main)

    private func refresh() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let s = Metrics.collect()
            DispatchQueue.main.async { self?.apply(s) }
        }
    }

    private func apply(_ s: Sample) {
        lastSample = s
        store.insertSample(s)
        store.insertProcSamples(s.ts, Metrics.topProcs(s.procs), foreground: s.foreground)
        engine.evaluate(s)
        if s.ts - lastPrune > 3600 { store.prune(retentionDays: cfg.retentionDays); lastPrune = s.ts }

        updateStatusIcon(s)
        if menuOpen { updateLive(s) } else { buildMenu(s) }
    }

    // MARK: status item

    private func updateStatusIcon(_ s: Sample) {
        let st = engine.status(s)
        if st != curStatus {
            statusItem.button?.image = Icons.status(st)
            curStatus = st
        }
        statusItem.button?.title = String(format: " %.0f%%", s.freePct ?? 0)
        statusItem.button?.imagePosition = .imageLeading
    }

    // MARK: menu building

    private func mono(_ s: String) -> NSAttributedString {
        NSAttributedString(string: s, attributes:
            [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)])
    }

    private func bar(_ frac: Double, _ width: Int = 10) -> String {
        let f = max(0, min(1, frac))
        let n = Int((f * Double(width)).rounded())
        return "▕" + String(repeating: "█", count: n)
            + String(repeating: "░", count: width - n) + "▏"
    }

    private func pad(_ s: String, _ n: Int) -> String {
        s.count >= n ? s : s + String(repeating: " ", count: n - s.count)
    }

    private func statusHealth(_ st: Status) -> String {
        st == .pressure ? "crit" : st == .watch ? "warn" : "good"
    }

    private func humanDuration(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes)m" }
        let h = minutes / 60, m = minutes % 60
        return m == 0 ? "\(h)h" : "\(h)h \(m)m"
    }

    private func gaugeTitle(_ label: String, _ frac: Double, _ value: String) -> String {
        "\(pad(label, 6))  \(bar(frac))  \(value)"
    }

    private func gaugeItem(_ label: String, _ frac: Double, _ value: String,
                           _ key: String, _ s: Sample) -> NSMenuItem {
        let item = NSMenuItem()
        item.attributedTitle = mono(gaugeTitle(label, frac, value))
        item.isEnabled = true
        item.image = Icons.gauge(gaugeSymbol[key]!, health: engine.gaugeHealth(key, s))
        return item
    }

    private func info(_ title: String, mono useMono: Bool = false) -> NSMenuItem {
        let item = NSMenuItem()
        if useMono { item.attributedTitle = mono(title) } else { item.title = title }
        item.isEnabled = true
        return item
    }

    private func header(_ title: String, _ symbol: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.image = Icons.template(symbol)
        return item
    }

    private func buildMenu(_ s: Sample) {
        let st = engine.status(s)
        let free = s.freePct ?? 0
        let battPct = s.battPct ?? 0
        let perCore = (s.load1 ?? 0) / Double(Metrics.ncpu)
        let cpu = s.cpuPct ?? 0
        let swapFrac = s.swapTotalMB > 0 ? s.swapUsedMB / s.swapTotalMB : 0

        menu.removeAllItems()

        verdictItem = info(engine.verdict(s, st))
        verdictItem?.image = Icons.gauge("helm", health: statusHealth(st))
        menu.addItem(verdictItem!)
        menu.addItem(.separator())

        memItem = gaugeItem("Memory", 1 - free / 100, String(format: "%.0f%% free", free), "memory", s)
        swapItem = gaugeItem("Swap", swapFrac, "\(mbStr(s.swapUsedMB)) used", "swap", s)
        cpuItem = gaugeItem("CPU", cpu / 100, String(format: "%.0f%% busy (%.1f/core)", cpu, perCore), "cpu", s)
        powItem = gaugeItem("Power", Double(battPct) / 100,
                            "battery \(battPct)% · \(s.thermalLimit)% cpu", "power", s)
        helmItem = info("\(pad("At helm", 6))  \(s.foreground ?? "—")", mono: true)
        [memItem, swapItem, cpuItem, powItem, helmItem].forEach { menu.addItem($0!) }

        menu.addItem(.separator())
        menu.addItem(header("Heaviest right now", "chart.bar.fill"))
        currentApps = aggregateApps(s.procs)
        for (i, a) in currentApps.enumerated() {
            let item = NSMenuItem(title: "", action: #selector(procClicked(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.attributedTitle = mono("  \(pad(String(a.name.prefix(22)), 22))  "
                + leftPad(mbStr(a.rssMB), 8))
            menu.addItem(item)
        }

        let trouble = store.trouble(sinceSeconds: 86400)
        if !trouble.isEmpty {
            menu.addItem(.separator())
            menu.addItem(header("Trouble today · last 24h", "exclamationmark.triangle.fill"))
            for tr in trouble {
                let label = PRESSURE_LABEL[tr.kind] ?? tr.kind
                let cul = engine.culprits(tr.kind, sinceSeconds: 86400, topN: 1).first?.0
                let dur = humanDuration(tr.total)
                let detail = cul.map { "\($0) · \(dur)" } ?? dur
                menu.addItem(info("  \(pad(label, 17))— \(detail)", mono: true))
            }
        }

        let crashes = store.crashes(sinceSeconds: 7 * 86400)
        if !crashes.isEmpty {
            menu.addItem(.separator())
            menu.addItem(header("Crashes & hangs · 7d", "ladybug.fill"))
            for c in crashes {
                menu.addItem(info("  \(pad(String(c.process.prefix(22)), 22))  "
                    + "\(pad(c.kind, 6))×\(c.count)", mono: true))
            }
        }

        menu.addItem(.separator())
        menu.addItem(header("Tips", "lightbulb.fill"))
        for tip in engine.tips(s, currentApps, crashes, diskFreeGB: diskFreeGB()) {
            menu.addItem(info("  " + tip))
        }

        menu.addItem(.separator())
        let report = NSMenuItem(title: "Open full report",
            action: #selector(openReport), keyEquivalent: "")
        report.target = self; report.image = Icons.template("doc.text")
        menu.addItem(report)
        let quit = NSMenuItem(title: "Quit Binnacle",
            action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func leftPad(_ s: String, _ n: Int) -> String {
        s.count >= n ? s : String(repeating: " ", count: n - s.count) + s
    }

    // MARK: live in-place updates while the menu is open

    private func updateLive(_ s: Sample) {
        let st = engine.status(s)
        let free = s.freePct ?? 0
        let battPct = s.battPct ?? 0
        let perCore = (s.load1 ?? 0) / Double(Metrics.ncpu)
        let cpu = s.cpuPct ?? 0
        let swapFrac = s.swapTotalMB > 0 ? s.swapUsedMB / s.swapTotalMB : 0
        verdictItem?.title = engine.verdict(s, st)
        verdictItem?.image = Icons.gauge("helm", health: statusHealth(st))
        setGauge(memItem, "Memory", 1 - free / 100, String(format: "%.0f%% free", free), "memory", s)
        setGauge(swapItem, "Swap", swapFrac, "\(mbStr(s.swapUsedMB)) used", "swap", s)
        setGauge(cpuItem, "CPU", cpu / 100, String(format: "%.0f%% busy (%.1f/core)", cpu, perCore), "cpu", s)
        setGauge(powItem, "Power", Double(battPct) / 100,
                 "battery \(battPct)% · \(s.thermalLimit)% cpu", "power", s)
        helmItem?.attributedTitle = mono("\(pad("At helm", 6))  \(s.foreground ?? "—")")
    }

    private func setGauge(_ item: NSMenuItem?, _ label: String, _ frac: Double,
                          _ value: String, _ key: String, _ s: Sample) {
        item?.attributedTitle = mono(gaugeTitle(label, frac, value))
        item?.image = Icons.gauge(gaugeSymbol[key]!, health: engine.gaugeHealth(key, s))
    }

    // MARK: NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        if let s = lastSample { updateLive(s) }   // freshen on open
    }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    // MARK: actions

    @objc private func openActivityMonitor() {
        if let url = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: "com.apple.ActivityMonitor") {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }

    @objc private func openReport() {
        let path = Digest.write(store, engine)
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @objc private func procClicked(_ sender: NSMenuItem) {
        guard sender.tag >= 0, sender.tag < currentApps.count else { return }
        let a = currentApps[sender.tag]
        let n = a.pids.count
        var msg = "\(a.name) is using \(mbStr(a.rssMB)) of memory"
            + (n > 1 ? " across \(n) processes." : ".")
            + String(format: "\nCPU right now: %.0f%%.", a.cpu)

        let alert = NSAlert()
        alert.messageText = a.name
        if a.quittable {
            msg += a.applescript != nil
                ? "\n\nQuitting it frees that memory and should ease swap."
                : "\n\nThis force-stops it — save anything important first."
            alert.informativeText = msg
            alert.addButton(withTitle: "Quit \(a.name)")       // 1000
            alert.addButton(withTitle: "Activity Monitor")     // 1001
            alert.addButton(withTitle: "Cancel")               // 1002
            switch alert.runModal() {
            case .alertFirstButtonReturn: quitApp(a); refresh()
            case .alertSecondButtonReturn: openActivityMonitor()
            default: break
            }
        } else {
            alert.informativeText = msg + "\n\nThis is a system process — best left alone."
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Activity Monitor")
            if alert.runModal() == .alertSecondButtonReturn { openActivityMonitor() }
        }
    }

    private func quitApp(_ a: AppInfo) {
        if let app = a.applescript {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "tell application \"\(app)\" to quit"]
            try? p.run()
        } else {
            for pid in a.pids { kill(pid, SIGTERM) }
        }
    }
}
