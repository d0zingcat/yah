import UIKit

struct EnglishShift {
    enum Case { case lower, upper, locked }

    private(set) var overrideCase: Case?
    private var lastTap: TimeInterval?

    mutating func tap(at time: TimeInterval, current: Case) {
        if current == .locked {
            overrideCase = .lower
            lastTap = nil
        } else if let previous = lastTap, time - previous <= 0.35 {
            overrideCase = .locked
            lastTap = nil
        } else {
            overrideCase = current == .lower ? .upper : .lower
            lastTap = time
        }
    }

    mutating func cancelDoubleTap() { lastTap = nil }

    mutating func consumeOverride() {
        cancelDoubleTap()
        if overrideCase != .locked { overrideCase = nil }
    }
}

@MainActor
final class EnglishTyping {
    private lazy var checker = UITextChecker()
    private var lastCompletions: (prefix: String, words: [String])?

    func clear() { lastCompletions = nil }

    func completions(for prefix: String) -> [String] {
        if let lastCompletions, lastCompletions.prefix == prefix { return lastCompletions.words }

        let spelling = Self.normalized(prefix)
        let range = NSRange(location: 0, length: spelling.utf16.count)
        let matches = checker.completions(forPartialWordRange: range, in: spelling, language: "en_US") ?? []
        let uppercase = prefix == prefix.uppercased()
        var words: [String] = []
        for match in matches where Self.normalized(match).hasPrefix(spelling) && match.count > prefix.count {
            guard !match.contains(where: \.isWhitespace) else { continue }
            let suffix = match.dropFirst(prefix.count)
            let word = prefix + (uppercase ? suffix.uppercased() : String(suffix))
            if !words.contains(word) { words.append(word) }
            if words.count == 5 { break }
        }
        lastCompletions = (prefix, words)
        return words
    }

    static func prefix(before: String?, after: String?) -> String? {
        if let next = after?.first, isWordCharacter(next) { return nil }
        guard let before else { return nil }
        let token = before.reversed().prefix(33).prefix(while: isWordCharacter).reversed()
        let prefix = String(token.drop(while: isApostrophe))
        guard (2...32).contains(prefix.count), prefix.allSatisfy({
            ($0.isASCII && $0.isLetter) || isApostrophe($0)
        }), prefix.filter(\.isLetter).count >= 2 else { return nil }
        return prefix
    }

    static func shouldCapitalize(_ type: UITextAutocapitalizationType, before: String?) -> Bool {
        switch type {
        case .none: return false
        case .allCharacters: return true
        case .words:
            guard let before else { return false }
            return before.last.map { !isWordCharacter($0) } ?? true
        case .sentences:
            guard let before else { return false }
            let last = before.reversed().first {
                $0.isNewline || (!$0.isWhitespace && !"\"'”’»)]}“‘«([{「『【".contains($0))
            }
            guard let last else { return true }
            if last.isNewline || "。！？".contains(last) { return true }
            // Require whitespace or a closing quote after ASCII punctuation so
            // typing a decimal or a domain in a prose field keeps its casing.
            return before.last != last && ".!?".contains(last)
        @unknown default: return false
        }
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || "_@-".contains(character) || isApostrophe(character)
    }

    private static func isApostrophe(_ character: Character) -> Bool {
        character == "'" || character == "’"
    }

    private static func normalized(_ word: String) -> String {
        word.lowercased().replacingOccurrences(of: "’", with: "'")
    }
}
