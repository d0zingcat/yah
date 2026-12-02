import XCTest

class KeyboardUITest: XCTestCase {
    let host = XCUIApplication(bundleIdentifier: "local.yah.qa.harness")
    var field: XCUIElement { host.textViews["target"] }

    override func setUpWithError() throws {
        continueAfterFailure = false
        host.launch()
        field.tap()
        selectYahKeyboard()
    }

    func selectYahKeyboard() {
        let settings = host.buttons["keyboard-settings-toggle"]
        if !settings.waitForExistence(timeout: 2) {
            let globe = host.buttons["Next keyboard"]
            if globe.exists {
                globe.press(forDuration: 1)
                let entry = host.cells.containing(NSPredicate(format: "label CONTAINS[c] %@", "YaH")).firstMatch
                if entry.exists { entry.tap() }
            }
        }
        XCTAssertTrue(settings.waitForExistence(timeout: 4), "Add YaH under Settings → General → Keyboard → Keyboards and select it in the host.")
        // A previous test or manual run may have left another scheme or region selected.
        settings.tap()
        openKeyboardSetting("输入方案")
        tap("全拼")
        tap("返回")
        openKeyboardSetting("输出字形")
        tap("简体")
        tap("完成")
    }

    func selectScheme(_ name: String) {
        tap("keyboard-settings-toggle")
        openKeyboardSetting("输入方案")
        tap(name)
        tap("完成")
    }

    func selectOutputForm(_ name: String) {
        tap("keyboard-settings-toggle")
        openKeyboardSetting("输出字形")
        tap(name)
        tap("完成")
    }

    private func openKeyboardSetting(_ name: String) {
        let tile = host.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertTrue(tile.waitForExistence(timeout: 3), name)
        tile.tap()
    }

    func tap(_ label: String) {
        let button = host.buttons[label].firstMatch
        if button.exists {
            button.tap()
            return
        }
        let candidate = candidateButton(label)
        if candidate.exists || candidate.waitForExistence(timeout: 3) {
            candidate.tap()
            return
        }
        XCTAssertTrue(button.waitForExistence(timeout: 3), label)
        button.tap()
    }

    func candidateButton(_ word: String) -> XCUIElement {
        host.buttons.matching(NSPredicate(
            format: "identifier == %@ OR (identifier BEGINSWITH %@ AND label == %@) OR (identifier == %@ AND label == %@)",
            "candidate-strip-preferred-word:\(word)", "candidate-strip-first-page-word:", word,
            "candidate-strip-later-word", word
        )).firstMatch
    }

    func type(_ keys: String) {
        for key in keys { tap(String(key)) }
    }
}
