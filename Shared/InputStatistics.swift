import Foundation
import SQLite3

enum InputStatisticsSource: Equatable {
    case typed
    case voice
}

struct InputStatisticsDay: Equatable {
    let key: Int
    let typed: Int
    let voice: Int

    var total: Int { typed + voice }
}

struct InputStatisticsHeatmap {
    struct Cell: Equatable {
        let dayKey: Int
        let total: Int
        /// GitHub-style level: 0 for no input, otherwise 1...4 by quartile.
        let intensity: Int
    }

    let weeks: Int
    let today: Int
    /// `weeks` columns, oldest first. Each column holds 7 rows Monday...Sunday.
    /// The last column is the week containing `today`; days after `today` are nil.
    let columns: [[Cell?]]
    /// Month label at the first column whose Monday-week contains the 1st of a month.
    /// GitHub-style trailing-edge rule: drops labels with `column > weeks - 3`
    /// (fewer than 3 columns remain to the right, including itself) so a
    /// ~2-column-wide left-anchored label cannot overflow past the card edge.
    let monthLabels: [(column: Int, month: Int)]
    let activeDays: Int
    let windowTotal: Int
    let longestStreak: Int
    let currentStreak: Int

    init(days: [Int: InputStatisticsDay], endingOn today: Int, weeks: Int, calendar: Calendar) {
        var normalized = Calendar(identifier: .gregorian)
        normalized.timeZone = calendar.timeZone
        normalized.locale = calendar.locale
        normalized.firstWeekday = 2
        normalized.minimumDaysInFirstWeek = 4
        let calendar = normalized

        self.weeks = weeks
        self.today = today
        guard weeks > 0, let todayDate = InputStatisticsStore.date(forDayKey: today, calendar: calendar) else {
            self.columns = []; self.monthLabels = []; self.activeDays = 0; self.windowTotal = 0
            self.longestStreak = 0; self.currentStreak = 0
            return
        }
        let lastMonday = calendar.dateInterval(of: .weekOfYear, for: todayDate)?.start ?? calendar.startOfDay(for: todayDate)
        let firstMonday = calendar.date(byAdding: .weekOfYear, value: -(weeks - 1), to: lastMonday) ?? lastMonday
        func monday(ofColumn column: Int) -> Date { calendar.date(byAdding: .weekOfYear, value: column, to: firstMonday) ?? firstMonday }

        var ordered: [(key: Int, total: Int)] = []
        ordered.reserveCapacity(weeks * 7)
        var rawColumns: [[(key: Int, total: Int)?]] = []
        var candidates: [(column: Int, month: Int)] = []
        for column in 0..<weeks {
            let mon = monday(ofColumn: column)
            var cells: [(key: Int, total: Int)?] = []
            var columnMonthAdded = false
            for row in 0..<7 {
                let date = calendar.date(byAdding: .day, value: row, to: mon) ?? mon
                if !columnMonthAdded {
                    let parts = calendar.dateComponents([.day, .month], from: date)
                    if parts.day == 1, let month = parts.month { candidates.append((column, month)); columnMonthAdded = true }
                }
                let key = InputStatisticsStore.dayKey(for: date, calendar: calendar)
                guard key <= today else { cells.append(nil); continue }
                let total = days[key]?.total ?? 0
                cells.append((key, total))
                ordered.append((key, total))
            }
            rawColumns.append(cells)
        }

        // Quartile intensities over the non-zero totals in the visible window.
        let nonZero = ordered.map(\.total).filter { $0 > 0 }.sorted()
        var intensityForTotal: [Int: Int] = [:]
        if let first = nonZero.first, let last = nonZero.last {
            if first == last {
                intensityForTotal[first] = 4
            } else {
                let count = nonZero.count
                func pct(_ f: Double) -> Int { nonZero[max(0, min(count - 1, Int(ceil(f * Double(count))) - 1))] }
                let (p25, p50, p75) = (pct(0.25), pct(0.5), pct(0.75))
                for value in Set(nonZero) {
                    intensityForTotal[value] = value <= p25 ? 1 : (value <= p50 ? 2 : (value <= p75 ? 3 : 4))
                }
            }
        }

        self.columns = rawColumns.map { col in
            col.map { $0.map { Cell(dayKey: $0.key, total: $0.total, intensity: $0.total == 0 ? 0 : (intensityForTotal[$0.total] ?? 0)) } }
        }

        // Trailing-edge rule first: a ~2-column-wide left-anchored label needs
        // 3 columns of room (itself + 2 to the right) to stay inside the card.
        candidates.removeAll { $0.column > weeks - 3 }
        var kept: [(column: Int, month: Int)] = []
        for candidate in candidates where kept.last.map({ candidate.column - $0.column >= 3 }) ?? true { kept.append(candidate) }
        if kept.count >= 2, kept[0].column == 0, kept[1].column - kept[0].column <= 3 { kept.removeFirst() }
        self.monthLabels = kept

        var activeDays = 0, windowTotal = 0, longestStreak = 0, run = 0
        for entry in ordered {
            windowTotal += entry.total
            if entry.total > 0 { activeDays += 1; run += 1; longestStreak = max(longestStreak, run) } else { run = 0 }
        }
        self.activeDays = activeDays; self.windowTotal = windowTotal; self.longestStreak = longestStreak

        // Current streak ends today, or yesterday when today has no input yet.
        let totalsByKey = Dictionary(uniqueKeysWithValues: ordered.map { ($0.key, $0.total) })
        var cursor = today
        if (totalsByKey[today] ?? 0) == 0,
           let todayDate = InputStatisticsStore.date(forDayKey: today, calendar: calendar),
           let yesterday = calendar.date(byAdding: .day, value: -1, to: todayDate) {
            cursor = InputStatisticsStore.dayKey(for: yesterday, calendar: calendar)
        }
        var currentStreak = 0
        while let total = totalsByKey[cursor], total > 0 {
            currentStreak += 1
            guard let date = InputStatisticsStore.date(forDayKey: cursor, calendar: calendar),
                  let previous = calendar.date(byAdding: .day, value: -1, to: date) else { break }
            let previousKey = InputStatisticsStore.dayKey(for: previous, calendar: calendar)
            guard totalsByKey[previousKey] != nil else { break }
            cursor = previousKey
        }
        self.currentStreak = currentStreak
    }
}

