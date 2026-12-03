import Foundation

struct CommunitySchemes: Codable {
    struct Scheme: Codable {
        let id: String
        let name: String
        let alphabet: String?
    }

    let revision: UUID
    let schemes: [Scheme]

    static func root() throws -> URL {
        guard let shared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.local.yah.voice")
        else { throw CocoaError(.fileReadNoPermission) }
        return shared.appendingPathComponent("CommunityRime", isDirectory: true)
    }

    static func installed() -> Self? {
        guard let root = try? root(), let data = try? Data(contentsOf: root.appendingPathComponent("installed.json"))
        else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    static func schemaIDs(in folder: URL) throws -> [String] {
        let files = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        var ids: [String] = []
        for file in files where file.lastPathComponent.hasSuffix(".schema.yaml") {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            ids.append(String(file.lastPathComponent.dropLast(".schema.yaml".count)))
        }
        return ids.sorted()
    }

    func directory() throws -> URL {
        try Self.root().appendingPathComponent(revision.uuidString, isDirectory: true)
    }
}

struct PersonalLexicon {
    struct Entry: Hashable, Identifiable {
        struct Key: Hashable { let phrase: String; let code: String }
        let phrase: String
        let code: String
        let weight: Int32
        var id: Key { Key(phrase: phrase, code: code) }
    }

    enum ImportError: LocalizedError {
        case line(Int), encoding, empty, tooLarge, changed, dictionaryHeader
        var errorDescription: String? {
            switch self {
            case .line(let n): return L10n.text("第 \(n) 行格式有误。请用制表符分隔词条、字母编码和可选的整数权重。", "Line \(n) has an invalid format. Use tabs to separate the phrase, letter code, and optional integer weight.")
            case .dictionaryHeader:
                return L10n.text(
                    "无法识别或支持此 Rime 词典头。请选择含有行内词条的独立词典；依赖其他词典或使用不支持的列配置时，请用社区方案文件夹部署。",
                    "This Rime dictionary header is unrecognized or unsupported. Choose a standalone dictionary with inline entries. If it depends on other dictionaries or uses an unsupported column layout, import its community scheme folder."
                )
            case .encoding: return L10n.text("请使用 UTF-8 编码的文本文件。", "Use a UTF-8 text file.")
            case .empty: return L10n.text("没有找到可导入的词条。", "No entries to import.")
            case .tooLarge: return L10n.text("个人词库最多支持 4 MB 的 UTF-8 词条文本。", "The personal dictionary accepts up to 4 MB of UTF-8 text.")
            case .changed: return L10n.text("此词条已在其他窗口更改。请重新打开后编辑。", "This entry changed in another window. Reopen it to edit it.")
            }
        }
    }

    struct ImportPreview {
        struct Change {
            let entry: Entry
            let oldWeight: Int32?
        }

        let fileName: String
        let entries: [Entry]
        let baseline: [Entry]
        let sampleChanges: [Change]
        let addedCount: Int
        let updatedCount: Int
        let unchangedCount: Int
        let exceedsLimit: Bool

        var isAllUnchanged: Bool { addedCount == 0 && updatedCount == 0 }
        var canImport: Bool { !isAllUnchanged && !exceedsLimit }

        static func make(fileName: String, parsed: [Entry], current: [Entry]) -> ImportPreview {
            let incoming = merged([], parsed)
            let existing = keyed(current)
            var samples: [Change] = []
            var added = 0
            var updated = 0
            var unchanged = 0
            for entry in incoming {
                let oldWeight = existing[entry.id]?.weight
                if oldWeight == entry.weight {
                    unchanged += 1
                    continue
                }
                if oldWeight == nil {
                    added += 1
                } else {
                    updated += 1
                }
                if samples.count < 10 {
                    samples.append(Change(entry: entry, oldWeight: oldWeight))
                }
            }
            let result = merged(current, incoming)
            return ImportPreview(
                fileName: fileName, entries: incoming, baseline: current, sampleChanges: samples,
                addedCount: added, updatedCount: updated, unchangedCount: unchanged,
                exceedsLimit: serialize(result).utf8.count > textLimit
            )
        }

