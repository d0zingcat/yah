import XCTest

final class RegionUI: KeyboardUITest {
    func testRegionsCommitIntoTargetAndPersist() {
        var expected = ""
        func type(_ code: String, _ word: String) {
            for key in code { host.buttons[String(key)].firstMatch.tap() }
            let candidate = candidateButton(word)
            guard candidate.waitForExistence(timeout: 3) else { print("WORDS",host.debugDescription); XCTFail("missing candidate "+word); return }
            candidate.tap()
            expected += word
            XCTAssertEqual(field.value as? String, expected)
        }
        chooseOutputForm("简体")
        type("ruanjian", "软件")
        chooseOutputForm("通用繁体")
        type("ruanjian", "軟件")
        chooseOutputForm("台湾繁体")
        type("ruanjian", "軟體")
        chooseOutputForm("香港繁体")
        type("weisheng", "衞生")
        host.terminate()
        host.launch()
        field.tap()
        XCTAssertTrue(host.buttons["w"].waitForExistence(timeout: 3))
        expected = ""
        type("weisheng", "衞生")
        chooseOutputForm("简体")
        type("weisheng", "卫生")
    }
}