struct InputStatisticsSnapshot: Equatable {
    let days: [Int: InputStatisticsDay]
    let sharedStorageAvailable: Bool

    var typed: Int { days.values.reduce(0) { $0 + $1.typed } }
    var voice: Int { days.values.reduce(0) { $0 + $1.voice } }
    var total: Int { typed + voice }

    func day(for key: Int) -> InputStatisticsDay {
        days[key] ?? InputStatisticsDay(key: key, typed: 0, voice: 0)
    }

    static let empty = InputStatisticsSnapshot(days: [:], sharedStorageAvailable: true)
}

enum InputStatisticsError: LocalizedError {
    case database(String)
    case localStorageUnavailable

    var errorDescription: String? {
        switch self {
        case .database(let message): return message
        case .localStorageUnavailable: return L10n.text("无法保存本机输入统计。", "Could not save input statistics on this device.")
        }
    }
}

enum InputStatisticsStore {
    private static let group = "group.local.yah.voice"
    private static let queue = DispatchQueue(label: "local.yah.input-statistics", qos: .utility)
    private static let sharedSyncDebounceInterval: TimeInterval = 5.0
    private static let syncStateLock = NSLock()
    private static var sharedSyncEnabled = true
    private static var localDirectoryOverride: URL?
    private static var sharedDirectoryOverride: URL?
    // Owned exclusively by `queue`.
    private static var cachedLocalDatabase: (url: URL, db: StatisticsDatabase)?
    private static var sharedSyncWorkItem: DispatchWorkItem?

    private static var isSharedSyncEnabled: Bool { syncStateLock.withLock { sharedSyncEnabled } }

    static func setSharedSyncEnabled(_ enabled: Bool) { syncStateLock.withLock { sharedSyncEnabled = enabled } }

    static func drainSharedWork(timeout: TimeInterval = 0.25) {
        let semaphore = DispatchSemaphore(value: 0)
        queue.async { semaphore.signal() }
        _ = semaphore.wait(timeout: .now() + max(0, timeout))
    }

    static func configureDirectoriesForTesting(local: URL?, shared: URL?) {
        syncStateLock.withLock { localDirectoryOverride = local; sharedDirectoryOverride = shared }
        queue.sync {
            sharedSyncWorkItem?.cancel()
            sharedSyncWorkItem = nil
            resetCachedLocalDatabase()
        }
    }

