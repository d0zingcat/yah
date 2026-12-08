import Foundation

struct VoiceHistoryEntry: Codable, Identifiable, Equatable {
    let id: UUID
    let text: String
    let created: Date
}

struct VoiceHistoryDayGroup: Identifiable, Equatable {
    let day: Date
    let entries: [VoiceHistoryEntry]

    var id: Date { day }
}

enum VoiceHistorySearch {
    static func normalizedQuery(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func filter(_ entries: [VoiceHistoryEntry], query: String) -> [VoiceHistoryEntry] {
        let normalized = normalizedQuery(query)
        guard !normalized.isEmpty else { return entries }
        return entries.filter { $0.text.localizedCaseInsensitiveContains(normalized) }
    }

    static func groups(from entries: [VoiceHistoryEntry], calendar: Calendar = .current) -> [VoiceHistoryDayGroup] {
        let sorted = entries.sorted { $0.created > $1.created }
        let byDay = Dictionary(grouping: sorted) { calendar.startOfDay(for: $0.created) }
        return byDay.map { day, entries in
            VoiceHistoryDayGroup(day: day, entries: entries)
        }
        .sorted { $0.day > $1.day }
    }

    static func filteredGroups(from entries: [VoiceHistoryEntry], query: String, calendar: Calendar = .current) -> [VoiceHistoryDayGroup] {
        groups(from: filter(entries, query: query), calendar: calendar)
    }
}

enum VoiceHistoryRetention {
    static let values = [0, 1, 3, 7, 30, 90]
    static let defaultDays = 7

    static func displayName(_ days: Int, locale: Locale) -> String {
        guard days > 0 else { return L10n.text("不保存", "Don’t save") }
        let count = days.formatted(.number.locale(locale))
        return L10n.text("\(count) 天", days == 1 ? "\(count) day" : "\(count) days")
    }
}

final class VoiceHistoryStore {
    static var reportError: (String) -> Void = { message in NSLog("Voice history: %@", message) }

    static let shared: VoiceHistoryStore = {
        let directory = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.local.yah.voice"
        ) ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return VoiceHistoryStore(
            fileURL: directory.appendingPathComponent("voice-history.json"),
            defaults: UserDefaults(suiteName: "group.local.yah.voice") ?? .standard,
            onError: { reportError($0) }
        )
    }()

    private static let retentionKey = "voiceHistoryRetentionDays"
    private let fileURL: URL
    private let defaults: UserDefaults
    private let onError: (String) -> Void
    private let queue = DispatchQueue(label: "local.yah.voice-history")
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    init(fileURL: URL, defaults: UserDefaults, onError: @escaping (String) -> Void = { message in
        NSLog("Voice history: %@", message)
    }) {
        self.fileURL = fileURL
        self.defaults = defaults
        self.onError = onError
    }

    var retentionDays: Int {
        get { queue.sync { currentRetention } }
        set {
            queue.sync {
                let value = VoiceHistoryRetention.values.contains(newValue) ? newValue : VoiceHistoryRetention.defaultDays
                defaults.set(value, forKey: Self.retentionKey)
                if value == 0 {
                    save([])
                } else {
                    pruneLocked(now: Date())
                }
            }
        }
    }

    func append(_ text: String, at date: Date = Date()) {
        queue.sync {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let days = currentRetention
            guard days != 0, !trimmed.isEmpty, var items = load() else { return }
            items.append(VoiceHistoryEntry(id: UUID(), text: trimmed, created: date))
            save(retained(items, days: days, now: Date()))
        }
    }

    func entries(now: Date = Date()) -> [VoiceHistoryEntry] {
        queue.sync { retained(load() ?? [], days: currentRetention, now: now) }
    }

    func prune(now: Date = Date()) {
        queue.sync { pruneLocked(now: now) }
    }

    func delete(id: UUID) {
        queue.sync {
            guard let items = load() else { return }
            save(items.filter { $0.id != id })
        }
    }

    func clear() {
        queue.sync { save([]) }
    }

    private var currentRetention: Int {
        guard let value = defaults.object(forKey: Self.retentionKey) as? Int,
              VoiceHistoryRetention.values.contains(value) else { return VoiceHistoryRetention.defaultDays }
        return value
    }

    private func retained(_ items: [VoiceHistoryEntry], days: Int, now: Date) -> [VoiceHistoryEntry] {
        guard days > 0 else { return [] }
        let cutoff = now.addingTimeInterval(-Double(days) * 86400)
        return Array(items.filter { $0.created >= cutoff }.sorted { $0.created > $1.created }.prefix(2000))
    }

    private func pruneLocked(now: Date) {
        guard let items = load() else { return }
        let kept = retained(items, days: currentRetention, now: now)
        if kept != items { save(kept) }
    }

    private func load() -> [VoiceHistoryEntry]? {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            if (error as NSError).domain == NSCocoaErrorDomain,
               (error as NSError).code == NSFileReadNoSuchFileError { return [] }
            onError("读取转写历史失败：\(error.localizedDescription)")
            return nil
        }
        do {
            return try decoder.decode([VoiceHistoryEntry].self, from: data)
        } catch {
            onError("转写历史损坏：\(error.localizedDescription)")
            return []
        }
    }

    private func save(_ items: [VoiceHistoryEntry]) {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
            let options: Data.WritingOptions = [.atomic, .completeFileProtection]
            #else
            let options: Data.WritingOptions = [.atomic]
            #endif
            try encoder.encode(items).write(to: fileURL, options: options)
        } catch {
            onError("保存转写历史失败：\(error.localizedDescription)")
        }
    }
}
