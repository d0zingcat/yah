import XCTest

final class VoiceUI: KeyboardUITest {
    func testVoiceStatusKeepsTypingRowsFullHeight() {
        let key = host.buttons["n"]
        let originalHeight = key.frame.height
        XCTAssertGreaterThan(originalHeight, 30)

        tap("keyboard-direct-voice")
        let status = host.staticTexts["voice-request-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5), host.debugDescription)
        XCTAssertLessThan(status.frame.height, 38)
        XCTAssertEqual(key.frame.height, originalHeight, accuracy: 3)

        type("nihao")
        XCTAssertFalse(status.exists)
        tap("你好")
        XCTAssertEqual(field.value as? String, "你好")
    }

    func testMicrophoneGuidesToFullAccess() {
        let yah = XCUIApplication(bundleIdentifier: "dev.d0zingcat.yah")
        yah.launch()
        openVoiceSettings(yah)
        host.launch()
        yah.terminate()
        field.tap()
        selectYahKeyboard()
        let microphone = host.buttons["keyboard-direct-voice"]
        XCTAssertTrue(microphone.waitForExistence(timeout: 4), host.debugDescription)
        XCTAssertEqual(host.buttons.matching(identifier: "keyboard-direct-voice").count, 1)
        microphone.tap()
        let fullAccessMessage = localizedElement(host.staticTexts,
            "请在系统设置中为 YaH 键盘开启「允许完全访问」。",
            "Turn on Allow Full Access for the YaH keyboard in Settings.")
        XCTAssertTrue(fullAccessMessage.waitForExistence(timeout: 6), host.debugDescription)
        XCTAssertEqual(host.state, .runningForeground)
        XCTAssertFalse(host.buttons["返回打字"].exists)
        type("nihao")
        tap("你好")
        XCTAssertEqual(field.value as? String, "你好")
    }

    func testDeniedMicrophoneLeavesContinuousDictationOff() {
        let yah = XCUIApplication(bundleIdentifier: "dev.d0zingcat.yah")
        yah.launch()
        openVoiceSettings(yah)
        let start = localizedElement(yah.buttons, "开启语音待机", "Start dictation standby")
        XCTAssertTrue(start.waitForExistence(timeout: 4))
        start.tap()
        let permissionMessage = localizedElement(yah.staticTexts,
            "请在系统设置中允许 YaH 使用麦克风。", "Allow YaH to use the microphone in Settings.")
        XCTAssertTrue(permissionMessage.waitForExistence(timeout: 6))
        XCTAssertTrue(start.isEnabled)
        XCTAssertFalse(localizedElement(yah.buttons, "结束连续听写", "End continuous dictation").exists)
    }

    private func localizedElement(_ elements: XCUIElementQuery, _ chinese: String, _ english: String) -> XCUIElement {
        elements.matching(NSPredicate(format: "label IN %@", [chinese, english])).firstMatch
    }

    private func openVoiceSettings(_ app: XCUIApplication) {
        let start = localizedElement(app.buttons, "开启语音待机", "Start dictation standby")
        if start.waitForExistence(timeout: 1) { return }

        if #available(iOS 16.4, *) {
            app.open(URL(string: "dev.d0zingcat.yah.voice://settings")!)
        } else {
            let skipOnboarding = localizedElement(app.buttons, "稍后进入 YaH 设置", "Skip to YaH settings")
            let finishOnboarding = localizedElement(app.buttons, "进入 YaH 主设置页", "Open YaH settings")
            if skipOnboarding.waitForExistence(timeout: 2) {
                skipOnboarding.tap()
            } else if finishOnboarding.exists {
                finishOnboarding.tap()
            } else {
                app.buttons["open-input-settings"].tap()
            }
        }
        XCTAssertTrue(start.waitForExistence(timeout: 4), app.debugDescription)
    }
}
