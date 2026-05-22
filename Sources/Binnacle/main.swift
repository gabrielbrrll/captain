import AppKit

if CommandLine.arguments.contains("--digest") {
    let store = Store()
    let engine = Engine(store: store, cfg: Config.load())
    print(Digest.build(store, engine, sinceSeconds: 7 * 86400))
    exit(0)
}

// `--probe` collects one sample, prints it, and exits — for auditing parity
// against the Python build without launching the menu-bar UI.
if CommandLine.arguments.contains("--probe") {
    let s = Metrics.collect()
    func f(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "nil" }
    print("ts=\(s.ts)")
    print("free%=\(f(s.freePct))  swap_used=\(f(s.swapUsedMB))MB / total=\(f(s.swapTotalMB))MB"
          + "  pageout/s=\(f(s.pageoutRate))")
    print("memPressure=\(s.memPressure) (1=normal,2=warn,4=crit)  load1=\(f(s.load1))"
          + "  cpu%=\(f(s.cpuPct))  thermal=\(s.thermalLimit)"
          + "  onBattery=\(s.onBattery)  batt=\(s.battPct.map(String.init) ?? "nil")")
    print("foreground=\(s.foreground ?? "nil")  procs=\(s.procs.count)  ncpu=\(Metrics.ncpu)"
          + "  mem=\(Metrics.memSize / 1_073_741_824)GB")
    let store = Store()
    let engine = Engine(store: store, cfg: Config.load())
    let st = engine.status(s)
    print("status=\(st.rawValue)  |  \(STATUS_EMOJI[st] ?? "") \(engine.verdict(s, st))")
    print("heaviest (grouped):")
    let apps = aggregateApps(s.procs)
    for a in apps {
        print("   \(a.name.padding(toLength: 20, withPad: " ", startingAt: 0)) "
              + "\(mbStr(a.rssMB))  \(a.pids.count) procs  quittable=\(a.quittable)")
    }
    print("trouble today (last 24h):")
    for tr in store.trouble(sinceSeconds: 86400) {
        let cul = engine.culprits(tr.kind, sinceSeconds: 86400, topN: 1).first?.0 ?? "-"
        print("   \(PRESSURE_LABEL[tr.kind] ?? tr.kind): ~\(tr.total) min, \(tr.crit) severe · \(cul)")
    }
    print("crashes 7d: \(store.crashes(sinceSeconds: 7 * 86400))")
    print("tips:")
    for tip in engine.tips(s, apps, store.crashes(sinceSeconds: 7 * 86400),
                           diskFreeGB: diskFreeGB()) {
        print("   • \(tip)")
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
