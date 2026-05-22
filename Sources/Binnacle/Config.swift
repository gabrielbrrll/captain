import Foundation

/// User-tunable settings. Smart defaults need no file; an optional
/// ~/.config/binnacle/config.json can override any field.
struct Config {
    var sampleIntervalSec: Double = 4
    var notificationsEnabled = true
    var notifyThrottleSec = 3600
    var retentionDays = 45
    // relative knobs only — memory health comes from the OS pressure level, not numbers here
    var loadWarnPerCore = 1.0
    var loadCritPerCore = 1.5
    var thermalWarn = 90

    static let path = (NSHomeDirectory() as NSString)
        .appendingPathComponent(".config/binnacle/config.json")

    static func load() -> Config {
        var c = Config()
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return c }
        if let v = obj["sampleIntervalSec"] as? Double { c.sampleIntervalSec = v }
        if let v = obj["notificationsEnabled"] as? Bool { c.notificationsEnabled = v }
        if let v = obj["notifyThrottleSec"] as? Int { c.notifyThrottleSec = v }
        if let v = obj["retentionDays"] as? Int { c.retentionDays = v }
        if let v = obj["loadWarnPerCore"] as? Double { c.loadWarnPerCore = v }
        if let v = obj["loadCritPerCore"] as? Double { c.loadCritPerCore = v }
        if let v = obj["thermalWarn"] as? Int { c.thermalWarn = v }
        return c
    }
}
