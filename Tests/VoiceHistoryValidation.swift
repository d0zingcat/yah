import Foundation

@main
enum VoiceHistoryValidation {
    static func main() throws {
        let suite = "yah-voice-history-validation-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.json")
        let store = VoiceHistoryStore(fileURL: url, defaults: defaults)
        let key = "voiceHistoryRetentionDays"
        let now = Date()
        let day: TimeInterval = 86400

        expect(store.retentionDays == 7)
        defaults.set(42, forKey: key)
        expect(store.retentionDays == 7)
        defaults.removeObject(forKey: key)

        store.append("  first \n", at: now.addingTimeInterval(-60))
        store.append("second", at: now)
        store.append(" \n\t")
        expect(store.entries().map(\.text) == ["second", "first"])
        let reopened = VoiceHistoryStore(fileURL: url, defaults: defaults)
        expect(reopened.entries() == store.entries())

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let old = VoiceHistoryEntry(id: UUID(), text: "old", created: now.addingTimeInterval(-8 * day))
        let recent = VoiceHistoryEntry(id: UUID(), text: "recent", created: now.addingTimeInterval(-2 * day))
        try encoder.encode([old, recent]).write(to: url)
        expect(store.entries(now: now).map(\.text) == ["recent"])
        store.prune(now: now)
        var disk = try decoder.decode([VoiceHistoryEntry].self, from: Data(contentsOf: url))
        expect(disk.map(\.text) == ["recent"])
        store.retentionDays = 1
        disk = try decoder.decode([VoiceHistoryEntry].self, from: Data(contentsOf: url))
        expect(disk.isEmpty)

        store.append("delete me")
        store.append("keep me")
        let deleteID = store.entries().first { $0.text == "delete me" }!.id
        store.delete(id: deleteID)
        expect(store.entries().map(\.text) == ["keep me"])
        store.clear()
        expect(store.entries().isEmpty)

        store.append("clear on disable")
        store.retentionDays = 0
        expect(store.entries().isEmpty)
        disk = try decoder.decode([VoiceHistoryEntry].self, from: Data(contentsOf: url))
        expect(disk.isEmpty)
        store.append("not saved")
        expect(store.entries().isEmpty)
        store.retentionDays = 7
        try Data("invalid json".utf8).write(to: url)
        expect(store.entries().isEmpty)
        store.append("after corruption")
        expect(store.entries().map(\.text) == ["after corruption"])
        try Data("invalid json".utf8).write(to: url)
        store.retentionDays = 0
        disk = try decoder.decode([VoiceHistoryEntry].self, from: Data(contentsOf: url))
        expect(disk.isEmpty)
        store.retentionDays = 7

        let many = (0..<2000).map { index in
            VoiceHistoryEntry(id: UUID(), text: "\(index)", created: now.addingTimeInterval(Double(-2000 + index)))
        }
        try encoder.encode(many).write(to: url)
        store.append("newest", at: now)
        let capped = store.entries(now: now)
        expect(capped.count == 2000)
        expect(capped.first?.text == "newest")
        expect(!capped.contains { $0.text == "0" })
        disk = try decoder.decode([VoiceHistoryEntry].self, from: Data(contentsOf: url))
        expect(disk.count == 2000)

        print("Voice history validation passed.")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, line: UInt = #line) {
        guard condition() else { fatalError("Voice history validation failed at line \(line).") }
    }
}