    private static func resetCachedLocalDatabase() {
        cachedLocalDatabase?.db.close()
        cachedLocalDatabase = nil
    }

    static func syncNow(disableSharedSyncAfter: Bool = false) {
        let shouldSync = syncStateLock.withLock {
            let current = sharedSyncEnabled
            if disableSharedSyncAfter { sharedSyncEnabled = false }
            return current
        }
        guard shouldSync else { return }
        queue.async {
            sharedSyncWorkItem?.cancel()
            sharedSyncWorkItem = nil
            performSharedMigration(allowWhenDisabled: disableSharedSyncAfter)
        }
    }

    static func syncPendingToShared() { syncNow() }

    private static func scheduleCoalescedSharedSyncOnQueue() {
        guard isSharedSyncEnabled, sharedSyncWorkItem == nil else { return }
        let workItem = DispatchWorkItem { sharedSyncWorkItem = nil; performSharedMigration(allowWhenDisabled: false) }
        sharedSyncWorkItem = workItem
        queue.asyncAfter(deadline: .now() + sharedSyncDebounceInterval, execute: workItem)
    }

    private static func performSharedMigration(allowWhenDisabled: Bool) {
        guard allowWhenDisabled || isSharedSyncEnabled else { return }
        do {
            guard let local = try localDatabase(), !(try local.pendingRecords().isEmpty) else { return }
            withSharedSyncActivity(allowWhenDisabled: allowWhenDisabled) {
                do {
                    guard let shared = try openSharedDatabase() else { return }
                    defer { shared.close() }
                    guard let local = try localDatabase() else { return }
                    _ = try migrate(local: local, into: shared)
                } catch {
                    NSLog("Yah input statistics sync failed: %@", error.localizedDescription)
                }
            }
        } catch {
            resetCachedLocalDatabase()
            NSLog("Yah input statistics sync failed: %@", error.localizedDescription)
        }
    }

    static func characterCount(in text: String) -> Int {
        text.reduce(into: 0) { if !$1.isWhitespace { $0 += 1 } }
    }