        func matches(current: [Entry]) -> Bool {
            keyed(baseline) == keyed(current)
        }

        func refreshed(current: [Entry]) -> ImportPreview {
            Self.make(fileName: fileName, parsed: entries, current: current)
        }
    }

    static let textLimit = 4 * 1024 * 1024
    private static let nineKeyHeader = "# Yah generated nine-key codes\n"

    static func file() throws -> URL {
        try CommunitySchemes.root().deletingLastPathComponent().appendingPathComponent("personal-phrases.txt")
    }

    static func parse(_ data: Data, rimeDictionary: Bool = false) throws -> [Entry] {
        guard data.count <= textLimit else { throw ImportError.tooLarge }
        guard var text = String(data: data, encoding: .utf8) else { throw ImportError.encoding }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        var start = lines.startIndex
        if rimeDictionary {
            guard let opening = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }),
                  let closing = lines[lines.index(after: opening)...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "..." })
            else { throw ImportError.dictionaryHeader }
            guard lines[..<opening].allSatisfy({
                let line = $0.trimmingCharacters(in: .whitespaces)
                return line.isEmpty || line.hasPrefix("#")
            }) else { throw ImportError.dictionaryHeader }
            for line in lines[lines.index(after: opening)..<closing] {
                let property = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                if property.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                if line.first?.isWhitespace == true { continue }
                let keyValue = property.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard keyValue.count == 2 else {
                    throw ImportError.dictionaryHeader
                }
                let key = keyValue[0].trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty, key.utf8.allSatisfy({
                    (97...122).contains($0) || (65...90).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
                }) else { throw ImportError.dictionaryHeader }
                if key == "import_tables" { throw ImportError.dictionaryHeader }
                if key == "columns" {
                    let value = keyValue[1].trimmingCharacters(in: .whitespaces)
                    guard value.hasPrefix("["), value.hasSuffix("]") else { throw ImportError.dictionaryHeader }
                    let order = value.dropFirst().dropLast().split(separator: ",", omittingEmptySubsequences: false)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                    guard order == ["text", "code", "weight"] || order == ["text", "code"] else {
                        throw ImportError.dictionaryHeader
                    }
                }
            }
            start = lines.index(after: closing)
        }
        var result: [Entry] = []
        for index in start..<lines.endIndex {
            let raw = lines[index]
            let line = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let fields = String(raw).components(separatedBy: "\t")
            guard (2...3).contains(fields.count) else { throw ImportError.line(index + 1) }
            let phrase = fields[0].trimmingCharacters(in: .whitespaces)
            let code = fields[1].lowercased().replacingOccurrences(of: "ü", with: "v")
                .filter { $0 != " " && $0 != "'" }
            let weight = fields.count == 3 ? Int32(fields[2].trimmingCharacters(in: .whitespaces)) : 0
            guard !phrase.isEmpty, phrase.rangeOfCharacter(from: .controlCharacters) == nil,
                  !code.isEmpty, code.utf8.allSatisfy({ (97...122).contains($0) }), let weight else {
                throw ImportError.line(index + 1)
            }
            result.append(Entry(phrase: phrase, code: code, weight: weight))
        }
        guard !result.isEmpty else { throw ImportError.empty }
        return result
    }

    static func serialize(_ entries: [Entry]) -> String {
        entries.map { "\($0.phrase)\t\($0.code)\t\($0.weight)\n" }.joined()
    }

    private static func keyed(_ entries: [Entry]) -> [Entry.Key: Entry] {
        var result: [Entry.Key: Entry] = [:]
        for entry in entries { result[entry.id] = entry }
        return result
    }

    static func merged(_ existing: [Entry], _ updates: [Entry]) -> [Entry] {
        var keyed = keyed(existing)
        for entry in updates { keyed[entry.id] = entry }
        return keyed.values.sorted {
            if $0.code != $1.code { return $0.code < $1.code }
            if $0.weight != $1.weight { return $0.weight > $1.weight }
            return $0.phrase < $1.phrase
        }
    }

    static func table(_ entries: [Entry]) throws -> Data {
        let text = serialize(entries)
        guard text.utf8.count <= textLimit else { throw ImportError.tooLarge }
        let layout = Array("AAABBBCCCDDDEEEFFFFGGGHHHH".utf8)
        var aliases: [Entry.Key: Entry] = [:]
        for entry in entries {
            let code = String(decoding: entry.code.utf8.map { layout[Int($0) - 97] }, as: UTF8.self)
            let alias = Entry(phrase: entry.phrase, code: code, weight: entry.weight)
            if let old = aliases[alias.id], old.weight >= alias.weight { continue }
            aliases[alias.id] = alias
        }
        return Data((text + nineKeyHeader + serialize(merged([], Array(aliases.values)))).utf8)
    }

    static func load() throws -> [Entry] {
        try load(from: file())
    }

    static func load(from url: URL) throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let text = try String(contentsOf: url, encoding: .utf8)
        let end = text.range(of: nineKeyHeader)?.lowerBound ?? text.endIndex
        let body = Data(text[..<end].utf8)
        return body.isEmpty ? [] : try parse(body)
    }
}

