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

// Return commits the literal keystrokes (Rime commit_raw_input), so English
// stays English; Space keeps confirming the first candidate.
let committed = client.inserted
for c in "hello" { key(String(c)) }
require(!client.marked.isEmpty, "Typing must start a composition")
key("", 36)
require(client.inserted == committed + "hello", "Return must commit raw input, got \(client.inserted)")
require(client.marked.isEmpty, "Return must end the composition")

for c in "nihao" { key(String(c)) }
let menu = client.marked.components(separatedBy: "  ").last ?? ""
guard let firstEntry = menu.split(separator: " ").first else { fatalError("Missing candidates: \(client.marked)") }
let firstChoice = String(firstEntry.dropFirst())
key(" ")
require(client.inserted == committed + "hello" + firstChoice, "Space must confirm the first candidate, got \(client.inserted)")
require(client.marked.isEmpty, "Space must end the composition")
print("PASS: segmented marked text, undo, commit, cancellation, Return raw commit, and Space confirm")

func checkCandidateMapping(_ input: String, promote: Bool) {
    func composition() -> Composition {
        let value = Composition()
        for letter in input { value.append(letter) }
        if promote { value.updateContextualOrder { _, _ in 1 } }
        return value
    }
    let value = composition()
    let displayed = value.candidates
    require(displayed.count > 1, "Missing mapping fixture for \(input)")
    if promote {
        let plain = Composition(offersEnglishMix: false)
        for letter in input { plain.append(letter) }
        require(displayed.first == plain.candidates[1], "Context promotion was not applied")
    } else {
        require(displayed.contains { text in
            text.unicodeScalars.contains { $0.properties.isIdeographic } &&
            text.utf8.contains { (65...90).contains($0) || (97...122).contains($0) }
        }, "Mixed fixture did not produce an English insertion: \(displayed)")
    }
    for start in displayed.indices {
        for limit in 1...(displayed.count - start) {
            require(value.expandedChoices(startingAt: start, limit: limit) == Array(displayed[start..<(start + limit)]),
                    "Expanded slice differs at \(start), \(limit): \(input)")
        }
        let regular = composition()
        let expanded = composition()
        require(regular.select(start) == expanded.selectExpanded(at: start), "Selection mapping differs: \(input), \(start)")
        require(regular.spelling == expanded.spelling, "Selection leaves different composition state")
    }
    require(!value.selectCandidate(-1).handled && !value.selectCandidate(displayed.count).handled,
            "Invalid candidate indices must remain unhandled")
    require(value.candidates == displayed, "Invalid selection changed the candidates")
}

// Dictionary loading is asynchronous; wait for the mixed fixture before checking it.
let mixedWarmup = Composition()
for letter in "nihaoswift" { mixedWarmup.append(letter) }
for _ in 0..<200 {
    if mixedWarmup.candidates.contains(where: { $0.contains("Swift") || $0.contains("swift") }) { break }
    Thread.sleep(forTimeInterval: 0.01)
}
checkCandidateMapping("nihao", promote: true)
checkCandidateMapping("nihaoswift", promote: false)
print("PASS: promoted and mixed candidate presentation, expanded slices, selections, and invalid indices")
