import Cocoa
import Carbon
import InputMethodKit
import ObjectiveC

final class MockClient: NSObject {
    var marked = ""
    var inserted = ""
    var selection = NSRange()

    @objc func setMarkedText(_ text: Any, selectionRange: NSRange, replacementRange: NSRange) {
        marked = text as! String
        selection = selectionRange
    }

    @objc func insertText(_ text: Any, replacementRange: NSRange) {
        inserted += text as! String
        marked = ""
    }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

class_addProtocol(MockClient.self, IMKTextInput.self)
let client = MockClient()
let server = IMKServer(name: "YaH_Regression_" + UUID().uuidString, bundleIdentifier: "dev.yah.regression")!
let controller = YahController(server: server, delegate: nil, client: nil)!

func key(_ value: String, _ code: UInt16 = 0) {
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: 0, windowNumber: 0, context: nil, characters: value,
        charactersIgnoringModifiers: value, isARepeat: false, keyCode: code)!
    require(controller.handle(event, client: client), "Key \(value) was not handled")
}

func checkMarked(_ prefix: String) {
    require(client.marked.hasPrefix(prefix + "  "), "Expected \(prefix), got \(client.marked)")
    require(client.selection == NSRange(location: client.marked.utf16.count, length: 0),
            "Marked selection is not at the UTF-16 end")
}

func select(_ word: String) {
    let menu = client.marked.components(separatedBy: "  ").last ?? ""
    guard let entry = menu.split(separator: " ").first(where: { $0.dropFirst() == word }),
          let number = entry.first else { fatalError("Missing candidate \(word): \(client.marked)") }
    key(String(number))
}

for c in "nihaoshijie" { key(String(c)) }
checkMarked("nihaoshijie")
select("你好")
checkMarked("你好shi jie")
require(client.inserted.isEmpty, "A partial choice must not commit")

key("", 51)
checkMarked("nihaoshijie")
select("你好")
checkMarked("你好shi jie")
select("时节")
require(client.inserted == "你好时节", "Unexpected final commit: \(client.inserted)")
require(client.marked.isEmpty, "Commit should replace marked text")

for c in "nihaoshijie" { key(String(c)) }
select("你好")
checkMarked("你好shi jie")
key("", 53)
require(client.marked.isEmpty && client.inserted == "你好时节", "Escape should cancel composition")
print("PASS: segmented marked text, undo, commit, and cancellation")
