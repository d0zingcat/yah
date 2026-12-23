import XCTest

final class Typing: KeyboardUITest {
    func testEnglishCapsLock() {
        tap("英")
        // Sentence capitalization already shows uppercase before the first tap.
        keyboardButton("Shift").doubleTap()
        type("ABC")
        tap("空格")
        type("DE")
        tap("Shift")
        type("fg")
        tap("Shift")
        type("Hi")
        XCTAssertEqual(field.value as? String, "ABC DEfgHi")

        keyboardButton("Shift").doubleTap()
        type("JK")
        tap("中")
        tap("英")
        type("lm")
        XCTAssertEqual(field.value as? String, "ABC DEfgHiJKlm")
    }

    func testBackspaceRepeatInTextAndComposition() {
        tap("英")
        type("Abcdefghij")
        tap("退格")
        XCTAssertEqual(field.value as? String, "Abcdefghi")
        keyboardButton("退格").press(forDuration: 0.7)
        let remaining = (field.value as? String ?? "").count
        XCTAssertGreaterThan(remaining, 0)
        XCTAssertLessThan(remaining, 8)

        tap("中")
        type("nihaoshijie")
        XCTAssertTrue(host.staticTexts["nihaoshijie"].exists)
        keyboardButton("退格").press(forDuration: 0.7)
        XCTAssertFalse(host.staticTexts["nihaoshijie"].exists)
        XCTAssertEqual((field.value as? String ?? "").count, remaining)
    }

    func testNineKeyBackspaceRepeat() {
        chooseScheme("九宫格")
        tap("英")
        type("Abcdefghij")
        tap("中")
        tap("⌫")
        XCTAssertEqual(field.value as? String, "Abcdefghi")
        keyboardButton("⌫").press(forDuration: 0.7)
        let remaining = (field.value as? String ?? "").count
        XCTAssertGreaterThan(remaining, 0)
        XCTAssertLessThan(remaining, 8)
    }

    func testEnglishCompletionAndSentenceCapitalization() {
        tap("英")
        type("Hel")
        XCTAssertEqual(field.value as? String, "Hel")

        let completion = host.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "english-completion:Hel")).firstMatch
        XCTAssertTrue(completion.waitForExistence(timeout: 3))
        let word = completion.label
        XCTAssertTrue(word.hasPrefix("Hel") && word.count > 3)
        completion.tap()
        XCTAssertEqual(field.value as? String, word + " ")

        for key in ["x", ".", "空格", "N", "回车", "Shift", "l", "o", "空格"] { tap(key) }
        XCTAssertEqual(field.value as? String, word + " x. N\nlo ")
    }

    func testTwoMistapsAndUndo() {
        host.buttons["n"].tap()
        host.buttons["u"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        host.buttons["h"].tap()
        host.buttons["a"].tap()
        host.buttons["p"].coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        let correction = correctionButton("你好")
        XCTAssertTrue(correction.waitForExistence(timeout: 3))
        keyboardButton("退格").tap()
        host.buttons["p"].tap()
        XCTAssertFalse(correction.exists)
        keyboardButton("退格").tap()
        host.buttons["p"].coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        correction.tap()
        XCTAssertEqual(field.value as? String, "你好")
    }

    func testUnicodeWithoutLosingComposition() {
        keyboardButton("Shift").tap()
        host.buttons["U"].tap()
        host.buttons["123"].tap()
        host.buttons["6"].tap()
        host.buttons["2"].tap()
        host.buttons["ABC"].tap()
        host.buttons["f"].tap()
        host.buttons["c"].tap()
        let result = candidateButton("拼")
        XCTAssertTrue(result.waitForExistence(timeout: 3))
        result.tap()
        XCTAssertEqual(field.value as? String, "拼")
    }

    func testFlickProducesSingleDigit() {
        let key = host.buttons["e"]
        let start = key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -55)), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertEqual(field.value as? String, "3")
        XCTAssertFalse(keyboardButton("展开候选").exists)
    }

    func testSwipeUpSymbolsCanBeDisabledAndRestored() {
        func chip(_ enabled: Bool) -> XCUIElement {
            host.buttons.matching(NSPredicate(format: "label IN %@",
                enabled ? ["上滑符号：开", "Swipe-Up Symbols On"] : ["上滑符号：关", "Swipe-Up Symbols Off"])).firstMatch
        }
        func openAppearance() {
            openSettingsTile("外观与触感", "Appearance")
        }
        func flickE() {
            let key = host.buttons.matching(NSPredicate(format: "label IN %@", ["e", "E"])).firstMatch
            let start = key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -55)), withVelocity: .fast, thenHoldForDuration: 0)
        }

        defer {
            if !chip(false).exists && !chip(true).exists {
                openAppearance()
            }
            if chip(false).exists { chip(false).tap() }
            if chip(true).exists { tap("完成") }
        }
        openAppearance()
        if chip(false).exists { chip(false).tap() }
        XCTAssertTrue(chip(true).waitForExistence(timeout: 3))
        chip(true).tap()
        XCTAssertTrue(chip(false).waitForExistence(timeout: 3))
        tap("完成")

        openAppearance()
        XCTAssertTrue(chip(false).waitForExistence(timeout: 3))
        tap("完成")
        tap("英")
        flickE()
        XCTAssertFalse((field.value as? String ?? "").contains("3"))
        let before = field.value as? String ?? ""

        openAppearance()
        chip(false).tap()
        XCTAssertTrue(chip(true).waitForExistence(timeout: 3))
        tap("完成")
        flickE()
        XCTAssertEqual(field.value as? String, before + "3")
    }

    func testCompactCandidatesAndNineKeySeparator() {
        type("ni")
        let candidate = candidateButton("你")
        XCTAssertTrue(candidate.waitForExistence(timeout: 3), host.debugDescription)
        XCTAssertFalse(keyboardButton("分词").exists)
        // The candidate starts at the combined four-point toolbar and header margins.
        XCTAssertEqual(candidate.frame.minX - host.buttons["q"].frame.minX, 8, accuracy: 1)
        let spelling = host.staticTexts["ni"]
        XCTAssertTrue(spelling.exists)
        // The standard toolbar reserves 54 points for spelling and candidates.
        XCTAssertGreaterThanOrEqual(candidate.frame.height, 36)
        XCTAssertEqual(candidate.frame.height + spelling.frame.height, 54, accuracy: 1)
        candidate.tap()

        chooseScheme("九宫格")
        let separator = host.buttons.matching(NSPredicate(format: "label IN %@", ["分词", "Split"]))
        XCTAssertTrue(separator.firstMatch.waitForExistence(timeout: 3))
        tap("ABC")
        XCTAssertEqual(separator.count, 1)
        XCTAssertTrue(separator.firstMatch.isHittable)
        XCTAssertTrue(keyboardButton("展开候选").exists)
    }
}