    static func dayKey(for date: Date = Date(), timeZone: TimeZone = .current) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return dayKey(for: date, calendar: calendar)
    }

    static func dayKey(for date: Date, calendar: Calendar) -> Int {
        let p = calendar.dateComponents([.year, .month, .day], from: date)
        return (p.year ?? 0) * 10_000 + (p.month ?? 0) * 100 + (p.day ?? 0)
    }

    static func date(forDayKey key: Int, calendar: Calendar? = nil) -> Date? {
        let resolved: Calendar = calendar ?? { var c = Calendar(identifier: .gregorian); c.timeZone = .current; return c }()
        return resolved.date(from: DateComponents(year: key / 10_000, month: (key / 100) % 100, day: key % 100, hour: 12))
    }

    static func level(for total: Int) -> Int {
        total > 0 ? max(1, Int((1 + sqrt(1 + 8 * Double(total) / 100)) / 2)) : 1
    }

    static func threshold(for level: Int) -> Int { 50 * max(0, level - 1) * max(0, level) }

    static func record(_ text: String, as source: InputStatisticsSource) {
        let count = characterCount(in: text)
        guard count > 0 else { return }
        let day = dayKey()
        queue.async {
            do {
                let (typed, voice) = (source == .typed ? count : 0, source == .voice ? count : 0)
                if let local = try localDatabase() {
                    do { try local.recordSource(day: day, typed: typed, voice: voice) }
                    catch { resetCachedLocalDatabase(); throw error }
                    scheduleCoalescedSharedSyncOnQueue()
                    return
                }
                guard isSharedSyncEnabled else { return }
                withSharedSyncActivity {
                    do {
                        guard let shared = try openSharedDatabase() else { throw InputStatisticsError.localStorageUnavailable }
                        defer { shared.close() }
                        try shared.increment(day: day, typed: typed, voice: voice)
                    } catch {
                        NSLog("Yah input statistics write failed: %@", error.localizedDescription)
                    }
                }
            } catch {
                NSLog("Yah input statistics write failed: %@", error.localizedDescription)
            }
        }
    }

    static func load(completion: @escaping (Result<InputStatisticsSnapshot, Error>) -> Void) {
        queue.async {
            let resultBox = LockedBox<Result<InputStatisticsSnapshot, Error>?>(nil)
            let ranShared = withSharedSyncActivity {
                do {
                    guard let shared = try openSharedDatabase() else {
                        resultBox.set(.success(InputStatisticsSnapshot(days: [:], sharedStorageAvailable: false)))
                        return
                    }
                    defer { shared.close() }
                    if let local = try localDatabase() { _ = try migrate(local: local, into: shared) }
                    resultBox.set(.success(InputStatisticsSnapshot(days: try shared.days(), sharedStorageAvailable: true)))
                } catch {
                    resultBox.set(.failure(error))
                }
            }
            if let result = resultBox.get() { completion(result); return }
            if !ranShared {
                do {
                    let days = try localDatabase()?.days() ?? [:]
                    completion(.success(InputStatisticsSnapshot(days: days, sharedStorageAvailable: false)))
                } catch {
                    resetCachedLocalDatabase()
                    completion(.failure(error))
                }
            }
        }
    }

    private static func openSharedDatabase() throws -> StatisticsDatabase? {
        let override = syncStateLock.withLock { sharedDirectoryOverride }
        let directory: URL?
        if let override {
            try FileManager.default.createDirectory(at: override, withIntermediateDirectories: true)
            directory = override
        } else {
            directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        }
        return try directory.map { try StatisticsDatabase(url: $0.appendingPathComponent("input-statistics.sqlite"), isShared: true) }
    }

    private static func localDatabase() throws -> StatisticsDatabase? {
        let override = syncStateLock.withLock { localDirectoryOverride }
        guard let directory = override ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let url = directory.appendingPathComponent("input-statistics.sqlite")
        if let cached = cachedLocalDatabase, cached.url == url { return cached.db }
        resetCachedLocalDatabase()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let db = try StatisticsDatabase(url: url, isShared: false)
        cachedLocalDatabase = (url, db)
        return db
    }

    private static func migrate(local: StatisticsDatabase, into shared: StatisticsDatabase) throws -> Int {
        let sourceID = try local.sourceID()
        let pending = try local.pendingRecords()
        guard !pending.isEmpty else { return 0 }
        let merged = try shared.merge(pending, sourceID: sourceID)
        try local.clearPending(merged)
        return merged.count
    }

    @discardableResult
    private static func withSharedSyncActivity(allowWhenDisabled: Bool = false, _ work: @escaping @Sendable () -> Void) -> Bool {
        guard allowWhenDisabled || isSharedSyncEnabled else { return false }
        #if os(iOS)
        let state = ExpiringActivityState()
        ProcessInfo.processInfo.performExpiringActivity(withReason: "InputStatisticsSharedSync") { expired in
            defer { state.finish(expired: expired) }
            guard !expired, (allowWhenDisabled || isSharedSyncEnabled), state.beginIfAllowed() else { return }
            work()
        }
        state.wait()
        return state.didRun
        #else
        work()
        return true
        #endif
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value
        init(_ value: Value) { self.storage = value }
        func set(_ value: Value) { lock.withLock { storage = value } }
        func get() -> Value { lock.withLock { storage } }
    }

    #if os(iOS)
    private final class ExpiringActivityState: @unchecked Sendable {
        private let lock = NSLock()
        private let finished = DispatchSemaphore(value: 0)
        private var started = false, completed = false

        var didRun: Bool { lock.withLock { started } }

        func beginIfAllowed() -> Bool {
            lock.withLock {
                guard !started, !completed else { return false }
                started = true
                return true
            }
        }

        func finish(expired: Bool) {
            let shouldSignal = lock.withLock { () -> Bool in
                // Let the in-flight non-expired execution close SQLite before signaling completion.
                if expired && started { return false }
                let signal = !completed
                completed = true
                return signal
            }
            if shouldSignal { finished.signal() }
        }

        func wait() { finished.wait() }
    }
    #endif
}

final class StatisticsDatabase {
    struct PendingRecord { let day, version, typed, voice: Int }

    private enum Stmt: Int, CaseIterable {
        case add, pendingUpsert, pendingSelect, clearPending, watermarkSelect, watermarkUpsert, daysSelect
    }

