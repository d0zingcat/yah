import XCTest

final class InputDashboardUITests: XCTestCase {
    func testSelectingChartBucketKeepsWindowLabels() {
        let app = XCUIApplication(bundleIdentifier: "dev.d0zingcat.yah")
        launch(app, language: "zh-Hans", locale: "zh_CN")
        openKeyboardTab(in: app)
        chooseSystemLanguage(in: app)
        launch(app, language: "zh-Hans", locale: "zh_CN")
        XCTAssertTrue(app.staticTexts["我的输入"].waitForExistence(timeout: 5), app.debugDescription)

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
        launch(app, language: "zh-Hans", locale: "zh_CN")
        openKeyboardTab(in: app)
        chooseSystemLanguage(in: app)
        let schemes = app.staticTexts["社区输入方案"]
        for _ in 0..<3 where !schemes.isHittable { app.swipeUp() }
        XCTAssertTrue(schemes.isHittable, app.debugDescription)
        schemes.tap()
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

    func testInterfaceLanguageFollowsSystemAndKeepsManualSelectionAfterRelaunch() {
        let app = XCUIApplication(bundleIdentifier: "dev.d0zingcat.yah")
        launch(app, language: "en", locale: "en_US")
        openKeyboardTab(in: app)
        chooseSystemLanguage(in: app)
        openDictationTab(in: app)
        XCTAssertTrue(app.buttons["Start dictation standby"].waitForExistence(timeout: 5), app.debugDescription)

        launch(app, language: "zh-Hans", locale: "zh_CN")
        XCTAssertTrue(app.staticTexts["我的输入"].waitForExistence(timeout: 5), app.debugDescription)
        openDictationTab(in: app)
        XCTAssertTrue(app.buttons["开启语音待机"].waitForExistence(timeout: 5), app.debugDescription)

        openKeyboardTab(in: app)
        chooseLanguage("English", in: app)
        openDictationTab(in: app)
        XCTAssertTrue(app.buttons["Start dictation standby"].waitForExistence(timeout: 5), app.debugDescription)

        launch(app, language: "zh-Hans", locale: "zh_CN")
        XCTAssertTrue(app.staticTexts["My typing"].waitForExistence(timeout: 5), app.debugDescription)
        openKeyboardTab(in: app)
        chooseLanguage("简体中文", in: app)
        openDictationTab(in: app)
        XCTAssertTrue(app.buttons["开启语音待机"].waitForExistence(timeout: 5), app.debugDescription)

        launch(app, language: "en", locale: "en_US")
        XCTAssertTrue(app.staticTexts["我的输入"].waitForExistence(timeout: 5), app.debugDescription)
        openKeyboardTab(in: app)
        chooseSystemLanguage(in: app)
        openDictationTab(in: app)
        XCTAssertTrue(app.buttons["Start dictation standby"].waitForExistence(timeout: 5), app.debugDescription)

        launch(app, language: "en", locale: "en_US")
        XCTAssertTrue(app.staticTexts["My typing"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Writing activity"].exists, app.debugDescription)
        openDictationTab(in: app)

        let history = app.staticTexts["Transcript history"]
        for _ in 0..<3 where !history.isHittable { app.swipeUp() }
        XCTAssertTrue(history.isHittable, app.debugDescription)
        history.tap()
        let retentionPicker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Keep transcripts")).firstMatch
        XCTAssertTrue(retentionPicker.waitForExistence(timeout: 5), app.debugDescription)

        openTab(["Typing"], in: app)
        XCTAssertTrue(app.staticTexts["My typing"].waitForExistence(timeout: 5), app.debugDescription)
        openDictationTab(in: app)
        XCTAssertTrue(retentionPicker.waitForExistence(timeout: 5), app.debugDescription)
    }

    private func launch(_ app: XCUIApplication, language: String, locale: String) {
        app.terminate()
        app.launchArguments = [
            "-yahKeyboardOnboardingCompleted", "YES",
            "-AppleLanguages", "(\(language))", "-AppleLocale", locale
        ]
        app.launch()
    }

    private func openKeyboardTab(in app: XCUIApplication) {
        openTab(["键盘", "Keyboard"], in: app)
        XCTAssertTrue(app.buttons["interface-language-picker"].waitForExistence(timeout: 5), app.debugDescription)
    }

    private func openDictationTab(in app: XCUIApplication) {
        openTab(["听写", "Dictation"], in: app)
    }

    private func openTab(_ labels: [String], in app: XCUIApplication) {
        let tab = app.tabBars.buttons.matching(NSPredicate(format: "label IN %@", labels)).firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 5), app.debugDescription)
        tab.tap()
    }

    private func chooseSystemLanguage(in app: XCUIApplication) {
        showLanguageOptions(in: app)
        let system = app.buttons.matching(NSPredicate(format: "label IN %@", ["System", "跟随系统"])).firstMatch
        XCTAssertTrue(system.waitForExistence(timeout: 5), app.debugDescription)
        system.tap()
    }

    private func chooseLanguage(_ label: String, in app: XCUIApplication) {
        showLanguageOptions(in: app)
        let choice = app.buttons[label]
        XCTAssertTrue(choice.waitForExistence(timeout: 5), app.debugDescription)
        choice.tap()
    }

    private func showLanguageOptions(in app: XCUIApplication) {
        let picker = app.buttons["interface-language-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5), app.debugDescription)
        picker.tap()
    }
}
