import XCTest

final class KeyboardGeometry: KeyboardUITest {
    func testKeyFeedbackClearsWhenHostReturns() {
        // The key itself shows the pressed fill and the row above shows the bubble.
        let key = host.buttons["a"]
        let above = host.buttons["q"]
        let idleKey = key.screenshot().pngRepresentation
        let idleAbove = above.screenshot().pngRepresentation
        key.tap()
        XCUIDevice.shared.press(.home)
        host.activate()
        XCTAssertTrue(key.waitForExistence(timeout: 4))
        XCTAssertEqual(key.screenshot().pngRepresentation, idleKey)
        XCTAssertEqual(above.screenshot().pngRepresentation, idleAbove)
    }

    func testNumberAndSymbolPagesKeepRowPositions() {
        func key(_ name: String) -> XCUIElement { keyboardButton(name) }
        let letterRows = ["q", "a", "z", "空格"].map { key($0).frame }
        XCTAssertTrue(letterRows.allSatisfy { !$0.isEmpty })
        XCTAssertEqual(key("a").frame.width, key("q").frame.width, accuracy: 1)
        XCTAssertEqual(key("z").frame.width, key("q").frame.width, accuracy: 1)
        XCTAssertGreaterThan(key("a").frame.minX, key("q").frame.minX)
        XCTAssertGreaterThan(key("z").frame.minX, key("a").frame.minX)

        type("nihao")
        tap("，")
        XCTAssertEqual(field.value as? String, "你好，")
        tap("123")
        for (name, row) in zip(["1", "/", "符号", "ABC"], letterRows) {
            XCTAssertEqual(key(name).frame.minY, row.minY, accuracy: 1, name)
            XCTAssertEqual(key(name).frame.height, row.height, accuracy: 1, name)
        }
        type("12")
        tap("quick-punctuation-……")
        tap("符号")
        for (name, row) in zip(["_", "【", "123", "ABC"], letterRows) {
            XCTAssertEqual(key(name).frame.minY, row.minY, accuracy: 1, name)
            XCTAssertEqual(key(name).frame.height, row.height, accuracy: 1, name)
        }
        tap("《")
        tap("123")
        tap("0")
        tap("退格")
        tap("ABC")
        XCTAssertTrue(key("q").exists)
        XCTAssertEqual(field.value as? String, "你好，12……《")
        tap("123")
        tap("close-quick-punctuation")
        XCTAssertTrue(key("q").exists)
    }

    func testLetterPunctuationUsesCurrentLanguage() {
        func flick(_ name: String) {
            let position = host.buttons[name].coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.75))
            position.press(forDuration: 0.05, thenDragTo: position.withOffset(.init(dx: 0, dy: -55)),
                           withVelocity: .fast, thenHoldForDuration: 0)
        }

        flick("，")
        XCTAssertEqual(field.value as? String, "。")
        tap("英")
        XCTAssertTrue(["英文", "English"].contains(keyboardButton("中").value as? String ?? ""))
        tap(".")
        flick(".")
        XCTAssertEqual(field.value as? String, "。.,")
    }

    func testKeyRowsStayInPlaceAsCandidatesAppearAndClear() {
        let keys = ["q", "a", "z", "空格"].map { keyboardButton($0) }
        let idleFrames = keys.map(\.frame)
        XCTAssertTrue(idleFrames.allSatisfy { !$0.isEmpty })

        type("nihao")
        let candidate = candidateButton("你好")
        XCTAssertTrue(candidate.waitForExistence(timeout: 3))
        for (key, frame) in zip(keys, idleFrames) {
            XCTAssertEqual(key.frame.minY, frame.minY, accuracy: 1, key.label)
            XCTAssertEqual(key.frame.height, frame.height, accuracy: 1, key.label)
        }

        candidate.tap()
        XCTAssertEqual(field.value as? String, "你好")
        for (key, frame) in zip(keys, idleFrames) {
            XCTAssertEqual(key.frame.minY, frame.minY, accuracy: 1, key.label)
            XCTAssertEqual(key.frame.height, frame.height, accuracy: 1, key.label)
        }
    }

    func testCrossRowDoublePinyinAndNineKeyCorrections() {
        func tap(_ keys: [String]) { for key in keys { host.buttons[key].firstMatch.tap() } }
        func edge(_ key: String, _ x: CGFloat, _ y: CGFloat) {
            host.buttons[key].firstMatch.coordinate(withNormalizedOffset: .init(dx: x, dy: y)).tap()
        }
        func correction(_ expected: String, result: String) {
            let button = correctionButton(expected)
            XCTAssertTrue(button.waitForExistence(timeout: 3),host.debugDescription)
            button.tap()
            XCTAssertEqual(field.value as? String, result)
        }
        tap(["n","i","h","a"])
        edge("k", 0.62, 0.05)
        correction("你好", result: "你好")
        chooseScheme("小鹤双拼")
        tap(["h","f","k"])
        edge("l", 0.05, 0.5)
        correction("很快", result: "你好很快")
        chooseScheme("九宫格")
        tap(["MNO","GHI","GHI","ABC"])
        edge("JKL", 0.97, 0.5)
        correction("你好", result: "你好很快你好")
        chooseScheme("自然码双拼")
        tap(["h","f","k","y"])
        candidateButton("很快").tap()
        XCTAssertEqual(field.value as? String, "你好很快你好很快")
        chooseScheme("全拼")
    }
}
