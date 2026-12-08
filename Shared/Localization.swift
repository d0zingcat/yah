import Foundation

enum L10n {
    enum Language: String, CaseIterable, Identifiable {
        case system
        case simplifiedChinese = "zh-Hans"
        case english = "en"

        var id: String { rawValue }

        func resolved(using preferredLanguages: [String]) -> Self {
            guard self == .system else { return self }
            return preferredLanguages.lazy.compactMap(Self.matching).first ?? .english
        }

        fileprivate static func matching(_ identifier: String) -> Self? {
            let prefix = identifier.prefix { $0 != "-" && $0 != "_" }
            if prefix.caseInsensitiveCompare("zh") == .orderedSame ||
               prefix.caseInsensitiveCompare("yue") == .orderedSame {
                return .simplifiedChinese
            }
            if prefix.caseInsensitiveCompare("en") == .orderedSame {
                return .english
            }
            return nil
        }
    }

    static let preferenceKey = "yahInterfaceLanguage"
    #if os(iOS)
    static let sharedDefaults = UserDefaults(suiteName: "group.local.yah.voice")
    #endif

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var preference: Language?
        private var systemLanguage: Language?
        private var localePreference: Language?
        private var locale: Locale?

        init() {
            let center = NotificationCenter.default
            center.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
                self?.invalidateLocale()
            }
            #if os(iOS)
            center.addObserver(forName: UserDefaults.didChangeNotification, object: sharedDefaults, queue: nil) { [weak self] _ in
                self?.invalidatePreference()
            }
            #endif
        }

        func currentPreference() -> Language {
            lock.lock()
            defer { lock.unlock() }
            if let preference { return preference }
            let resolved: Language
            #if os(iOS)
            if let value = sharedDefaults?.string(forKey: preferenceKey),
               let language = Language(rawValue: value) {
                resolved = language
            } else {
                resolved = .system
            }
            #else
            resolved = .system
            #endif
            preference = resolved
            return resolved
        }

        func resolvedSystemLanguage() -> Language {
            lock.lock()
            defer { lock.unlock() }
            if let systemLanguage { return systemLanguage }
            let resolved = Language.system.resolved(using: Locale.preferredLanguages)
            systemLanguage = resolved
            return resolved
        }

        func currentLocale() -> Locale {
            let pref = currentPreference()
            lock.lock()
            if let locale, localePreference == pref {
                lock.unlock()
                return locale
            }
            lock.unlock()
            let computed = computeLocale(for: pref)
            lock.lock()
            localePreference = pref
            locale = computed
            lock.unlock()
            return computed
        }

        func computeLocale(for preference: Language) -> Locale {
            let language = preference == .system ? resolvedSystemLanguage() : preference
            let systemLocale = Locale.current
            if preference == .system, Language.matching(systemLocale.identifier) == language {
                return systemLocale
            }
            return Locale(identifier: language.rawValue)
        }

        func invalidateLocale() {
            lock.lock()
            systemLanguage = nil
            locale = nil
            localePreference = nil
            lock.unlock()
        }

        func invalidatePreference() {
            lock.lock()
            preference = nil
            locale = nil
            localePreference = nil
            lock.unlock()
        }

        func invalidateAll() {
            lock.lock()
            preference = nil
            systemLanguage = nil
            locale = nil
            localePreference = nil
            lock.unlock()
        }
    }

    private static let cache = Cache()

    static func invalidateCache() {
        cache.invalidateAll()
    }

    static var preference: Language { cache.currentPreference() }

    static var language: Language {
        let pref = cache.currentPreference()
        return pref == .system ? cache.resolvedSystemLanguage() : pref
    }

    static var locale: Locale { cache.currentLocale() }

    static func locale(for preference: Language) -> Locale {
        cache.computeLocale(for: preference)
    }

    static func text(_ zh: @autoclosure () -> String, _ en: @autoclosure () -> String) -> String {
        language == .simplifiedChinese ? zh() : en()
    }
}
