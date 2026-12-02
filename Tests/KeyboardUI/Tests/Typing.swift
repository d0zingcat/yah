import XCTest

final class Typing: KeyboardUITest {
    func testBackspaceRepeatInTextAndComposition() {
        tap("英")
        type("abcdefghij")
        tap("退格")
        XCTAssertEqual(field.value as? String, "abcdefghi")
        host.buttons["退格"].press(forDuration: 0.7)
        let remaining = (field.value as? String ?? "").count
        XCTAssertGreaterThan(remaining, 0)
        XCTAssertLessThan(remaining, 8)

        tap("中")
        type("nihaoshijie")
        XCTAssertTrue(host.staticTexts["nihaoshijie"].exists)
        host.buttons["退格"].press(forDuration: 0.7)
        XCTAssertFalse(host.staticTexts["nihaoshijie"].exists)
        XCTAssertEqual((field.value as? String ?? "").count, remaining)
    }

    func testNineKeyBackspaceRepeat() {
        selectScheme("九宫格")
        tap("英")
        type("abcdefghij")
        tap("中")
        tap("⌫")
        XCTAssertEqual(field.value as? String, "abcdefghi")
        host.buttons["⌫"].press(forDuration: 0.7)
        let remaining = (field.value as? String ?? "").count
        XCTAssertGreaterThan(remaining, 0)
        XCTAssertLessThan(remaining, 8)
    }

    func testTwoMistapsAndUndo() {
        host.buttons["n"].tap()
        host.buttons["u"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        host.buttons["h"].tap()
        host.buttons["a"].tap()
        host.buttons["p"].coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        let correction = host.buttons["纠错候选，你好"]
        XCTAssertTrue(correction.waitForExistence(timeout: 3))
        host.buttons["退格"].tap()
        host.buttons["p"].tap()
        XCTAssertFalse(correction.exists)
        host.buttons["退格"].tap()
        host.buttons["p"].coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        correction.tap()
        XCTAssertEqual(field.value as? String, "你好")
    }

    func testUnicodeWithoutLosingComposition() {
        host.buttons["Shift"].tap()
        host.buttons["U"].tap()
        host.buttons["123"].tap()
        host.buttons["6"].tap()
        host.buttons["2"].tap()
        host.buttons["ABC"].tap()
        host.buttons["f"].tap()
        host.buttons["c"].tap()
        let result = host.buttons["拼"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 3))
        result.tap()
        XCTAssertEqual(field.value as? String, "拼")
    }

    func testFlickProducesSingleDigit() {
        let key = host.buttons["e"]
        let start = key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -55)), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertEqual(field.value as? String, "3")
        XCTAssertFalse(host.buttons["展开候选"].exists)
    }

    func testCompactCandidatesAndNineKeySeparator() {
        type("ni")
        let candidate = host.buttons["你"].firstMatch
        XCTAssertTrue(candidate.waitForExistence(timeout: 3), host.debugDescription)
        XCTAssertFalse(host.buttons["分词"].exists)
        // The candidate starts at the combined four-point toolbar and header margins.
        XCTAssertEqual(candidate.frame.minX - host.buttons["q"].frame.minX, 8, accuracy: 1)
        let spelling = host.staticTexts["ni"]
        XCTAssertTrue(spelling.exists)
        // The standard toolbar reserves 54 points for spelling and candidates.
        XCTAssertGreaterThanOrEqual(candidate.frame.height, 36)
        XCTAssertEqual(candidate.frame.height + spelling.frame.height, 54, accuracy: 1)
        candidate.tap()

        selectScheme("九宫格")
        let separator = host.buttons.matching(identifier: "分词")
        XCTAssertTrue(separator.firstMatch.waitForExistence(timeout: 3))
        tap("ABC")
        XCTAssertEqual(separator.count, 1)
        XCTAssertTrue(separator.firstMatch.isHittable)
        XCTAssertTrue(host.buttons["展开候选"].exists)
    }
}
