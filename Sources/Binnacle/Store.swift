import Foundation
import SQLite3

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// SQLite persistence — same schema as the Python `resmon` engine.
final class Store {
    private var db: OpaquePointer?
    private let q = DispatchQueue(label: "com.binnacle.store")

    static let path: String = {
        if let override = ProcessInfo.processInfo.environment["BINNACLE_DB"] { return override }
        let dir = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".local/share/binnacle")
        try? FileManager.default.createDirectory(atPath: dir,
            withIntermediateDirectories: true)
        return (dir as NSString).appendingPathComponent("binnacle.db")
    }()

    init() {
        sqlite3_open(Store.path, &db)
        exec("PRAGMA journal_mode=WAL;")
        exec("PRAGMA synchronous=NORMAL;")
        exec("""
        CREATE TABLE IF NOT EXISTS samples(
            ts INTEGER PRIMARY KEY, free_pct REAL, swap_used_mb REAL, pageout_rate REAL,
            load1 REAL, cpu_pct REAL, thermal_limit_pct INTEGER, on_battery INTEGER,
            batt_pct INTEGER, foreground TEXT);
        CREATE TABLE IF NOT EXISTS proc_samples(
            ts INTEGER, pid INTEGER, name TEXT, rss_mb REAL, cpu_pct REAL, is_foreground INTEGER);
        CREATE INDEX IF NOT EXISTS idx_proc_ts ON proc_samples(ts);
        CREATE TABLE IF NOT EXISTS events(
            ts INTEGER, kind TEXT, severity TEXT, detail_json TEXT);
        CREATE INDEX IF NOT EXISTS idx_events_ts ON events(ts);
        CREATE TABLE IF NOT EXISTS hangs(
            ts INTEGER, process TEXT, duration_ms INTEGER, report_path TEXT UNIQUE, kind TEXT);
        CREATE TABLE IF NOT EXISTS notify_state(kind TEXT PRIMARY KEY, last_ts INTEGER);
        """)
    }

    @discardableResult
    func exec(_ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    // MARK: writes

    func insertSample(_ s: Sample) { q.sync {
        let sql = """
        INSERT OR REPLACE INTO samples(ts,free_pct,swap_used_mb,pageout_rate,load1,cpu_pct,
        thermal_limit_pct,on_battery,batt_pct,foreground) VALUES(?,?,?,?,?,?,?,?,?,?);
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(st, 1, Int64(s.ts))
        bindOpt(st, 2, s.freePct); bindOpt(st, 3, s.swapUsedMB)
        bindOpt(st, 4, s.pageoutRate); bindOpt(st, 5, s.load1); bindOpt(st, 6, s.cpuPct)
        sqlite3_bind_int(st, 7, Int32(s.thermalLimit))
        sqlite3_bind_int(st, 8, s.onBattery ? 1 : 0)
        if let b = s.battPct { sqlite3_bind_int(st, 9, Int32(b)) } else { sqlite3_bind_null(st, 9) }
        if let f = s.foreground { sqlite3_bind_text(st, 10, f, -1, SQLITE_TRANSIENT) }
        else { sqlite3_bind_null(st, 10) }
        sqlite3_step(st); sqlite3_finalize(st)
    } }

    func insertProcSamples(_ ts: Int, _ procs: [Proc], foreground: String?) { q.sync {
        let fg = (foreground ?? "").lowercased()
        exec("BEGIN;")
        let sql = "INSERT INTO proc_samples(ts,pid,name,rss_mb,cpu_pct,is_foreground) VALUES(?,?,?,?,?,?);"
        for p in procs {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { continue }
            sqlite3_bind_int64(st, 1, Int64(ts)); sqlite3_bind_int(st, 2, p.pid)
            sqlite3_bind_text(st, 3, p.name, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(st, 4, p.rssMB); sqlite3_bind_double(st, 5, p.cpu)
            sqlite3_bind_int(st, 6, (!fg.isEmpty && p.name.lowercased().contains(fg)) ? 1 : 0)
            sqlite3_step(st); sqlite3_finalize(st)
        }
        exec("COMMIT;")
    } }

    func insertEvent(_ ts: Int, _ kind: String, _ severity: String, _ detailJSON: String) { q.sync {
        let sql = "INSERT INTO events(ts,kind,severity,detail_json) VALUES(?,?,?,?);"
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(st, 1, Int64(ts))
        sqlite3_bind_text(st, 2, kind, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(st, 3, severity, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(st, 4, detailJSON, -1, SQLITE_TRANSIENT)
        sqlite3_step(st); sqlite3_finalize(st)
    } }

    /// Insert a crash/hang report; returns true if it was new (not a duplicate path).
    func insertHang(ts: Int, process: String, durationMs: Int?, path: String, kind: String) -> Bool { q.sync {
        let sql = """
        INSERT OR IGNORE INTO hangs(ts,process,duration_ms,report_path,kind) VALUES(?,?,?,?,?);
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return false }
        sqlite3_bind_int64(st, 1, Int64(ts))
        sqlite3_bind_text(st, 2, process, -1, SQLITE_TRANSIENT)
        if let d = durationMs { sqlite3_bind_int(st, 3, Int32(d)) } else { sqlite3_bind_null(st, 3) }
        sqlite3_bind_text(st, 4, path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(st, 5, kind, -1, SQLITE_TRANSIENT)
        sqlite3_step(st); sqlite3_finalize(st)
        return sqlite3_changes(db) > 0
    } }

    func prune(retentionDays: Int) { q.sync {
        let cutoff = Int(Date().timeIntervalSince1970) - retentionDays * 86400
        for t in ["samples", "proc_samples", "events"] {
            exec("DELETE FROM \(t) WHERE ts < \(cutoff);")
        }
    } }

    // MARK: reads

    /// (kind, total, crit) per pressure kind in `[now-offset-since, now-offset)`.
    func trouble(sinceSeconds: Int, offsetSeconds: Int = 0)
        -> [(kind: String, total: Int, crit: Int)] { q.sync {
        let now = Int(Date().timeIntervalSince1970)
        let endTs = now - offsetSeconds
        let startTs = endTs - sinceSeconds
        let sql = """
        SELECT kind, COUNT(*) total, SUM(severity='crit') crit FROM events
        WHERE ts>=? AND ts<?
        AND kind NOT IN ('CRASH','HANG','SPIN','MEM_KILL','CPU_RESOURCE','WAKEUPS')
        GROUP BY kind ORDER BY total DESC LIMIT 4;
        """
        var st: OpaquePointer?
        var rows: [(String, Int, Int)] = []
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_int64(st, 1, Int64(startTs))
        sqlite3_bind_int64(st, 2, Int64(endTs))
        while sqlite3_step(st) == SQLITE_ROW {
            rows.append((text(st, 0), Int(sqlite3_column_int(st, 1)), Int(sqlite3_column_int(st, 2))))
        }
        sqlite3_finalize(st)
        return rows
    } }

    /// Apps that never went foreground in the window and are sitting on memory.
    /// Returns (name, avgRSS, maxRSS) sorted by avgRSS desc.
    func idleHoarders(sinceSeconds: Int, minRssMB: Double)
        -> [(name: String, avg: Double, max: Double)] { q.sync {
        let since = Int(Date().timeIntervalSince1970) - sinceSeconds
        let sql = """
        SELECT name, AVG(rss_mb), MAX(rss_mb) FROM proc_samples
        WHERE ts>=?
        GROUP BY name
        HAVING SUM(is_foreground)=0 AND AVG(rss_mb)>=?
        ORDER BY AVG(rss_mb) DESC LIMIT 20;
        """
        var st: OpaquePointer?
        var rows: [(String, Double, Double)] = []
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_int64(st, 1, Int64(since))
        sqlite3_bind_double(st, 2, minRssMB)
        while sqlite3_step(st) == SQLITE_ROW {
            rows.append((text(st, 0), sqlite3_column_double(st, 1), sqlite3_column_double(st, 2)))
        }
        sqlite3_finalize(st)
        return rows
    } }

    /// Apps that are consistently running (present in ≥ `minPresenceFrac` of distinct
    /// sample timestamps in the window) but were never foreground — the autostart-and-
    /// hoard signal. Stricter than `idleHoarders`, which doesn't care about how often
    /// the app was actually running.
    func autoStartHoarders(sinceSeconds: Int, minRssMB: Double, minPresenceFrac: Double)
        -> [(name: String, avg: Double, presence: Double)] { q.sync {
        let since = Int(Date().timeIntervalSince1970) - sinceSeconds
        let sql = """
        WITH ticks AS (SELECT COUNT(DISTINCT ts) c FROM proc_samples WHERE ts>=?)
        SELECT name, AVG(rss_mb),
               CAST(COUNT(DISTINCT ts) AS REAL) / (SELECT c FROM ticks)
        FROM proc_samples
        WHERE ts>=?
        GROUP BY name
        HAVING SUM(is_foreground)=0
           AND AVG(rss_mb)>=?
           AND CAST(COUNT(DISTINCT ts) AS REAL) / (SELECT c FROM ticks) >= ?
        ORDER BY AVG(rss_mb) DESC LIMIT 20;
        """
        var st: OpaquePointer?
        var rows: [(String, Double, Double)] = []
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_int64(st, 1, Int64(since))
        sqlite3_bind_int64(st, 2, Int64(since))
        sqlite3_bind_double(st, 3, minRssMB)
        sqlite3_bind_double(st, 4, minPresenceFrac)
        while sqlite3_step(st) == SQLITE_ROW {
            rows.append((text(st, 0), sqlite3_column_double(st, 1), sqlite3_column_double(st, 2)))
        }
        sqlite3_finalize(st)
        return rows
    } }

    func notifyStateGet(_ kind: String) -> Int { q.sync {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT last_ts FROM notify_state WHERE kind=?;",
                                 -1, &st, nil) == SQLITE_OK else { return 0 }
        sqlite3_bind_text(st, 1, kind, -1, SQLITE_TRANSIENT)
        let v = sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
        sqlite3_finalize(st)
        return v
    } }

    func notifyStateSet(_ kind: String, _ ts: Int) { q.sync {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "INSERT OR REPLACE INTO notify_state(kind,last_ts) VALUES(?,?);",
            -1, &st, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(st, 1, kind, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(st, 2, Int64(ts))
        sqlite3_step(st); sqlite3_finalize(st)
    } }

    /// detail_json blobs for events of `kind` in the window (for culprit attribution).
    func eventDetails(kind: String, sinceSeconds: Int) -> [String] { q.sync {
        let since = Int(Date().timeIntervalSince1970) - sinceSeconds
        let sql = "SELECT detail_json FROM events WHERE kind=? AND ts>=?;"
        var st: OpaquePointer?
        var out: [String] = []
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_text(st, 1, kind, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(st, 2, Int64(since))
        while sqlite3_step(st) == SQLITE_ROW {
            if let c = sqlite3_column_text(st, 0) { out.append(String(cString: c)) }
        }
        sqlite3_finalize(st)
        return out
    } }

    /// (process, kind, count) crashes/hangs in the last `seconds`.
    func crashes(sinceSeconds: Int) -> [(process: String, kind: String, count: Int)] { q.sync {
        let since = Int(Date().timeIntervalSince1970) - sinceSeconds
        let sql = """
        SELECT process, kind, COUNT(*) c FROM hangs WHERE ts>=?
        GROUP BY process, kind ORDER BY c DESC LIMIT 4;
        """
        var st: OpaquePointer?
        var rows: [(String, String, Int)] = []
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_int64(st, 1, Int64(since))
        while sqlite3_step(st) == SQLITE_ROW {
            rows.append((text(st, 0), text(st, 1), Int(sqlite3_column_int(st, 2))))
        }
        sqlite3_finalize(st)
        return rows
    } }

    func scalarInt(_ sql: String, _ arg: Int) -> Int { q.sync {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return 0 }
        sqlite3_bind_int64(st, 1, Int64(arg))
        let v = sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int(st, 0)) : 0
        sqlite3_finalize(st)
        return v
    } }

    /// (name, avgRSS, maxRSS, avgCPU) heaviest by average memory in the window.
    func heaviestAvg(sinceSeconds: Int) -> [(name: String, avg: Double, max: Double, cpu: Double)] { q.sync {
        let since = Int(Date().timeIntervalSince1970) - sinceSeconds
        let sql = """
        SELECT name, AVG(rss_mb), MAX(rss_mb), AVG(cpu_pct) FROM proc_samples WHERE ts>=?
        GROUP BY name ORDER BY AVG(rss_mb) DESC LIMIT 10;
        """
        var st: OpaquePointer?
        var rows: [(String, Double, Double, Double)] = []
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_int64(st, 1, Int64(since))
        while sqlite3_step(st) == SQLITE_ROW {
            rows.append((text(st, 0),
                         sqlite3_column_double(st, 1), sqlite3_column_double(st, 2),
                         sqlite3_column_double(st, 3)))
        }
        sqlite3_finalize(st)
        return rows
    } }

    private func text(_ st: OpaquePointer?, _ i: Int32) -> String {
        guard let c = sqlite3_column_text(st, i) else { return "" }
        return String(cString: c)
    }

    private func bindOpt(_ st: OpaquePointer?, _ i: Int32, _ v: Double?) {
        if let v = v { sqlite3_bind_double(st, i, v) } else { sqlite3_bind_null(st, i) }
    }
}
