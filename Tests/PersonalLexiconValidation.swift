import Foundation

@main
enum PersonalLexiconValidation {
    private static var failures = 0

    static func main() throws {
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
