import Foundation

/// Urgent macOS notifications. Prefers terminal-notifier (no app bundle needed),
/// falls back to osascript. Mirrors the Python notify.py.
enum Notify {
    private static let terminalNotifier: String? = {
        for p in ["/opt/homebrew/bin/terminal-notifier", "/usr/local/bin/terminal-notifier"]
        where FileManager.default.isExecutableFile(atPath: p) { return p }
        return nil
    }()

    static func send(_ title: String, _ message: String, openPath: String? = nil) {
        if let tn = terminalNotifier {
            var args = ["-title", title, "-message", message,
                        "-group", "com.binnacle.menubar", "-sound", "default"]
            if let p = openPath { args += ["-open", "file://" + p] }
            _ = Metrics.run(tn, args)
        } else {
            let esc = { (s: String) in s.replacingOccurrences(of: "\"", with: "\\\"") }
            _ = Metrics.run("/usr/bin/osascript",
                ["-e", "display notification \"\(esc(message))\" with title \"\(esc(title))\""])
        }
    }
}
