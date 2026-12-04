import Foundation

@main
enum PersonalLexiconValidation {
    private static var failures = 0

    static func main() async throws {
        expectLineError("词条\tci\t", line: 1)
        expectLineError("\t词条\tci\n", line: 1)
        expectLineError("# comment\n词条\tci\t  \n", line: 2)
        expectLineError("词条\tci\t2147483648\n", line: 1)
        expectLineError("词条\tci1\n", line: 1)
        expectHeaderError("---\n'columns': [code, text]\n...\nabc\tdef\n")
        expectHeaderError("---\n\"import_tables\": [other]\n...\n词条\tci\n")
        expectHeaderError("---\n{columns: [code, text]}\n...\nabc\tdef\n")
        expectHeaderError("---\ncolumns: [text, co de]\n...\n词条\tci\n")
        expectHeaderError("---\ncolumns: [code, text]\n...\nabc\tdef\n")
        expectHeaderError("---\ncolumns:\n  - text\n  - code\n...\n词条\tci\n")
        expectHeaderError("---\nimport_tables:\n  - other\n...\n词条\tci\n")
        expectHeaderError("not a comment\n---\nname: test\n...\n词条\tci\n")
        expectHeaderError("---\nname: test\n词条\tci\n")
        do {
            _ = try PersonalLexicon.parse(Data("---\nname: test\n...\n词条\tci\t\n".utf8), rimeDictionary: true)
            fail("Expected dictionary entry line error")
        } catch PersonalLexicon.ImportError.line(let line) {
            expect(line == 4)
        } catch { fail("Unexpected error: \(error)") }

        let expected = [
            PersonalLexicon.Entry(phrase: "你好", code: "nihao", weight: 10),
            PersonalLexicon.Entry(phrase: "绿", code: "lv", weight: 0)
        ]
        try expect(PersonalLexicon.parse(Data("\u{FEFF} # comment\r\n 你好 \tNI' HAO\t 10 \r\n绿\tLÜ\r\n".utf8)) == expected)
        try expect(PersonalLexicon.parse(Data(PersonalLexicon.serialize(expected).utf8)) == expected)
        let dictionary = "# Rime dictionary\r\n---\r\nname: test\r\nversion: \"1.0\"\r\ncolumns: [ text, code, weight ] # default\r\n...\r\n你好\tni hao\t10\r\n绿\tlv\r\n"
        try expect(PersonalLexicon.parse(Data(dictionary.utf8), rimeDictionary: true) == expected)
        let implicitColumns = "---\nname: test\nsort: by_weight\n...\n你好\tni hao\t10\n绿\tlv\n"
        try expect(PersonalLexicon.parse(Data(implicitColumns.utf8), rimeDictionary: true) == expected)
        let nestedEncoder = "---\nname: wubi\nversion: \"1.0\"\nsort: by_weight\nencoder:\n  rules:\n    - length_equal: 2\n      formula: \"AaAbBaBb\"\n...\n工\ta\t10\n"
        try expect(PersonalLexicon.parse(Data(nestedEncoder.utf8), rimeDictionary: true)
            == [PersonalLexicon.Entry(phrase: "工", code: "a", weight: 10)])
        let nestedListColon = "---\nname: test\nencoder:\n  exclude_patterns:\n    - '^z.*$'\n  rules:\n    - length_in_range: [3, 10]\n...\n词条\tci\n"
        try expect(PersonalLexicon.parse(Data(nestedListColon.utf8), rimeDictionary: true)
            == [PersonalLexicon.Entry(phrase: "词条", code: "ci", weight: 0)])
        let twoColumns = "---\ncolumns: [text, code]\n...\n绿\tlv\n"
        try expect(PersonalLexicon.parse(Data(twoColumns.utf8), rimeDictionary: true) == [expected[1]])
        let bundled = try Data(contentsOf: URL(fileURLWithPath: "Shared/RimeData/yah.dict.yaml"))
        try expect(!PersonalLexicon.parse(bundled, rimeDictionary: true).isEmpty)
        expect(PersonalLexicon.merged(expected, [PersonalLexicon.Entry(phrase: "绿", code: "lv", weight: 9)])
            .contains(PersonalLexicon.Entry(phrase: "绿", code: "lv", weight: 9)))

        do {
            _ = try PersonalLexicon.parse(Data([0xff]))
            fail("Expected UTF-8 encoding error")
        } catch PersonalLexicon.ImportError.encoding {
        } catch { fail("Unexpected error: \(error)") }
        do {
            _ = try PersonalLexicon.parse(Data("# comment\n".utf8))
            fail("Expected empty input error")
        } catch PersonalLexicon.ImportError.empty {
        } catch { fail("Unexpected error: \(error)") }
        // Import preview: added / updated / unchanged, last duplicate wins.
        let current = [
            PersonalLexicon.Entry(phrase: "你好", code: "nihao", weight: 10),
            PersonalLexicon.Entry(phrase: "绿", code: "lv", weight: 0),
            PersonalLexicon.Entry(phrase: "明天", code: "mingtian", weight: 3)
        ]
        let parsed = try PersonalLexicon.parse(Data("你好\tnihao\t20\n绿\tlv\t0\n新词\txinci\t5\n新词\txinci\t7\n".utf8))
        let preview = PersonalLexicon.ImportPreview.make(fileName: "test.txt", parsed: parsed, current: current)
        expect(preview.entries.count == 3 && preview.addedCount == 1 && preview.updatedCount == 1 && preview.unchangedCount == 1)
        expect(preview.sampleChanges.count == 2)
        expect(preview.sampleChanges.contains { $0.entry.phrase == "新词" && $0.entry.weight == 7 && $0.oldWeight == nil })
        expect(preview.sampleChanges.contains { $0.entry.phrase == "你好" && $0.oldWeight == 10 && $0.entry.weight == 20 })
        expect(preview.canImport && !preview.exceedsLimit && !preview.isAllUnchanged)
        // Same phrase with a different code is an independent entry.
        let otherCode = PersonalLexicon.ImportPreview.make(
            fileName: "t.txt",
            parsed: try PersonalLexicon.parse(Data("绿\tluse\t1\n".utf8)), current: current)
        expect(otherCode.addedCount == 1 && otherCode.unchangedCount == 0)
        // Normalised codes (case, spaces, apostrophes, ü) match existing entries.
        let normalised = PersonalLexicon.ImportPreview.make(
            fileName: "t.txt",
            parsed: try PersonalLexicon.parse(Data("你好\tNI' HAO\t10\n绿\tLÜ\t0\n".utf8)), current: current)
        expect(normalised.addedCount == 0 && normalised.updatedCount == 0 && normalised.unchangedCount == 2)
        expect(normalised.isAllUnchanged && !normalised.canImport)
        // Sample cap is ten, stably ordered by the merged sort.
        let many = (0..<15).map { PersonalLexicon.Entry(phrase: "词\($0)", code: String(repeating: "a", count: $0 + 1), weight: 0) }
        let capped = PersonalLexicon.ImportPreview.make(fileName: "t.txt", parsed: Array(many.reversed()), current: [])
        expect(capped.addedCount == 15 && capped.sampleChanges.count == 10)
        expect(capped.sampleChanges.map(\.entry.code) == many.prefix(10).map(\.code))
        // Baseline mismatch refreshes instead of applying over other changes.
        expect(preview.matches(current: current))
        var changedCurrent = current
        changedCurrent.append(PersonalLexicon.Entry(phrase: "插入", code: "charu", weight: 1))
        expect(!preview.matches(current: changedCurrent))
        let refreshed = preview.refreshed(current: changedCurrent)
        expect(refreshed.matches(current: changedCurrent) && refreshed.baseline.count == 4)
        expect(refreshed.addedCount == 1)
        try await validateStore()

        if failures > 0 { exit(1) }
        print("Personal lexicon validation passed.")
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, line: Int = #line) rethrows {
        if try !condition() { fail("Assertion failed at line \(line)") }
    }

