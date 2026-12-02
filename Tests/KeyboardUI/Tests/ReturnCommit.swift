import XCTest

final class ReturnCommit: KeyboardUITest {
    func testLiteralReturnInPinyinModesAndEmptyReturn() {
        var expected = ""
        for mode in ["全拼", "小鹤双拼", "自然码双拼"] {
            chooseScheme(mode)
            for input in ["nihao", "hello", "paseo"] {
                type(input)
                tap("回车")
                expected += input
                XCTAssertEqual(field.value as? String, expected)
                XCTAssertFalse(keyboardButton("展开候选").exists)
            }
        }
        tap("回车")
        XCTAssertEqual(field.value as? String, expected + "\n")
    }

    func testSpaceStillCommitsFirstCandidate() {
        type("nihao")
        tap("空格")
        XCTAssertEqual(field.value as? String, "你好")
        XCTAssertFalse(keyboardButton("展开候选").exists)
    }

    func testReturnFinishesPartialSelection() {
        type("nihaoshijie")
        tap("展开候选")
        let word = host.descendants(matching: .any).matching(identifier: "candidate-grid-word")
            .matching(NSPredicate(format: "label == %@", "你好")).firstMatch
        XCTAssertTrue(word.waitForExistence(timeout: 4))
        word.tap()
        XCTAssertTrue(host.staticTexts["你好shi jie"].exists)
        let preferred = host.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "candidate-strip-preferred-word:"
        )).firstMatch
        XCTAssertTrue(preferred.waitForExistence(timeout: 3))
        let expected = "你好" + preferred.label
        tap("回车")
        XCTAssertEqual(field.value as? String, expected)
        XCTAssertFalse(keyboardButton("展开候选").exists)
    }

    func testReturnConfirmsNineKeyAndUnicodeCode() {
        chooseScheme("九宫格")
        for key in ["MNO", "GHI", "GHI", "ABC", "MNO"] { tap(key) }
        tap("回车")
        XCTAssertEqual(field.value as? String, "你好")
        XCTAssertTrue(keyboardButton("分词").exists)
        chooseScheme("全拼")
        for key in ["Shift", "U", "123", "4", "ABC", "e", "123", "2", "ABC", "d"] { tap(key) }
        tap("回车")
        XCTAssertEqual(field.value as? String, "你好中")
        XCTAssertFalse(keyboardButton("展开候选").exists)
    }

    func testReturnConfirmsNumberCode() {
        for key in ["Shift", "R", "123", "1", "2"] { tap(key) }
        tap("回车")
        XCTAssertEqual(field.value as? String, "一十二")
        XCTAssertFalse(keyboardButton("展开候选").exists)
    }

    func testIncompleteUnicodeCodeRemainsEditable() {
        for key in ["Shift", "U", "123", "4", "回车"] { tap(key) }
        XCTAssertEqual(field.value as? String ?? "", "")
        tap("ABC")
        tap("e")
        tap("回车")
        XCTAssertEqual(field.value as? String, "N")
    }

    func testReturnClearsEdgeCorrections() {
        tap("n")
        host.buttons["u"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        type("hao")
        XCTAssertTrue(correctionButton("你好").exists)
        tap("回车")
        XCTAssertEqual(field.value as? String, "nuhao")
        type("nuhao")
        XCTAssertFalse(correctionButton("你好").exists)
    }
}
