import Foundation
import SQLite3
import SettingsKit

/// One stored bucket as read back: only the metrics that had samples.
public struct HistoryRow: Equatable, Sendable {
    public let ts: Int
    public let values: [HistoryMetric: Double]

    public init(ts: Int, values: [HistoryMetric: Double]) {
        self.ts = ts
        self.values = values
    }
}

public protocol HistoryStoring: Sendable {
    func write(_ buckets: [MetricBucket]) async
    /// Rows with `from <= ts <= through`, ascending.
    func rows(tier: HistoryTier, from: Int, through: Int) async -> [HistoryRow]
    /// The apps behind each bucket with `from <= ts <= through`, ascending.
    func appUsage(tier: HistoryTier, from: Int, through: Int) async -> [AppUsageBucket]
    func deleteAll() async
    func close() async
}

/// The long history store: one SQLite file with 1-minute, 5-minute and 1-hour buckets.
/// Every failure is swallowed (empty results / no-op) so history can never take the app down.
public actor HistoryDatabase: HistoryStoring {
    public static var defaultURL: URL {
        SettingsStore.defaultConfigURL().deletingLastPathComponent()
            .appendingPathComponent("history.sqlite")
    }

    /// URL the broken file was moved to, when opening had to recover; nil otherwise.
    public private(set) var recoveredBrokenFile: URL?

    private enum State {
        case unopened
        case open(OpaquePointer)
        /// An open failed at `since`; it is retried after `retryInterval`.
        case unavailable(since: Date)
    }

    /// How long after a failed open the next write or read tries again.
    static let retryInterval: TimeInterval = 300

    private let url: URL
    private let now: @Sendable () -> Date
    private var state: State = .unopened

    private static let schemaVersion = 2
    private static let tableName = "metric_buckets"
    /// App names, each stored once and referenced by number from `usageTable`.
    private static let appsTable = "apps"
    private static let usageTable = "app_usage"
    /// How often names that no bucket uses any more are removed.
    private static let nameSweepInterval: TimeInterval = 3600
    private var lastNameSweep: Date?

    public init(url: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.url = url
        self.now = now
    }

    deinit {
        if case .open(let handle) = state { sqlite3_close_v2(handle) }
    }

    // MARK: HistoryStoring

    public func write(_ buckets: [MetricBucket]) async {
        let incoming = buckets
            .map { Self.sanitized($0) }
            .filter { !$0.counts.isEmpty }
        // Buckets past tier-1 retention are dropped: storing one would rebuild a 5-minute bucket
        // from tier-1 rows that were already pruned.
        let oldestKept = Int(now().timeIntervalSince1970) - HistoryTier.minute.retentionSeconds
        let fresh = incoming.filter { HistoryTier.minute.align($0.ts) >= oldestKept }
        guard !fresh.isEmpty, let db = handle() else { return }
        // A failed ROLLBACK earlier can leave a transaction open; clear it before starting a new one.
        if sqlite3_get_autocommit(db) == 0 { _ = exec(db, "ROLLBACK") }
        guard exec(db, "BEGIN IMMEDIATE") else { return }
        var ok = true
        var touched: [HistoryTier: Set<Int>] = [.fiveMinutes: [], .hour: []]

        for bucket in fresh where ok {
            let ts = HistoryTier.minute.align(bucket.ts)
            guard let existing = Self.read(db, tier: .minute, from: ts, through: ts) else { ok = false; break }
            let aligned = MetricBucket(ts: ts, means: bucket.means, counts: bucket.counts)
            let merged = existing.first.map { $0.merged(with: aligned) } ?? aligned
            ok = Self.store(db, tier: .minute, bucket: merged)
            if ok, let usage = bucket.usage { ok = Self.addUsage(db, usage, at: ts) }
            touched[.fiveMinutes, default: []].insert(HistoryTier.fiveMinutes.align(ts))
        }

        // Tier 2 from tier 1, then tier 3 from tier 2.
        if ok {
            for ts2 in touched[.fiveMinutes, default: []].sorted() where ok {
                ok = Self.rollUp(db, into: .fiveMinutes, from: .minute, at: ts2)
                    && Self.rollUpUsage(db, into: .fiveMinutes, from: .minute, at: ts2)
                touched[.hour, default: []].insert(HistoryTier.hour.align(ts2))
            }
        }
        if ok {
            for ts3 in touched[.hour, default: []].sorted() where ok {
                ok = Self.rollUp(db, into: .hour, from: .fiveMinutes, at: ts3)
                    && Self.rollUpUsage(db, into: .hour, from: .fiveMinutes, at: ts3)
            }
        }
        if ok { ok = prune(db) }

        if ok, exec(db, "COMMIT") { return }
        _ = exec(db, "ROLLBACK")
    }

    public func rows(tier: HistoryTier, from: Int, through: Int) async -> [HistoryRow] {
        guard from <= through, let db = handle() else { return [] }
        let buckets = Self.read(db, tier: tier, from: from, through: through) ?? []
        return buckets.map { HistoryRow(ts: $0.ts, values: $0.means) }
    }

    public func appUsage(tier: HistoryTier, from: Int, through: Int) async -> [AppUsageBucket] {
        guard from <= through, let db = handle() else { return [] }
        return Self.readUsage(db, tier: tier, from: from, through: through) ?? []
    }

    public func deleteAll() async {
        guard let db = handle() else { return }
        if sqlite3_get_autocommit(db) == 0 { _ = exec(db, "ROLLBACK") }
        for table in [Self.tableName, Self.usageTable, Self.appsTable] { _ = exec(db, "DELETE FROM \(table)") }
    }

    public func close() async {
        guard case .open(let db) = state else { return }
        _ = exec(db, "PRAGMA wal_checkpoint(TRUNCATE)")
        sqlite3_close_v2(db)
        state = .unopened
    }

    // MARK: Opening and recovery

    private func handle() -> OpaquePointer? {
        switch state {
        case .open(let db):
            return db
        case .unavailable(let since):
            guard now().timeIntervalSince(since) >= Self.retryInterval else { return nil }
            return openNow()
        case .unopened:
            return openNow()
        }
    }

    private func openNow() -> OpaquePointer? {
        if let db = open() {
            state = .open(db)
            return db
        }
        state = .unavailable(since: now())
        return nil
    }

    private func open() -> OpaquePointer? {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        switch Self.openAndPrepare(at: url) {
        case .ready(let db):
            return db
        case .unavailable:
            // Busy, locked, read-only, full disk, ...: the file may be fine, so leave it alone.
            return nil
        case .corrupt:
            guard let moved = moveBrokenFileAside() else { return nil }
            recoveredBrokenFile = moved
            if case .ready(let db) = Self.openAndPrepare(at: url) { return db }
            return nil
        }
    }

    private enum OpenOutcome {
        case ready(OpaquePointer)
        /// The file is damaged (SQLITE_CORRUPT / SQLITE_NOTADB or a failed quick_check).
        case corrupt
        /// Any other failure; the file is left untouched.
        case unavailable
    }

    private enum Step { case ok, corrupt, failed }

    private static func classify(_ code: Int32) -> Step {
        if code == SQLITE_OK || code == SQLITE_ROW || code == SQLITE_DONE { return .ok }
        let primary = code & 0xFF
        return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB ? .corrupt : .failed
    }

    /// Opens, sets pragmas, verifies integrity and creates the schema. The file is closed on failure.
    private static func openAndPrepare(at url: URL) -> OpenOutcome {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            return .unavailable
        }
        // Before any statement, so lock contention waits instead of failing at once.
        sqlite3_busy_timeout(db, 3000)

        var outcome = OpenOutcome.ready(db)
        let steps: [(OpaquePointer) -> Step] = [
            { runPragma($0, "PRAGMA journal_mode=WAL") },
            { runPragma($0, "PRAGMA synchronous=NORMAL") },
            // Keep the WAL near 2 MB: checkpoint early and truncate the file back after a checkpoint.
            { runPragma($0, "PRAGMA wal_autocheckpoint=256") },
            { runPragma($0, "PRAGMA journal_size_limit=2097152") },
            { runPragma($0, "PRAGMA temp_store=MEMORY") },
            { quickCheck($0) },
            { createSchema($0) }
        ]
        for step in steps {
            switch step(db) {
            case .ok: continue
            case .corrupt: outcome = .corrupt
            case .failed: outcome = .unavailable
            }
            break
        }
        if case .ready = outcome { return outcome }
        sqlite3_close_v2(db)
        return outcome
    }

    private static func runPragma(_ db: OpaquePointer, _ sql: String) -> Step {
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { return classify(prepared) }
        defer { sqlite3_finalize(stmt) }
        return classify(sqlite3_step(stmt))
    }

    private static func quickCheck(_ db: OpaquePointer) -> Step {
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { return classify(prepared) }
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else { return classify(rc) == .ok ? .failed : classify(rc) }
        guard let text = sqlite3_column_text(stmt, 0) else { return .failed }
        return String(cString: text) == "ok" ? .ok : .corrupt
    }

    private static func userVersion(_ db: OpaquePointer) -> Int? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private static func createSchema(_ db: OpaquePointer) -> Step {
        let metricColumns = HistoryMetric.allCases
            .map { "\($0.column) REAL, \($0.column)_n INTEGER NOT NULL DEFAULT 0" }
            .joined(separator: ", ")
        let create = """
        CREATE TABLE IF NOT EXISTS \(tableName) (
            tier INTEGER NOT NULL, ts INTEGER NOT NULL, \(metricColumns),
            PRIMARY KEY (tier, ts)
        ) WITHOUT ROWID
        """
        // Added after version 1 shipped. Older builds ignore tables they do not know, so the
        // version stays the same.
        let createApps = """
        CREATE TABLE IF NOT EXISTS \(appsTable) (
            id INTEGER PRIMARY KEY, key TEXT NOT NULL UNIQUE, name TEXT NOT NULL
        )
        """
        let createUsage = """
        CREATE TABLE IF NOT EXISTS \(usageTable) (
            tier INTEGER NOT NULL, ts INTEGER NOT NULL, kind INTEGER NOT NULL, app INTEGER NOT NULL,
            value REAL NOT NULL, n INTEGER NOT NULL,
            PRIMARY KEY (tier, ts, kind, app)
        ) WITHOUT ROWID
        """
        for sql in [create, createApps, createUsage] {
            let created = sqlite3_exec(db, sql, nil, nil, nil)
            guard created == SQLITE_OK else { return classify(created) }
        }
        let upgraded = addMissingMetricColumns(db)
        guard upgraded == .ok else { return upgraded }
        guard let version = userVersion(db) else { return .failed }
        // Stamp a database that has no version or an older one; never lower a newer one.
        if version < schemaVersion { return runPragma(db, "PRAGMA user_version = \(schemaVersion)") }
        return .ok
    }

    /// A file made before a metric existed lacks its columns, and every insert and select names all of them.
    /// Rows keep their data; the new columns start empty.
    private static func addMissingMetricColumns(_ db: OpaquePointer) -> Step {
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "PRAGMA table_info(\(tableName))", -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { return classify(prepared) }
        var present: Set<String> = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { sqlite3_finalize(stmt); return classify(rc) }
            if let name = sqlite3_column_text(stmt, 1) { present.insert(String(cString: name)) }
        }
        // Finished before the ALTERs: a statement still reading the table would block them.
        sqlite3_finalize(stmt)
        // Each column on its own, so that a run that stopped between the two of a metric finishes on the next open.
        for metric in HistoryMetric.allCases {
            let definitions = [
                (metric.column, "REAL"),
                ("\(metric.column)_n", "INTEGER NOT NULL DEFAULT 0")
            ]
            for (name, type) in definitions where !present.contains(name) {
                let added = sqlite3_exec(db, "ALTER TABLE \(tableName) ADD COLUMN \(name) \(type)", nil, nil, nil)
                guard added == SQLITE_OK else { return classify(added) }
            }
        }
        return .ok
    }

    /// Renames the database and its `-wal` / `-shm` files to `history.broken-<stamp>.sqlite[...]`.
    private func moveBrokenFileAside() -> URL? {
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now())
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.isEmpty ? "sqlite" : url.pathExtension

        var target = folder.appendingPathComponent("\(base).broken-\(stamp).\(ext)")
        var attempt = 1
        while fm.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(base).broken-\(stamp)-\(attempt).\(ext)")
            attempt += 1
        }
        // The main file goes first. If it cannot move, move nothing: taking only the -wal would
        // separate committed rows from the database.
        do { try fm.moveItem(at: url, to: target) } catch { return nil }
        for suffix in ["-wal", "-shm"] {
            let source = URL(fileURLWithPath: url.path + suffix)
            guard fm.fileExists(atPath: source.path) else { continue }
            let destination = URL(fileURLWithPath: target.path + suffix)
            // A stale sidecar must not be paired with the fresh database.
            if (try? fm.moveItem(at: source, to: destination)) == nil { try? fm.removeItem(at: source) }
        }
        return target
    }

    // MARK: Pruning

    private func prune(_ db: OpaquePointer) -> Bool {
        let nowEpoch = Int(now().timeIntervalSince1970)
        for tier in HistoryTier.allCases {
            let cutoff = nowEpoch - tier.retentionSeconds
            for table in [Self.tableName, Self.usageTable] {
                guard Self.run(db, "DELETE FROM \(table) WHERE tier = ? AND ts < ?", ints: [tier.rawValue, cutoff])
                else { return false }
            }
        }
        return sweepNames(db)
    }

    /// Removes the names of apps whose last bucket is gone.
    private func sweepNames(_ db: OpaquePointer) -> Bool {
        let date = now()
        if let last = lastNameSweep, abs(date.timeIntervalSince(last)) < Self.nameSweepInterval { return true }
        guard exec(db, "DELETE FROM \(Self.appsTable) WHERE id NOT IN (SELECT app FROM \(Self.usageTable))")
        else { return false }
        lastNameSweep = date
        return true
    }

    // MARK: Row access

    private static var metricColumnList: String {
        HistoryMetric.allCases.map { "\($0.column), \($0.column)_n" }.joined(separator: ", ")
    }

    private static func sanitized(_ bucket: MetricBucket) -> MetricBucket {
        var means: [HistoryMetric: Double] = [:]
        var counts: [HistoryMetric: Int] = [:]
        for (metric, count) in bucket.counts where count > 0 {
            guard let mean = bucket.means[metric], mean.isFinite else { continue }
            means[metric] = mean
            counts[metric] = count
        }
        return MetricBucket(ts: bucket.ts, means: means, counts: counts, usage: bucket.usage)
    }

    /// Buckets of one tier in `[from, through]`, ascending; nil on a SQLite error.
    private static func read(_ db: OpaquePointer, tier: HistoryTier, from: Int, through: Int) -> [MetricBucket]? {
        let sql = """
        SELECT ts, \(metricColumnList) FROM \(tableName)
        WHERE tier = ? AND ts >= ? AND ts <= ? ORDER BY ts
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(tier.rawValue))
        sqlite3_bind_int64(stmt, 2, Int64(from))
        sqlite3_bind_int64(stmt, 3, Int64(through))

        var out: [MetricBucket] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return out }
            guard rc == SQLITE_ROW else { return nil }
            var bucket = MetricBucket(ts: Int(sqlite3_column_int64(stmt, 0)))
            for (i, metric) in HistoryMetric.allCases.enumerated() {
                let valueColumn = Int32(1 + i * 2)
                let count = Int(sqlite3_column_int64(stmt, valueColumn + 1))
                guard count > 0, sqlite3_column_type(stmt, valueColumn) != SQLITE_NULL else { continue }
                bucket.means[metric] = sqlite3_column_double(stmt, valueColumn)
                bucket.counts[metric] = count
            }
            out.append(bucket)
        }
    }

    private static func store(_ db: OpaquePointer, tier: HistoryTier, bucket: MetricBucket) -> Bool {
        let columns = HistoryMetric.allCases.map { "\($0.column), \($0.column)_n" }.joined(separator: ", ")
        let placeholders = Array(repeating: "?", count: 2 + HistoryMetric.allCases.count * 2).joined(separator: ", ")
        let sql = "INSERT OR REPLACE INTO \(tableName) (tier, ts, \(columns)) VALUES (\(placeholders))"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(tier.rawValue))
        sqlite3_bind_int64(stmt, 2, Int64(bucket.ts))
        for (i, metric) in HistoryMetric.allCases.enumerated() {
            let valueIndex = Int32(3 + i * 2)
            if let count = bucket.counts[metric], count > 0, let mean = bucket.means[metric] {
                sqlite3_bind_double(stmt, valueIndex, mean)
                sqlite3_bind_int64(stmt, valueIndex + 1, Int64(count))
            } else {
                sqlite3_bind_null(stmt, valueIndex)
                sqlite3_bind_int64(stmt, valueIndex + 1, 0)
            }
        }
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    /// Recomputes the `target` row at `ts` from the `source` rows it covers (count-weighted),
    /// or removes it when no source row is left.
    private static func rollUp(_ db: OpaquePointer, into target: HistoryTier, from source: HistoryTier, at ts: Int) -> Bool {
        guard let rows = read(db, tier: source, from: ts, through: ts + target.bucketSeconds - 1) else { return false }
        guard !rows.isEmpty else {
            return run(db, "DELETE FROM \(tableName) WHERE tier = ? AND ts = ?", ints: [target.rawValue, ts])
        }
        let combined = rows.reduce(MetricBucket(ts: ts)) { $0.merged(with: $1) }
        return store(db, tier: target, bucket: combined)
    }

    // MARK: App usage

    /// Adds one minute's apps to whatever that minute already holds.
    private static func addUsage(_ db: OpaquePointer, _ usage: AppUsageBucket, at ts: Int) -> Bool {
        guard let existing = readUsage(db, tier: .minute, from: ts, through: ts) else { return false }
        return storeUsage(db, tier: .minute, AppUsageBucket.combined(existing + [usage], ts: ts), at: ts)
    }

    /// Recomputes the `target` apps at `ts` from the `source` buckets it covers.
    private static func rollUpUsage(
        _ db: OpaquePointer, into target: HistoryTier, from source: HistoryTier, at ts: Int
    ) -> Bool {
        guard let buckets = readUsage(db, tier: source, from: ts, through: ts + target.bucketSeconds - 1)
        else { return false }
        return storeUsage(db, tier: target, AppUsageBucket.combined(buckets, ts: ts), at: ts)
    }

    /// Usage buckets of one tier in `[from, through]`, ascending, apps highest first; nil on a
    /// SQLite error.
    private static func readUsage(_ db: OpaquePointer, tier: HistoryTier, from: Int, through: Int) -> [AppUsageBucket]? {
        guard let names = readNames(db) else { return nil }
        let sql = """
        SELECT ts, kind, app, value, n FROM \(usageTable)
        WHERE tier = ? AND ts >= ? AND ts <= ? ORDER BY ts
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(tier.rawValue))
        sqlite3_bind_int64(stmt, 2, Int64(from))
        sqlite3_bind_int64(stmt, 3, Int64(through))

        var out: [AppUsageBucket] = []
        var ts = 0
        var samples = 0
        var apps: AppUsageLists = [:]
        func finish() {
            guard samples > 0 else { return }
            let ranked = apps.mapValues { $0.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key } }
            out.append(AppUsageBucket(ts: ts, samples: samples, apps: ranked))
            samples = 0
            apps = [:]
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { return nil }
            let rowTs = Int(sqlite3_column_int64(stmt, 0))
            if rowTs != ts { finish() }
            ts = rowTs
            samples = max(samples, Int(sqlite3_column_int64(stmt, 4)))
            guard let kind = AppUsageKind(rawValue: Int(sqlite3_column_int64(stmt, 1))),
                  let app = names[sqlite3_column_int64(stmt, 2)] else { continue }
            apps[kind, default: []].append(AppUsage(key: app.key, name: app.name, value: sqlite3_column_double(stmt, 3)))
        }
        finish()
        return out
    }

    private static func readNames(_ db: OpaquePointer) -> [Int64: (key: String, name: String)]? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, key, name FROM \(appsTable)", -1, &stmt, nil) == SQLITE_OK, let stmt
        else { return nil }
        defer { sqlite3_finalize(stmt) }
        var out: [Int64: (key: String, name: String)] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return out }
            guard rc == SQLITE_ROW else { return nil }
            guard let key = sqlite3_column_text(stmt, 1), let name = sqlite3_column_text(stmt, 2) else { continue }
            out[sqlite3_column_int64(stmt, 0)] = (String(cString: key), String(cString: name))
        }
    }

    /// Replaces the apps of one bucket; nil removes them.
    private static func storeUsage(_ db: OpaquePointer, tier: HistoryTier, _ usage: AppUsageBucket?, at ts: Int) -> Bool {
        guard run(db, "DELETE FROM \(usageTable) WHERE tier = ? AND ts = ?", ints: [tier.rawValue, ts]) else { return false }
        guard let usage else { return true }
        for (kind, apps) in usage.apps {
            for app in apps {
                guard let id = appID(db, app) else { return false }
                var stmt: OpaquePointer?
                let sql = "INSERT OR REPLACE INTO \(usageTable) (tier, ts, kind, app, value, n) VALUES (?, ?, ?, ?, ?, ?)"
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, Int64(tier.rawValue))
                sqlite3_bind_int64(stmt, 2, Int64(ts))
                sqlite3_bind_int64(stmt, 3, Int64(kind.rawValue))
                sqlite3_bind_int64(stmt, 4, id)
                sqlite3_bind_double(stmt, 5, app.value)
                sqlite3_bind_int64(stmt, 6, Int64(usage.samples))
                guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            }
        }
        return true
    }

    /// The number `app` is stored under, adding it or updating its name when needed.
    private static func appID(_ db: OpaquePointer, _ app: AppUsage) -> Int64? {
        let sql = """
        INSERT INTO \(appsTable) (key, name) VALUES (?, ?)
        ON CONFLICT (key) DO UPDATE SET name = excluded.name RETURNING id
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        // SQLITE_TRANSIENT: SQLite copies the text before the Swift string goes away.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, app.key, -1, transient)
        sqlite3_bind_text(stmt, 2, app.name, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let id = sqlite3_column_int64(stmt, 0)
        return sqlite3_step(stmt) == SQLITE_DONE ? id : nil
    }

    // MARK: SQLite helpers

    private static func exec(_ db: OpaquePointer, _ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private static func run(_ db: OpaquePointer, _ sql: String, ints: [Int]) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        for (i, value) in ints.enumerated() { sqlite3_bind_int64(stmt, Int32(i + 1), Int64(value)) }
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func exec(_ db: OpaquePointer, _ sql: String) -> Bool { Self.exec(db, sql) }
}
