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
            let language = identifier.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first
            switch language {
            case "zh", "yue": return .simplifiedChinese
            case "en": return .english
            default: return nil
            }
        }
    }

    static let preferenceKey = "yahInterfaceLanguage"
    #if os(iOS)
    static let sharedDefaults = UserDefaults(suiteName: "group.local.yah.voice")
    #endif

    static var preference: Language {
        #if os(iOS)
        if let value = sharedDefaults?.string(forKey: preferenceKey),
           let language = Language(rawValue: value) {
            return language
        }
        #endif
        return .system
    }

    static var language: Language {
        preference.resolved(using: Locale.preferredLanguages)
    }

    static var locale: Locale { locale(for: preference) }

    static func locale(for preference: Language) -> Locale {
        let language = preference.resolved(using: Locale.preferredLanguages)
        let systemLocale = Locale.current
        if preference == .system, Language.matching(systemLocale.identifier) == language {
            return systemLocale
        }
        return Locale(identifier: language.rawValue)
    }

    static func text(_ zh: @autoclosure () -> String, _ en: @autoclosure () -> String) -> String {
        language == .simplifiedChinese ? zh() : en()
    }
}
