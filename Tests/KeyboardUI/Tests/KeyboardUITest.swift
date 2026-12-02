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
            let globe = host.buttons.matching(NSPredicate(format: "label IN %@",
                ["Next keyboard", "下一个键盘", "下一個鍵盤"])).firstMatch
            if globe.exists {
                globe.press(forDuration: 1)
                let entry = host.cells.containing(NSPredicate(format: "label CONTAINS[c] %@", "YaH")).firstMatch
                if entry.exists { entry.tap() }
            }
        }
        XCTAssertTrue(settings.waitForExistence(timeout: 4), "Add YaH under Settings → General → Keyboard → Keyboards and select it in the host.")
        // A previous test or manual run may have left another scheme or region selected.
        chooseScheme("全拼")
        chooseOutputForm("简体")
    }

    func chooseScheme(_ title: String) {
        openSettingsTile("输入方案", "Input Scheme")
        tap(title)
        tap("完成")
    }

    func chooseOutputForm(_ title: String) {
        openSettingsTile("输出字形", "Output Script")
        tap(title)
        tap("完成")
    }

    func openSettingsTile(_ chinese: String, _ english: String) {
        tap("keyboard-settings-toggle")
        tapSettingsTile(chinese, english)
    }

    func tapSettingsTile(_ chinese: String, _ english: String) {
        let tile = host.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@ OR label BEGINSWITH %@", chinese, english)).firstMatch
        XCTAssertTrue(tile.waitForExistence(timeout: 3), chinese)
        tile.tap()
    }

    func keyboardButton(_ title: String) -> XCUIElement {
        let aliases = [
            "英": "keyboard-switch-to-english", "中": "keyboard-switch-to-chinese", "Shift": "keyboard-shift",
            "全拼": "Full Pinyin", "九宫格": "9-Key Pinyin", "小鹤双拼": "Xiaohe Double Pinyin",
            "自然码双拼": "Ziranma Double Pinyin", "简体": "Simplified", "通用繁体": "Traditional",
            "台湾繁体": "Traditional (Taiwan)", "香港繁体": "Traditional (Hong Kong)",
            "完成": "Done", "返回": "Back", "展开候选": "Expand Candidates", "收起候选": "Collapse Candidates",
            "1 字": "1", "2 字": "2", "4 字以上": "4+", "⌫": "Delete", "退格": "Delete", "分词": "Split",
            "回车": "keyboard-return", "符号": "keyboard-symbols", "空格": "Space"
        ]
        if let alternate = aliases[title] {
            return host.buttons.matching(NSPredicate(format: "label IN %@ OR identifier == %@",
                                                     [title, alternate], alternate)).firstMatch
        }
        return host.buttons[title].firstMatch
    }

    func correctionButton(_ word: String) -> XCUIElement {
        host.buttons.matching(NSPredicate(format: "label IN %@",
            ["纠错候选，" + word, "Correction, " + word])).firstMatch
    }

    func tap(_ label: String) {
        let button = keyboardButton(label)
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
