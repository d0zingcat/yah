import Foundation
import SQLite3

@main
enum InputStatisticsValidation {
    static func main() throws {
        let formatter = ISO8601DateFormatter()
        let beforeMidnight = formatter.date(from: "2026-11-28T07:59:59Z")!
        let afterMidnight = formatter.date(from: "2026-11-28T08:00:00Z")!
        let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
        expect(InputStatisticsStore.dayKey(for: beforeMidnight, timeZone: losAngeles) == 20261127)
        expect(InputStatisticsStore.dayKey(for: afterMidnight, timeZone: losAngeles) == 20261128)
        expect(InputStatisticsStore.dayKey(for: afterMidnight, timeZone: TimeZone(identifier: "Asia/Tokyo")!) == 20261128)

        let decoded = InputStatisticsStore.date(forDayKey: 20261128)!
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = .current
        let dateParts = gregorian.dateComponents([.year, .month, .day], from: decoded)
        expect(dateParts.year == 2026 && dateParts.month == 11 && dateParts.day == 28)
        expect(InputStatisticsStore.characterCount(in: "Hi 你好👩‍💻！") == 6)
        expect(InputStatisticsStore.characterCount(in: " \n\t") == 0)
        expect(InputStatisticsStore.level(for: 99) == 1)
        expect(InputStatisticsStore.level(for: 100) == 2)
        expect(InputStatisticsStore.level(for: 250) == 2)
        expect(InputStatisticsStore.threshold(for: 3) == 300)

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("yah-input-statistics-validation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let local = try StatisticsDatabase(url: folder.appendingPathComponent("local.sqlite"), isShared: false)
        let shared = try StatisticsDatabase(url: folder.appendingPathComponent("shared.sqlite"), isShared: true)
        let sourceID = try local.sourceID()

        try local.recordSource(day: 20261128, typed: 2, voice: 0)
        var batch = try local.pendingRecords()
        var merged = try shared.merge(batch, sourceID: sourceID)
        try local.clearPending(merged)
        var storedDays = try shared.days()
        expect(storedDays[20261128]?.total == 2)

        try local.recordSource(day: 20261128, typed: 3, voice: 0)
        batch = try local.pendingRecords()
        _ = try shared.merge(batch, sourceID: sourceID)
        _ = try shared.merge(batch, sourceID: sourceID)
        try local.clearPending(batch)
        storedDays = try shared.days()
        expect(storedDays[20261128]?.typed == 5)
        expect(storedDays[20261128]?.total == 5)

        try local.recordSource(day: 20261128, typed: 0, voice: 3)
        batch = try local.pendingRecords()
        merged = try shared.merge(batch, sourceID: sourceID)
        _ = try shared.merge(batch, sourceID: sourceID)
        try local.clearPending(merged)
        storedDays = try shared.days()
        expect(storedDays[20261128]?.typed == 5)
        expect(storedDays[20261128]?.voice == 3)
        expect(storedDays[20261128]?.total == 8)

        try local.recordSource(day: 20261129, typed: 1, voice: 0)
        batch = try local.pendingRecords()
        merged = try shared.merge(batch, sourceID: sourceID)
        try local.clearPending(merged)
        storedDays = try shared.days()
        expect(storedDays[20261129]?.total == 1)
        expect(storedDays[20261128]?.total == 8)

        try local.recordSource(day: 20261130, typed: 2, voice: 0)
        let earlierBatch = try local.pendingRecords()
        try local.recordSource(day: 20261130, typed: 3, voice: 0)
        let committedEarlierBatch = try shared.merge(earlierBatch, sourceID: sourceID)
        try local.clearPending(committedEarlierBatch)
        batch = try local.pendingRecords()
        expect(batch.contains(where: { $0.day == 20261130 && $0.typed == 5 }))
        merged = try shared.merge(batch, sourceID: sourceID)
        try local.clearPending(merged)
        storedDays = try shared.days()
        expect(storedDays[20261130]?.total == 5)

        try local.recordSource(day: 20261204, typed: 1, voice: 2)
        try local.recordSource(day: 20261205, typed: 3, voice: 4)
        let multiDayBatch = try local.pendingRecords()
        try local.recordSource(day: 20261204, typed: 0, voice: 0)
        let multiDayMerged = try shared.merge(multiDayBatch, sourceID: sourceID)
        try local.clearPending(multiDayMerged)
        let newerVersion = try local.pendingRecords()
        expect(newerVersion.count == 1 && newerVersion[0].day == 20261204)
        expect(newerVersion[0].version == 2 && newerVersion[0].typed == 1 && newerVersion[0].voice == 2)
        merged = try shared.merge(newerVersion, sourceID: sourceID)
        try local.clearPending(merged)
        storedDays = try shared.days()
        expect(storedDays[20261204]?.total == 3 && storedDays[20261205]?.total == 7)

        let overlappingLocal = try StatisticsDatabase(url: folder.appendingPathComponent("local.sqlite"), isShared: false)
        let overlappingShared = try StatisticsDatabase(url: folder.appendingPathComponent("shared.sqlite"), isShared: true)
        try validateStaleClear(local: local, otherLocal: overlappingLocal, shared: shared,
                               otherShared: overlappingShared, sourceID: sourceID,
                               day: 20261201, typed: 4, voice: 0)
        try validateStaleClear(local: local, otherLocal: overlappingLocal, shared: shared,
                               otherShared: overlappingShared, sourceID: sourceID,
                               day: 20261202, typed: 0, voice: 5)
        try validateStaleClear(local: local, otherLocal: overlappingLocal, shared: shared,
                               otherShared: overlappingShared, sourceID: sourceID,
                               day: 20261203, typed: 4, voice: 5)

        var heatmapCalendar = Calendar(identifier: .gregorian)
        heatmapCalendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        heatmapCalendar.firstWeekday = 2
        heatmapCalendar.minimumDaysInFirstWeek = 4
        // 20261201 is a Tuesday.
        let heatmapToday = 20261201
        func heatmapDayKey(for date: Date) -> Int {
            let parts = heatmapCalendar.dateComponents([.year, .month, .day], from: date)
            return (parts.year ?? 0) * 10_000 + (parts.month ?? 0) * 100 + (parts.day ?? 0)
        }
        func heatmapDate(forDayKey key: Int) -> Date {
            var parts = DateComponents()
            parts.year = key / 10_000
            parts.month = (key / 100) % 100
            parts.day = key % 100
            parts.hour = 12
            return heatmapCalendar.date(from: parts)!
        }
        func heatmapIntensity(in heatmap: InputStatisticsHeatmap, dayKey: Int) -> Int? {
            for column in heatmap.columns {
                for cell in column {
                    if cell?.dayKey == dayKey { return cell?.intensity }
                }
            }
            return nil
        }

        let emptyHeatmap = InputStatisticsHeatmap(days: [:], endingOn: heatmapToday, weeks: 20, calendar: heatmapCalendar)
        expect(emptyHeatmap.columns.count == 20)
        expect(emptyHeatmap.columns.allSatisfy { $0.count == 7 })
        expect(emptyHeatmap.columns[19][0]?.dayKey == 20261130)
        expect(emptyHeatmap.columns[19][1]?.dayKey == 20261201)
        expect(emptyHeatmap.columns[19][2] == nil)
        expect(emptyHeatmap.columns[19][3] == nil)
        expect(emptyHeatmap.columns[19][4] == nil)
        expect(emptyHeatmap.columns[19][5] == nil)
        expect(emptyHeatmap.columns[19][6] == nil)
        let heatmapLastMonday = heatmapCalendar.dateInterval(of: .weekOfYear, for: heatmapDate(forDayKey: heatmapToday))!.start
        expect(heatmapDayKey(for: heatmapLastMonday) == 20261130)
        let heatmapFirstMonday = heatmapCalendar.date(byAdding: .weekOfYear, value: -19, to: heatmapLastMonday)!
        expect(emptyHeatmap.columns[0][0]?.dayKey == heatmapDayKey(for: heatmapFirstMonday))
        expect(emptyHeatmap.columns.flatMap { $0 }.compactMap { $0 }.allSatisfy { $0.intensity == 0 })
        expect(emptyHeatmap.activeDays == 0 && emptyHeatmap.windowTotal == 0)
        expect(emptyHeatmap.longestStreak == 0 && emptyHeatmap.currentStreak == 0)

        // Quartiles over 1...8 (nearest-rank thresholds p25 = 2, p50 = 4, p75 = 6).
        var quartileDays: [Int: InputStatisticsDay] = [:]
        for (offset, total) in [1, 2, 3, 4, 5, 6, 7, 8].enumerated() {
            let date = heatmapCalendar.date(byAdding: .day, value: offset, to: heatmapDate(forDayKey: 20261124))!
            let key = heatmapDayKey(for: date)
            quartileDays[key] = InputStatisticsDay(key: key, typed: total, voice: 0)
        }
        let quartileHeatmap = InputStatisticsHeatmap(days: quartileDays, endingOn: heatmapToday, weeks: 4, calendar: heatmapCalendar)
        expect(heatmapIntensity(in: quartileHeatmap, dayKey: 20261124) == 1)
        expect(heatmapIntensity(in: quartileHeatmap, dayKey: 20261125) == 1)
        expect(heatmapIntensity(in: quartileHeatmap, dayKey: 20261126) == 2)
        expect(heatmapIntensity(in: quartileHeatmap, dayKey: 20261127) == 2)
        expect(heatmapIntensity(in: quartileHeatmap, dayKey: 20261128) == 3)
        expect(heatmapIntensity(in: quartileHeatmap, dayKey: 20261129) == 3)
        expect(heatmapIntensity(in: quartileHeatmap, dayKey: 20261130) == 4)
        expect(heatmapIntensity(in: quartileHeatmap, dayKey: 20261201) == 4)
        expect(quartileHeatmap.activeDays == 8 && quartileHeatmap.windowTotal == 36)

        // Equal non-zero totals share the top intensity; zero stays 0.
        let equalDays: [Int: InputStatisticsDay] = [
            20261128: InputStatisticsDay(key: 20261128, typed: 3, voice: 2),
            20261129: InputStatisticsDay(key: 20261129, typed: 5, voice: 0),
            20261130: InputStatisticsDay(key: 20261130, typed: 0, voice: 5),
        ]
        let equalHeatmap = InputStatisticsHeatmap(days: equalDays, endingOn: heatmapToday, weeks: 2, calendar: heatmapCalendar)
        expect(heatmapIntensity(in: equalHeatmap, dayKey: 20261128) == 4)
        expect(heatmapIntensity(in: equalHeatmap, dayKey: 20261129) == 4)
        expect(heatmapIntensity(in: equalHeatmap, dayKey: 20261130) == 4)
        expect(heatmapIntensity(in: equalHeatmap, dayKey: 20261127) == 0)
        expect(heatmapIntensity(in: equalHeatmap, dayKey: 20261201) == 0)

        // Streaks: today is empty, so the current streak counts back through yesterday.
        var streakDays: [Int: InputStatisticsDay] = [:]
        for key in [20261120, 20261121, 20261126, 20261127, 20261128, 20261129, 20261130] {
            streakDays[key] = InputStatisticsDay(key: key, typed: 10, voice: 0)
        }
        let gapHeatmap = InputStatisticsHeatmap(days: streakDays, endingOn: heatmapToday, weeks: 4, calendar: heatmapCalendar)
        expect(gapHeatmap.activeDays == 7 && gapHeatmap.windowTotal == 70)
        expect(gapHeatmap.currentStreak == 5)
        expect(gapHeatmap.longestStreak == 5)
        streakDays[heatmapToday] = InputStatisticsDay(key: heatmapToday, typed: 10, voice: 0)
        let todayHeatmap = InputStatisticsHeatmap(days: streakDays, endingOn: heatmapToday, weeks: 4, calendar: heatmapCalendar)
        expect(todayHeatmap.currentStreak == 6)
        expect(todayHeatmap.longestStreak == 6)
        expect(todayHeatmap.activeDays == 8)

        // Month labels land on the first column whose Monday-week holds the 1st.
        // Trailing-edge rule drops column > weeks - 3, so the December label at
        // column 19 of this 20-week grid (19 > 20 - 3) is excluded.
        expect(emptyHeatmap.monthLabels.map(\.column) == [1, 6, 10, 14])
        expect(emptyHeatmap.monthLabels.map(\.month) == [8, 9, 10, 11])
        for label in emptyHeatmap.monthLabels {
            let mondayDate = heatmapDate(forDayKey: emptyHeatmap.columns[label.column][0]!.dayKey)
            var holdsFirst = false
            for row in 0..<7 {
                let date = heatmapCalendar.date(byAdding: .day, value: row, to: mondayDate)!
                let parts = heatmapCalendar.dateComponents([.day, .month], from: date)
                if parts.day == 1 {
                    holdsFirst = true
                    expect(parts.month == label.month)
                }
            }
            expect(holdsFirst)
        }
        // Spacing invariants hold on a full-year window too.
        let wideHeatmap = InputStatisticsHeatmap(days: [:], endingOn: heatmapToday, weeks: 53, calendar: heatmapCalendar)
        expect(wideHeatmap.columns.count == 53)
        var previousLabelColumn = -100
        for label in wideHeatmap.monthLabels {
            expect(label.column - previousLabelColumn >= 3)
            previousLabelColumn = label.column
        }
        if let first = wideHeatmap.monthLabels.first, first.column == 0 {
            expect(wideHeatmap.monthLabels[1].column - first.column > 3)
        }
        // Trailing-edge rule drops the December label at the last column (52 > 53 - 3),
        // so November is the last visible label on the full-year window.
        expect(wideHeatmap.monthLabels.last?.month == 11)
        // 21-week grid from the simulator screenshot: the December label at
        // column 20 (20 > 21 - 3) is dropped while August through November remain.
        let edgeHeatmap = InputStatisticsHeatmap(days: [:], endingOn: heatmapToday, weeks: 21, calendar: heatmapCalendar)
        expect(edgeHeatmap.monthLabels.map(\.month) == [8, 9, 10, 11])

        try validateLifecycleAndJournalModes(in: folder)

        print("Input statistics boundary validation passed.")
    }

    private static func validateLifecycleAndJournalModes(in root: URL) throws {
        let localDir = root.appendingPathComponent("store-local", isDirectory: true)
        let sharedDir = root.appendingPathComponent("store-shared", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)

        let sharedDBURL = sharedDir.appendingPathComponent("input-statistics.sqlite")
        let walDB = try StatisticsDatabase(url: sharedDBURL, isShared: false)
        try walDB.increment(day: 20261202, typed: 1, voice: 0)
        let walMode = try pragmaJournalMode(at: sharedDBURL)
        expect(walMode == "wal")
        expect(FileManager.default.fileExists(atPath: sharedDBURL.path + "-wal")
            || FileManager.default.fileExists(atPath: sharedDBURL.path + "-shm"))
        walDB.close()
        walDB.close()

        let convertedShared = try StatisticsDatabase(url: sharedDBURL, isShared: true)
        let convertedMode = try pragmaJournalMode(at: sharedDBURL)
        expect(convertedMode == "delete")
        convertedShared.close()
        expect(!FileManager.default.fileExists(atPath: sharedDBURL.path + "-wal"))
        expect(!FileManager.default.fileExists(atPath: sharedDBURL.path + "-shm"))

        InputStatisticsStore.configureDirectoriesForTesting(local: localDir, shared: sharedDir)
        defer {
            InputStatisticsStore.configureDirectoriesForTesting(local: nil, shared: nil)
            InputStatisticsStore.setSharedSyncEnabled(true)
        }

        // With shared sync disabled, record() writes locally and skips shared DB.
        InputStatisticsStore.setSharedSyncEnabled(false)
        InputStatisticsStore.record("abc", as: .typed)
        InputStatisticsStore.drainSharedWork(timeout: 2.0)

        let sharedBeforeEnable = try StatisticsDatabase(url: sharedDBURL, isShared: true)
        let beforeDays = try sharedBeforeEnable.days()
        sharedBeforeEnable.close()
        let today = InputStatisticsStore.dayKey()
        expect(beforeDays[today] == nil)

        let localCheck = try StatisticsDatabase(url: localDir.appendingPathComponent("input-statistics.sqlite"), isShared: false)
        let localDays = try localCheck.days()
        let localPending = try localCheck.pendingRecords()
        expect(localDays[today]?.typed == 3)
        expect(localPending.count == 1)
        localCheck.close()

        // Re-enabling shared sync and syncing migrates pending local records into shared.
        InputStatisticsStore.setSharedSyncEnabled(true)
        InputStatisticsStore.syncPendingToShared()
        InputStatisticsStore.drainSharedWork(timeout: 2.0)

        let sharedAfterSync = try StatisticsDatabase(url: sharedDBURL, isShared: true)
        let afterDays = try sharedAfterSync.days()
        expect(afterDays[today]?.typed == 3)
        sharedAfterSync.close()
        expect(!FileManager.default.fileExists(atPath: sharedDBURL.path + "-wal"))
        expect(!FileManager.default.fileExists(atPath: sharedDBURL.path + "-shm"))
    }

    private static func pragmaJournalMode(at url: URL) throws -> String {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            fatalError("Failed to open SQLite DB for PRAGMA inspection")
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA journal_mode", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            fatalError("Failed to prepare PRAGMA journal_mode")
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else {
            fatalError("Failed to read PRAGMA journal_mode")
        }
        return String(cString: text).lowercased()
    }

    private static func validateStaleClear(
        local: StatisticsDatabase, otherLocal: StatisticsDatabase,
        shared: StatisticsDatabase, otherShared: StatisticsDatabase,
        sourceID: String, day: Int, typed: Int, voice: Int
    ) throws {
        try local.recordSource(day: day, typed: 2, voice: 3)
        let first = try local.pendingRecords()
        let stale = try otherLocal.pendingRecords()
        expect(first.count == 1 && stale.count == 1)
        expect(first[0].version == 1 && stale[0].version == 1)

        let firstMerged = try shared.merge(first, sourceID: sourceID)
        let staleMerged = try otherShared.merge(stale, sourceID: sourceID)
        try local.clearPending(firstMerged)
        try otherLocal.recordSource(day: day, typed: typed, voice: voice)
        let replacement = try local.pendingRecords()
        expect(replacement.count == 1 && replacement[0].version == stale[0].version)
        try otherLocal.clearPending(staleMerged)

        let pending = try local.pendingRecords()
        expect(pending.count == 1 && pending[0].day == day)
        expect(pending[0].typed == 2 + typed && pending[0].voice == 3 + voice)
        let latestMerged = try shared.merge(pending, sourceID: sourceID)
        _ = try otherShared.merge(pending, sourceID: sourceID)
        _ = try otherShared.merge(stale, sourceID: sourceID)
        try local.clearPending(latestMerged)
        try otherLocal.clearPending(staleMerged)
        let remaining = try local.pendingRecords()
        expect(remaining.isEmpty)
        let result = try shared.days()[day]
        expect(result?.typed == 2 + typed && result?.voice == 3 + voice)
    }

    private static func expect(_ condition: @autoclosure () -> Bool, line: UInt = #line) {
        guard condition() else { fatalError("Input statistics validation failed at line \(line).") }
    }
}
