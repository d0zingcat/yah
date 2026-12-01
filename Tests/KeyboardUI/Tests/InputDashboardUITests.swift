import XCTest

final class InputDashboardUITests: XCTestCase {
    func testSelectingChartBucketKeepsWindowLabels() {
        let app = XCUIApplication(bundleIdentifier: "dev.d0zingcat.yah")
        app.launchArguments += ["-yahKeyboardOnboardingCompleted", "YES"]
        app.launch()

        let chartBars = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "语音", "合计")
        )
        XCTAssertEqual(chartBars.count, 7, app.debugDescription)
        let labels = (0..<7).map { chartBars.element(boundBy: $0).label }
        let detailDate = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "年")).firstMatch
        let initialDetailDate = detailDate.label

        chartBars.element(boundBy: 1).tap()

        XCTAssertEqual((0..<7).map { chartBars.element(boundBy: $0).label }, labels, app.debugDescription)
        XCTAssertNotEqual(detailDate.label, initialDetailDate)
    }

    func testEditingPersonalPhraseDoesNotOverwriteAnotherEntry() {
        let app = XCUIApplication(bundleIdentifier: "dev.d0zingcat.yah")
        app.launchArguments += ["-yahKeyboardOnboardingCompleted", "YES"]
        app.launch()

        app.buttons["打开语音和输入方案设置"].tap()
        app.swipeUp()
        app.staticTexts["社区输入方案"].tap()
        app.staticTexts["个人词库"].tap()

        let prefix = "yah" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let first = prefix + "a"
        let second = prefix + "b"
        for phrase in [first, second] {
            app.buttons["添加词条"].tap()
            app.textFields["词条"].tap()
            app.textFields["词条"].typeText(phrase)
            app.textFields["字母编码"].tap()
            app.textFields["字母编码"].typeText("collisiontest")
            app.buttons["保存"].tap()
            XCTAssertTrue(app.staticTexts[phrase].waitForExistence(timeout: 5))
        }

        app.staticTexts[first].tap()
        let phraseField = app.textFields["词条"]
        phraseField.tap()
        phraseField.typeText(XCUIKeyboardKey.delete.rawValue + "b")
        app.buttons["保存"].tap()
        XCTAssertTrue(app.staticTexts["已有相同词条和编码，请使用其他词条或编码。"].waitForExistence(timeout: 5))
        app.buttons["取消"].tap()
        XCTAssertTrue(app.staticTexts[first].exists)
        XCTAssertTrue(app.staticTexts[second].exists)

        for phrase in [first, second] {
            app.staticTexts[phrase].swipeLeft()
            app.buttons["删除"].tap()
        }
    }
}