    private var handle: OpaquePointer?
    private var statements = [OpaquePointer?](repeating: nil, count: Stmt.allCases.count)
    private var cachedSourceID: String?

    init(url: URL, isShared: Bool) throws {
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &database, flags, nil) == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? L10n.text("SQLite 无法打开数据库", "SQLite could not open the database")
            if let database { sqlite3_close(database) }
            throw InputStatisticsError.database(message)
        }
        handle = database
        sqlite3_busy_timeout(database, 1_500)
        // Shared App Group SQLite must use DELETE journal mode to avoid -shm/-wal POSIX locks across suspension.
        if isShared {
            var persistWAL: Int32 = 0
            sqlite3_file_control(database, nil, SQLITE_FCNTL_PERSIST_WAL, &persistWAL)
            try? execute("PRAGMA wal_checkpoint(TRUNCATE)")
            try execute("PRAGMA journal_mode=DELETE")
        } else {
            try execute("PRAGMA journal_mode=WAL")
        }
        try execute("""
            CREATE TABLE IF NOT EXISTS days (day INTEGER PRIMARY KEY, typed INTEGER NOT NULL DEFAULT 0, voice INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS pending (day INTEGER PRIMARY KEY, version INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            """)
        if isShared {
            try execute("CREATE TABLE IF NOT EXISTS watermarks (source_id TEXT NOT NULL, day INTEGER NOT NULL, typed INTEGER NOT NULL, voice INTEGER NOT NULL, PRIMARY KEY (source_id, day));")
        }
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
    }

    deinit { close() }

    func close() {
        for i in statements.indices {
            if let stmt = statements[i] { sqlite3_finalize(stmt); statements[i] = nil }
        }
        guard let handle else { return }
        sqlite3_close(handle)
        self.handle = nil
    }

    func increment(day: Int, typed: Int, voice: Int) throws { try transaction { try add(day: day, typed: typed, voice: voice) } }

    func recordSource(day: Int, typed: Int, voice: Int) throws {
        try transaction {
            try add(day: day, typed: typed, voice: voice)
            try withCached(.pendingUpsert, sql: "INSERT INTO pending (day, version) VALUES (?, 1) ON CONFLICT(day) DO UPDATE SET version = version + 1") {
                bindInts($0, day)
                try stepDone($0)
            }
        }
    }

    func sourceID() throws -> String {
        if let cachedSourceID { return cachedSourceID }
        func readExisting() throws -> String? {
            let query = try prepare("SELECT value FROM metadata WHERE key = 'source-id'")
            defer { sqlite3_finalize(query) }
            let status = sqlite3_step(query)
            if status == SQLITE_ROW, let raw = sqlite3_column_text(query, 0) {
                guard sqlite3_step(query) == SQLITE_DONE else { throw databaseError() }
                return String(cString: raw)
            }
            guard status == SQLITE_DONE else { throw databaseError() }
            return nil
        }
        if let existing = try readExisting() { cachedSourceID = existing; return existing }
        let insert = try prepare("INSERT OR IGNORE INTO metadata (key, value) VALUES ('source-id', ?)")
        defer { sqlite3_finalize(insert) }
        bindText(insert, at: 1, UUID().uuidString)
        try stepDone(insert)
        guard let resolved = try readExisting() else { throw databaseError() }
        cachedSourceID = resolved
        return resolved
    }

    func pendingRecords() throws -> [PendingRecord] {
        try queryRows(.pendingSelect, sql: "SELECT pending.day, pending.version, days.typed, days.voice FROM pending JOIN days ON days.day = pending.day") {
            PendingRecord(day: colInt($0, 0), version: colInt($0, 1), typed: colInt($0, 2), voice: colInt($0, 3))
        }
    }

    func merge(_ records: [PendingRecord], sourceID: String) throws -> [PendingRecord] {
        try transaction {
            try withCached(.watermarkSelect, sql: "SELECT typed, voice FROM watermarks WHERE source_id = ? AND day = ?") { query in
                try withCached(.watermarkUpsert, sql: """
                    INSERT INTO watermarks (source_id, day, typed, voice) VALUES (?, ?, ?, ?)
                    ON CONFLICT(source_id, day) DO UPDATE SET typed = MAX(typed, excluded.typed), voice = MAX(voice, excluded.voice)
                    """) { upsert in
                    for record in records {
                        reset(query)
                        bindText(query, at: 1, sourceID)
                        bindInts(query, start: 2, record.day)
                        let status = sqlite3_step(query)
                        let prevTyped = status == SQLITE_ROW ? colInt(query, 0) : 0
                        let prevVoice = status == SQLITE_ROW ? colInt(query, 1) : 0
                        if status == SQLITE_ROW { guard sqlite3_step(query) == SQLITE_DONE else { throw databaseError() } }
                        else if status != SQLITE_DONE { throw databaseError() }

                        let typedDelta = max(0, record.typed - prevTyped)
                        let voiceDelta = max(0, record.voice - prevVoice)
                        if typedDelta > 0 || voiceDelta > 0 { try add(day: record.day, typed: typedDelta, voice: voiceDelta) }

                        reset(upsert)
                        bindText(upsert, at: 1, sourceID)
                        bindInts(upsert, start: 2, record.day, max(record.typed, prevTyped), max(record.voice, prevVoice))
                        try stepDone(upsert)
                    }
                }
            }
        }
        return records
    }

    func clearPending(_ records: [PendingRecord]) throws {
        guard !records.isEmpty else { return }
        try transaction {
            try withCached(.clearPending, sql: """
                DELETE FROM pending WHERE day = ? AND version = ?
                  AND EXISTS (SELECT 1 FROM days WHERE days.day = pending.day AND days.typed = ? AND days.voice = ?)
                """) { statement in
                for r in records {
                    reset(statement)
                    bindInts(statement, r.day, r.version, r.typed, r.voice)
                    try stepDone(statement)
                }
            }
        }
    }

    func days() throws -> [Int: InputStatisticsDay] {
        let rows = try queryRows(.daysSelect, sql: "SELECT day, typed, voice FROM days") {
            InputStatisticsDay(key: colInt($0, 0), typed: colInt($0, 1), voice: colInt($0, 2))
        }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })
    }

    private func add(day: Int, typed: Int, voice: Int) throws {
        try withCached(.add, sql: """
            INSERT INTO days (day, typed, voice) VALUES (?, ?, ?)
            ON CONFLICT(day) DO UPDATE SET typed = typed + excluded.typed, voice = voice + excluded.voice
            """) {
            bindInts($0, day, typed, voice)
            try stepDone($0)
        }
    }

    private func withCached<T>(_ id: Stmt, sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        let stmt: OpaquePointer
        if let existing = statements[id.rawValue] {
            reset(existing)
            stmt = existing
        } else {
            let prepared = try prepare(sql)
            statements[id.rawValue] = prepared
            stmt = prepared
        }
        defer { reset(stmt) }
        return try body(stmt)
    }

    private func queryRows<T>(_ id: Stmt, sql: String, map: (OpaquePointer) -> T) throws -> [T] {
        try withCached(id, sql: sql) { stmt in
            var rows: [T] = []
            var status = sqlite3_step(stmt)
            while status == SQLITE_ROW {
                rows.append(map(stmt))
                status = sqlite3_step(stmt)
            }
            guard status == SQLITE_DONE else { throw databaseError() }
            return rows
        }
    }

    private func reset(_ stmt: OpaquePointer) { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
    private func colInt(_ stmt: OpaquePointer, _ col: Int32) -> Int { Int(sqlite3_column_int64(stmt, col)) }
    private func bindInts(_ stmt: OpaquePointer, start: Int32 = 1, _ values: Int...) {
        for (i, value) in values.enumerated() { sqlite3_bind_int64(stmt, start + Int32(i), sqlite3_int64(value)) }
    }
    private func bindText(_ stmt: OpaquePointer, at index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try body(); try execute("COMMIT") }
        catch { try? execute("ROLLBACK"); throw error }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let handle else { throw databaseError() }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError() }
        return statement
    }

    private func execute(_ sql: String) throws {
        guard let handle else { throw databaseError() }
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &message) == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? databaseError().localizedDescription
            sqlite3_free(message)
            throw InputStatisticsError.database(detail)
        }
    }

    private func stepDone(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw databaseError() }
    }

    private func databaseError() -> InputStatisticsError {
        .database(handle.map { String(cString: sqlite3_errmsg($0)) } ?? L10n.text("SQLite 操作失败", "SQLite operation failed"))
    }
}