    private static func fail(_ message: String) {
        print(message)
        failures += 1
    }

    private static func validateStore() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }

        let source = directory.appendingPathComponent("import.dict.yaml")
        let output = directory.appendingPathComponent("personal-phrases.txt")
        let store = PersonalLexiconStore(destination: output)
        let initial = PersonalLexicon.Entry(phrase: "你好", code: "nihao", weight: 10)
        _ = try await store.change(adding: [initial])
        let originalBytes = try Data(contentsOf: output)

        try Data("---\nname: test\n...\n你好\tNI' HAO\t20\n新词\txinci\t7\n".utf8).write(to: source)
        let preview = try await store.previewImport(from: source)
        expect(preview.fileName == "import.dict.yaml" && preview.addedCount == 1 && preview.updatedCount == 1)
        // Dismissing the preview leaves the dictionary bytes intact.
        try expect(Data(contentsOf: output) == originalBytes)
        try Data("---\nname: test\n...\n无效\n".utf8).write(to: source)
        do {
            _ = try await store.previewImport(from: source)
            fail("Expected preview to report the invalid dictionary entry")
        } catch PersonalLexicon.ImportError.line(let line) {
            expect(line == 4)
        }
        try expect(Data(contentsOf: output) == originalBytes)

        let inserted = PersonalLexicon.Entry(phrase: "插入", code: "charu", weight: 1)
        _ = try await store.change(adding: [inserted])
        let changedBytes = try Data(contentsOf: output)
        guard case .stale(let refreshed) = try await store.apply(preview) else {
            return fail("Expected a stale preview after an intervening edit")
        }
        try expect(Data(contentsOf: output) == changedBytes)
        guard case .applied(let entries, let added, let updated) = try await store.apply(refreshed) else {
            return fail("Expected confirmation of the refreshed preview to apply")
        }
        expect(added == 1 && updated == 1 && entries.contains(inserted))
        expect(entries.contains { $0.phrase == "新词" && $0.weight == 7 })
        let savedBytes = try Data(contentsOf: output)
        let table = String(decoding: savedBytes, as: UTF8.self)
        expect(table.contains("你好\tnihao\t20\n") && table.contains("你好\tECCAE\t20\n"))
        guard case .stale(let unchanged) = try await store.apply(refreshed) else {
            return fail("Expected a repeated confirmation to return an unchanged preview")
        }
        expect(unchanged.isAllUnchanged && !unchanged.canImport)
        _ = try await store.apply(unchanged)
        try expect(Data(contentsOf: output) == savedBytes)

        let plainText = directory.appendingPathComponent("import.txt")
        let bigPhrase = String(repeating: "x", count: PersonalLexicon.textLimit / 2)
        try Data("\(bigPhrase)\ta\n".utf8).write(to: plainText)
        let growingStore = PersonalLexiconStore(destination: directory.appendingPathComponent("growing.txt"))
        _ = try await growingStore.change(adding: [.init(phrase: bigPhrase, code: "b", weight: 0)])
        let overLimit = try await growingStore.previewImport(from: plainText)
        expect(overLimit.exceedsLimit && !overLimit.canImport)
        do {
            _ = try await growingStore.apply(overLimit)
            fail("Expected the merged size limit to block confirmation")
        } catch PersonalLexicon.ImportError.tooLarge {}
        let growingEntries = try await growingStore.load()
        expect(growingEntries.map(\.code) == ["b"])

        let missingParent = directory.appendingPathComponent("missing", isDirectory: true)
        let retryOutput = missingParent.appendingPathComponent("personal-phrases.txt")
        let retryStore = PersonalLexiconStore(destination: retryOutput)
        try Data("重试\tchongshi\n".utf8).write(to: plainText)
        let retryPreview = try await retryStore.previewImport(from: plainText)
        do {
            _ = try await retryStore.apply(retryPreview)
            fail("Expected confirmation to surface the failed write")
        } catch {
            expect(!files.fileExists(atPath: retryOutput.path))
        }
        try files.createDirectory(at: missingParent, withIntermediateDirectories: false)
        guard case .applied(let retried, let retryAdded, let retryUpdated) = try await retryStore.apply(retryPreview) else {
            return fail("Expected the same preview to apply after fixing the write failure")
        }
        expect(retryAdded == 1 && retryUpdated == 0 && retried.map(\.phrase) == ["重试"])
    }

    private static func expectLineError(_ text: String, line: Int) {
        do {
            let entries = try PersonalLexicon.parse(Data(text.utf8))
            fail("Expected line error at \(line), got \(entries)")
        } catch PersonalLexicon.ImportError.line(let actual) {
            precondition(actual == line)
        } catch {
            fail("Unexpected error: \(error)")
        }
    }

    private static func expectHeaderError(_ text: String) {
        do {
            let entries = try PersonalLexicon.parse(Data(text.utf8), rimeDictionary: true)
            fail("Expected dictionary header error, got \(entries)")
        } catch PersonalLexicon.ImportError.dictionaryHeader {
        } catch {
            fail("Unexpected error: \(error)")
        }
    }
}
