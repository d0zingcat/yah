import Foundation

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

        print("Input statistics boundary validation passed.")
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