actor PersonalLexiconStore {
    private enum EditError: LocalizedError {
        case duplicate

        var errorDescription: String? {
            L10n.text("已有相同词条和编码，请使用其他词条或编码。",
                      "This phrase and code already exist. Choose a different phrase or code.")
        }
    }

    static let shared = PersonalLexiconStore()
    private let destination: URL?

    init(destination: URL? = nil) {
        self.destination = destination
    }

    func load() throws -> [PersonalLexicon.Entry] {
        try PersonalLexicon.load(from: file())
    }

    private func file() throws -> URL {
        try destination ?? PersonalLexicon.file()
    }

    private func write(_ entries: [PersonalLexicon.Entry]) throws {
        try PersonalLexicon.table(entries).write(to: file(), options: [.atomic, .completeFileProtection])
    }

    func change(removing old: PersonalLexicon.Entry? = nil, adding updates: [PersonalLexicon.Entry] = []) throws -> [PersonalLexicon.Entry] {
        var current = try load()
        if let old {
            guard let index = current.firstIndex(of: old) else { throw PersonalLexicon.ImportError.changed }
            guard !updates.contains(where: { update in
                update.id != old.id && current.contains { $0.id == update.id }
            }) else { throw EditError.duplicate }
            current.remove(at: index)
        }
        let result = PersonalLexicon.merged(current, updates)
        try write(result)
        return result
    }

    enum ApplyOutcome {
        case applied(entries: [PersonalLexicon.Entry], added: Int, updated: Int)
        case stale(PersonalLexicon.ImportPreview)
    }

    func previewImport(from url: URL) throws -> PersonalLexicon.ImportPreview {
        let parsed = try readImport(from: url)
        return PersonalLexicon.ImportPreview.make(fileName: url.lastPathComponent, parsed: parsed, current: try load())
    }

    private func readImport(from url: URL) throws -> [PersonalLexicon.Entry] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try handle.seekToEnd() <= PersonalLexicon.textLimit else { throw PersonalLexicon.ImportError.tooLarge }
        try handle.seek(toOffset: 0)
        let data = try handle.read(upToCount: PersonalLexicon.textLimit + 1) ?? Data()
        let dictionary = url.lastPathComponent.lowercased().hasSuffix(".dict.yaml")
        return try PersonalLexicon.parse(data, rimeDictionary: dictionary)
    }

    func apply(_ preview: PersonalLexicon.ImportPreview) throws -> ApplyOutcome {
        let current = try load()
        guard preview.matches(current: current) else { return .stale(preview.refreshed(current: current)) }
        guard !preview.exceedsLimit else { throw PersonalLexicon.ImportError.tooLarge }
        guard !preview.isAllUnchanged else { return .applied(entries: current, added: 0, updated: 0) }
        let result = PersonalLexicon.merged(current, preview.entries)
        try write(result)
        return .applied(entries: result, added: preview.addedCount, updated: preview.updatedCount)
    }
}
