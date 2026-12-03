import XCTest

final class ExpandedCandidates: KeyboardUITest {
    private var entries: XCUIElementQuery {
        host.descendants(matching: .any).matching(identifier: "candidate-grid-word")
    }

    func testVoiceButtonYieldsCandidateSpaceDuringComposition() {
        let microphone = host.buttons["keyboard-direct-voice"]
        XCTAssertTrue(microphone.waitForExistence(timeout: 4))
        let microphoneFrame = microphone.frame

        type("n")
        XCTAssertFalse(microphone.exists)
        let expand = keyboardButton("展开候选")
        XCTAssertTrue(expand.isHittable)
        XCTAssertGreaterThan(expand.frame.minX, microphoneFrame.minX)
        tap("退格")
        XCTAssertTrue(microphone.waitForExistence(timeout: 4))

        type("nihao")
        XCTAssertFalse(microphone.exists)
        let preferred = candidateButton("你好")
        XCTAssertTrue(preferred.waitForExistence(timeout: 3), host.debugDescription)
        XCTAssertEqual(preferred.identifier, "candidate-strip-preferred-word:你好")
        XCTAssertEqual(preferred.label, "你好")
        XCTAssertTrue(["首选", "Preferred"].contains(preferred.value as? String ?? ""))
        XCTAssertTrue(preferred.isHittable)
        XCTAssertEqual(expand.frame.midY, preferred.frame.midY, accuracy: 2)
        preferred.tap()
        XCTAssertEqual(field.value as? String, "你好")
        XCTAssertTrue(microphone.waitForExistence(timeout: 4))
    }

    func testFilterCollapseAndCommitTwoCharacters() {
        type("nihao")
        keyboardButton("展开候选").tap()
        keyboardButton("2 字").tap()
        let target = entries.matching(NSPredicate(format: "label == %@", "你好")).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 5), host.debugDescription)
        let visible = entries.allElementsBoundByIndex.filter(\.isHittable)
        XCTAssertFalse(visible.isEmpty)
        XCTAssertTrue(visible.allSatisfy { $0.label.count == 2 })
        keyboardButton("收起候选").tap()
        XCTAssertTrue(host.buttons["n"].isHittable)
        keyboardButton("展开候选").tap()
        entries.matching(NSPredicate(format: "label == %@", "你好")).firstMatch.tap()
        XCTAssertEqual(field.value as? String, "你好")
        XCTAssertTrue(host.buttons["n"].isHittable)
    }

    func testSelectBeyondFirstRimePage() {
        type("shi")
        keyboardButton("展开候选").tap()
        keyboardButton("1 字").tap()
        XCTAssertTrue(entries.element(boundBy: 7).waitForExistence(timeout: 5))
        let word = entries.element(boundBy: 7)
        let expected = word.label
        XCTAssertEqual(expected.count, 1)
        word.tap()
        XCTAssertEqual(field.value as? String, expected)
    }

    func testSelectNonpreferredCandidateFromStrip() {
        type("woyongchatg")
        let candidate = candidateButton("我用ChatGPT")
        XCTAssertTrue(candidate.waitForExistence(timeout: 5), host.debugDescription)
        XCTAssertTrue(candidate.identifier.hasPrefix("candidate-strip-first-page-word:"), candidate.identifier)
        XCTAssertEqual(candidate.label, "我用ChatGPT")
        XCTAssertTrue(candidate.isHittable)
        candidate.tap()
        XCTAssertEqual(field.value as? String, "我用ChatGPT")
    }

    func testFilterAndSelectMixedCandidate() {
        type("woyongchatg")
        XCTAssertTrue(candidateButton("我用ChatGPT").waitForExistence(timeout: 5))
        tap("展开候选")
        tap("4 字以上")
        let mixed = entries.matching(NSPredicate(format: "label == %@", "我用ChatGPT")).firstMatch
        XCTAssertTrue(mixed.waitForExistence(timeout: 5), host.debugDescription)
        mixed.tap()
        XCTAssertEqual(field.value as? String, "我用ChatGPT")
        XCTAssertTrue(host.buttons["n"].isHittable)
    }

    func testSelectNativeCandidateAfterMixedCandidate() {
        type("woyongchatg")
        XCTAssertTrue(candidateButton("我用ChatGPT").waitForExistence(timeout: 5))
        tap("展开候选")
        let mixed = entries.matching(NSPredicate(format: "label == %@", "我用ChatGPT")).firstMatch
        XCTAssertTrue(mixed.waitForExistence(timeout: 5), host.debugDescription)
        let visible = entries.allElementsBoundByIndex
        guard let index = visible.firstIndex(where: { $0.label == "我用ChatGPT" }),
              index + 1 < visible.count else {
            XCTFail("Expected a native candidate after the mixed candidate")
            return
        }
        let word = visible[index + 1]
        let expected = word.label
        word.tap()
        let selectedSegment = host.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", expected)).firstMatch
        XCTAssertTrue((field.value as? String) == expected || selectedSegment.exists, host.debugDescription)
    }

    func testSwipeCandidateStripAndSelectLaterWord() {
        let initialText = field.value as? String
        type("shi")
        let expand = keyboardButton("展开候选")
        expand.tap()
        XCTAssertTrue(entries.firstMatch.waitForExistence(timeout: 5))
        let firstWord = entries.firstMatch.label
        keyboardButton("收起候选").tap()

        let expandFrame = expand.frame
        let laterWords = host.buttons.matching(identifier: "candidate-strip-later-word")
        let first = candidateButton(firstWord)
        XCTAssertTrue(first.isHittable, host.debugDescription)
        // The system flattens the extension's scroll view into keyboard buttons.
        let origin = host.coordinate(withNormalizedOffset: .zero)
        let left = origin.withOffset(CGVector(dx: 16, dy: expandFrame.midY - host.frame.minY))
        let right = expand.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: -16, dy: 0))

        XCTAssertFalse(host.buttons.matching(NSPredicate(format: "label IN %@",
            ["上一页候选", "下一页候选", "Previous Candidates", "Next Candidates"])).firstMatch.exists)
        right.press(forDuration: 0.05, thenDragTo: left, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertFalse(first.isHittable)
        XCTAssertEqual(expand.frame, expandFrame)
        XCTAssertTrue(expand.isHittable)
        XCTAssertEqual(field.value as? String, initialText)

        left.press(forDuration: 0.05, thenDragTo: right, withVelocity: .fast, thenHoldForDuration: 0)
        left.press(forDuration: 0.05, thenDragTo: right, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(first.isHittable)
        right.press(forDuration: 0.05, thenDragTo: left, withVelocity: .default, thenHoldForDuration: 0.35)
        // XCTest does not wait for a keyboard extension's scroll deceleration.
        Thread.sleep(forTimeInterval: 1)
        guard let word = laterWords.allElementsBoundByIndex.first(where: {
            let frame = $0.frame
            return !frame.isEmpty && frame.minX >= 16 && frame.maxX < expandFrame.minX - 4
        }) else {
            XCTFail("Expected a later candidate after scrolling")
            return
        }
        let expected = word.label
        let wordFrame = word.frame
        let hostFrame = host.frame
        origin.withOffset(CGVector(dx: wordFrame.midX - hostFrame.minX, dy: wordFrame.midY - hostFrame.minY)).tap()
        let committed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [committed], timeout: 3), .completed, host.debugDescription)
    }
}
