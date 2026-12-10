import Cocoa
import Carbon
import InputMethodKit
import Sparkle

if CommandLine.arguments.contains("--install") || CommandLine.arguments.contains("--uninstall") {
    let installing = CommandLine.arguments.contains("--install")
    let bundleID = Bundle.main.bundleIdentifier!
    if installing {
        let status = TISRegisterInputSource(Bundle.main.bundleURL as CFURL)
        print("Register \(bundleID): \(status)")
    }

    let filter = [kTISPropertyBundleID as String: bundleID] as CFDictionary
    let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource] ?? []
    if sources.isEmpty {
        print("No input sources found for \(bundleID)")
    }
    // Enable only; switching to YaH is left to the user (Ctrl-Space or the input menu).
    for source in sources {
        let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)
            .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? "<unknown>"
        let status = installing ? TISEnableInputSource(source) : TISDisableInputSource(source)
        print("\(installing ? "Enable" : "Disable") \(id): \(status)")
    }
    exit(0)
}

@objc(YahController)
class YahController: IMKInputController {
    private var composition = Composition()
    private let replacement = NSRange(location: NSNotFound, length: 0)

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let client = sender as? IMKTextInput, let event, event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        let key = event.characters ?? ""
        if key.count == 1, let c = key.first, ("a"..."z").contains(c) {
            #if canImport(Sparkle)
            if Self.dictionaryReady { composition.prepareSession() }
            #endif
            composition.append(c)
        } else {
            guard !composition.spelling.isEmpty else { return false }
            switch event.keyCode {
            case 116: composition.page(backward: true)  // Page Up
            case 121: composition.page(backward: false) // Page Down
            case 51: composition.backspace()
            case 53: composition.clear()
            default:
                if event.keyCode == 36, !composition.hasSelectedSegment {
                    // Return commits the literal keystrokes, matching Rime's
                    // commit_raw_input binding and the iOS keyboard. Space
                    // still confirms the first candidate.
                    let raw = composition.spelling
                    composition.clear()
                    client.insertText(raw, replacementRange: replacement)
                    return true
                }
                let index = key == " " || event.keyCode == 36 ? 0 : (Int(key) ?? 0) - 1
                let selection = composition.selectCandidate(index)
                guard selection.handled else {
                    commitComposition(sender)
                    return false
                }
                if let word = selection.commit {
                    client.insertText(word, replacementRange: replacement)
                    return true
                }
            }
        }
        let marked: String
        if composition.spelling.isEmpty {
            marked = ""
        } else {
            let presentation = composition.presentation()
            let menu = presentation.candidates.enumerated().map { "\($0.offset + 1)\($0.element)" }.joined(separator: " ")
            marked = presentation.spelling + "  " + menu
        }
        client.setMarkedText(marked, selectionRange: NSRange(location: marked.utf16.count, length: 0), replacementRange: replacement)
        return true
    }

    override func commitComposition(_ sender: Any!) {
        if let client = sender as? IMKTextInput, !composition.spelling.isEmpty {
            let raw = composition.spelling
            let word = composition.select(0) ?? raw
            composition.clear()
            client.insertText(word, replacementRange: replacement)
        }
    }

    // The composition test builds this controller without the updater.
    #if canImport(Sparkle)
    private static var dictionaryReady = RimeDictionary.installed() != nil
    private static var downloadingDictionary = false

    static func downloadDictionary() {
        guard !dictionaryReady, !downloadingDictionary else { return }
        downloadingDictionary = true
        Task { @MainActor in
            defer { downloadingDictionary = false }
            do {
                try await RimeDictionary.install()
                dictionaryReady = true
            } catch {
                NSLog("Rime Ice dictionary download failed: %@", error.localizedDescription)
            }
        }
    }

    @objc private func retryDictionaryDownload(_ sender: Any?) {
        Self.downloadDictionary()
    }

    override func menu() -> NSMenu! {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if !Self.dictionaryReady {
            let dictionaryItem = NSMenuItem(
                title: Self.downloadingDictionary
                    ? L10n.text("正在下载雾凇拼音词库…", "Downloading the Rime Ice Dictionary…")
                    : L10n.text("下载雾凇拼音词库", "Download the Rime Ice Dictionary"),
                action: #selector(retryDictionaryDownload(_:)),
                keyEquivalent: ""
            )
            dictionaryItem.target = self
            dictionaryItem.isEnabled = !Self.downloadingDictionary
            menu.addItem(dictionaryItem)
        }
        guard let updaterController else { return menu.items.isEmpty ? super.menu() : menu }
        let checkForUpdatesItem = menu.addItem(
            withTitle: L10n.text("检查更新…", "Check for Updates…"),
            action: #selector(checkForUpdates(_:)),
            keyEquivalent: ""
        )
        checkForUpdatesItem.target = self
        checkForUpdatesItem.isEnabled = updaterController.updater.canCheckForUpdates
        return menu
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        updaterController?.checkForUpdates(sender)
    }
    #endif
}

let app = NSApplication.shared
CrashDiagnostics.install(process: .mac)
let terminationObserver = NotificationCenter.default.addObserver(
    forName: NSApplication.willTerminateNotification,
    object: app,
    queue: nil
) { _ in
    CrashDiagnostics.markInactive()
}
let server = IMKServer(name: "YaH_Connection", bundleIdentifier: Bundle.main.bundleIdentifier!)
let updaterController: SPUStandardUpdaterController? = {
    guard let publicKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
          Data(base64Encoded: publicKey)?.count == 32 else { return nil }

    return SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
}()
YahController.downloadDictionary()
withExtendedLifetime(terminationObserver) {
    app.run()
}
CrashDiagnostics.markInactive()
