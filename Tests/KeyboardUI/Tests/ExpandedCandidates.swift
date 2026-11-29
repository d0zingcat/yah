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
        let expand = host.buttons["展开候选"]
        XCTAssertTrue(expand.isHittable)
        XCTAssertGreaterThan(expand.frame.minX, microphoneFrame.minX)
        tap("退格")
        XCTAssertTrue(microphone.waitForExistence(timeout: 4))

        type("nihao")
        XCTAssertFalse(microphone.exists)
        XCTAssertEqual(expand.frame.midY, host.buttons["你好"].firstMatch.frame.midY, accuracy: 2)
        tap("你好")
        XCTAssertEqual(field.value as? String, "你好")
        XCTAssertTrue(microphone.waitForExistence(timeout: 4))
    }

    func testFilterCollapseAndCommitTwoCharacters() {
        type("nihao")
        host.buttons["展开候选"].tap()
        host.buttons["2 字"].tap()
        let target = entries.matching(NSPredicate(format: "label == %@", "你好")).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 5), host.debugDescription)
        let visible = entries.allElementsBoundByIndex.filter(\.isHittable)
        XCTAssertFalse(visible.isEmpty)
        XCTAssertTrue(visible.allSatisfy { $0.label.count == 2 })
        host.buttons["收起候选"].tap()
        XCTAssertTrue(host.buttons["n"].isHittable)
        host.buttons["展开候选"].tap()
        entries.matching(NSPredicate(format: "label == %@", "你好")).firstMatch.tap()
        XCTAssertEqual(field.value as? String, "你好")
        XCTAssertTrue(host.buttons["n"].isHittable)
    }

    func testSelectBeyondFirstRimePage() {
        type("shi")
        host.buttons["展开候选"].tap()
        host.buttons["1 字"].tap()
        XCTAssertTrue(entries.element(boundBy: 7).waitForExistence(timeout: 5))
        let word = entries.element(boundBy: 7)
        let expected = word.label
        XCTAssertEqual(expected.count, 1)
        word.tap()
        XCTAssertEqual(field.value as? String, expected)
    }
}
