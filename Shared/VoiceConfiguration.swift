import Foundation
import Security

/// Settings for YaH's own transcription proxy (the Cloudflare Worker in `Worker/`).
enum YahHostedConfig {
    /// Placeholder: the owner replaces this with the deployed Worker URL.
    static let workerBaseURL = "https://yah-voice.example.workers.dev"
    static let model = "scribe_v3"
    static let consentDefaultsKey = "hostedTranscriptionConsent"
}

/// Explicit user consent to upload audio to YaH's server, stored in the App Group defaults.
enum HostedConsent {
    static let suiteName = "group.local.yah.voice"

    static func isGranted(defaults: UserDefaults? = UserDefaults(suiteName: suiteName)) -> Bool {
        defaults?.bool(forKey: YahHostedConfig.consentDefaultsKey) ?? false
    }

    static func setGranted(_ granted: Bool, defaults: UserDefaults? = UserDefaults(suiteName: suiteName)) {
        defaults?.set(granted, forKey: YahHostedConfig.consentDefaultsKey)
    }
}

struct VoiceConfiguration: Codable, Equatable {
    enum Provider: String, Codable, CaseIterable, Identifiable {
        case elevenLabs
        case openAI
        case yahHosted

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .elevenLabs: "ElevenLabs"
            case .openAI: "OpenAI"
            case .yahHosted: L10n.text("YaH 托管（无需 API Key）", "YaH Hosted (no API key)")
            }
        }

        var requiresAPIKey: Bool { self != .yahHosted }

        var defaultEndpoint: String {
            switch self {
            case .elevenLabs: "https://api.elevenlabs.io/v1/speech-to-text"
            case .openAI: "https://api.openai.com/v1/audio/transcriptions"
            case .yahHosted: YahHostedConfig.workerBaseURL
            }
        }

        var defaultModel: String {
            switch self {
            case .elevenLabs: "scribe_v3"
            case .openAI: "gpt-transcribe"
            case .yahHosted: YahHostedConfig.model
            }
        }

        var apiKeyPlaceholder: String {
            "\(displayName) API Key"
        }
    }

    struct ProviderSettings: Codable, Equatable {
        var apiKey: String
        var endpoint: String
        var model: String
        var language: String
        var polishTranscript: Bool

        static func defaults(for provider: Provider, language: String = "zh") -> ProviderSettings {
            ProviderSettings(
                apiKey: "",
                endpoint: provider.defaultEndpoint,
                model: provider.defaultModel,
                language: language,
                polishTranscript: false
            )
        }
    }

    var provider: Provider
    var profiles: [String: ProviderSettings]

    private var activeSettings: ProviderSettings {
        get { profiles[provider.rawValue] ?? .defaults(for: provider) }
        set { profiles[provider.rawValue] = newValue }
    }

    var apiKey: String {
        get { activeSettings.apiKey }
        set { activeSettings.apiKey = newValue }
    }

    var endpoint: String {
        get { activeSettings.endpoint }
        set { activeSettings.endpoint = newValue }
    }

    var model: String {
        get { activeSettings.model }
        set { activeSettings.model = newValue }
    }

    var language: String {
        get { activeSettings.language }
        set { activeSettings.language = newValue }
    }

    var polishTranscript: Bool {
        get { activeSettings.polishTranscript }
        set { activeSettings.polishTranscript = newValue }
    }

    static let defaults = VoiceConfiguration(
        provider: .elevenLabs,
        profiles: [Provider.elevenLabs.rawValue: .defaults(for: .elevenLabs)]
    )

    var supportsTranscriptCleanup: Bool {
        (provider == .elevenLabs || provider == .yahHosted) && ["scribe_v3", "scribe_v2", "scribe_v2_medical"].contains(model)
    }

    mutating func switchProvider(to newProvider: Provider) {
        guard newProvider != provider else { return }
        let currentLanguage = language
        if profiles[provider.rawValue] == nil {
            profiles[provider.rawValue] = .defaults(for: provider, language: currentLanguage)
        }
        var target = profiles[newProvider.rawValue] ?? .defaults(for: newProvider, language: currentLanguage)
        if newProvider != .elevenLabs && newProvider != .yahHosted {
            target.polishTranscript = false
        }
        provider = newProvider
        profiles[newProvider.rawValue] = target
    }

    private init(provider: Provider, profiles: [String: ProviderSettings]) {
        self.provider = provider
        self.profiles = profiles
    }

    private enum CodingKeys: String, CodingKey {
        case provider, profiles
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case apiKey, endpoint, model, language, polishTranscript
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decodedProvider = try values.decode(Provider.self, forKey: .provider)
        var decodedProfiles = (try? values.decodeIfPresent([String: ProviderSettings].self, forKey: .profiles)) ?? [:]

        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        if legacy.contains(.apiKey) {
            let apiKey = try legacy.decode(String.self, forKey: .apiKey)
            let endpoint = try legacy.decode(String.self, forKey: .endpoint)
            var model = try legacy.decode(String.self, forKey: .model)
            let language = try legacy.decode(String.self, forKey: .language)
            let savedPolish = try legacy.decodeIfPresent(Bool.self, forKey: .polishTranscript)
            // Upgrade the previous default while preserving custom endpoints and newly saved model choices.
            if savedPolish == nil, endpoint == Provider.elevenLabs.defaultEndpoint, model == "scribe_v2" {
                model = Provider.elevenLabs.defaultModel
            }
            decodedProfiles[decodedProvider.rawValue] = ProviderSettings(
                apiKey: apiKey,
                endpoint: endpoint,
                model: model,
                language: language,
                polishTranscript: savedPolish ?? false
            )
        } else if decodedProfiles[decodedProvider.rawValue] == nil {
            decodedProfiles[decodedProvider.rawValue] = .defaults(for: decodedProvider)
        }

        self.provider = decodedProvider
        self.profiles = decodedProfiles
    }

    var isHosted: Bool { provider == .yahHosted }

    var hasValidEndpoint: Bool {
        guard let url = URL(string: endpoint) else { return false }
        return url.scheme == "https" && !(url.host?.isEmpty ?? true)
    }
}

enum VoiceConfigurationError: LocalizedError {
    case keychainNotConfigured
    case keychainFailure(OSStatus)
    case invalidStoredData

    var errorDescription: String? {
        switch self {
        case .keychainNotConfigured:
            L10n.text("共享 Keychain 未配置，请使用有效的开发团队重新签名应用。", "The shared keychain is unavailable. Sign the app with a valid development team.")
        case .keychainFailure(let status):
            SecCopyErrorMessageString(status, nil).map { String($0) } ??
                L10n.text("语音服务配置读取失败（\(status)）。", "Could not read voice service settings (\(status)).")
        case .invalidStoredData:
            L10n.text("语音服务配置已损坏，请重新保存。", "The voice service settings are corrupt. Save them again.")
        }
    }
}

enum VoiceConfigurationStore {
    private static let service = "local.yah.voice-configuration"

    static func load() throws -> VoiceConfiguration? {
        var query = try baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw VoiceConfigurationError.keychainFailure(status) }
        guard let data = result as? Data else { throw VoiceConfigurationError.invalidStoredData }
        do {
            return try JSONDecoder().decode(VoiceConfiguration.self, from: data)
        } catch {
            throw VoiceConfigurationError.invalidStoredData
        }
    }

    static func save(_ configuration: VoiceConfiguration) throws {
        let data = try JSONEncoder().encode(configuration)
        var query = try baseQuery()
        let attributes = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ] as [String: Any]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else {
            throw VoiceConfigurationError.keychainFailure(status)
        }
        query.merge(attributes) { _, new in new }
        let addStatus = SecItemAdd(query as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw VoiceConfigurationError.keychainFailure(addStatus)
        }
    }

    static func remove() throws {
        let status = SecItemDelete(try baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw VoiceConfigurationError.keychainFailure(status)
        }
    }

    private static func baseQuery() throws -> [String: Any] {
        try keychainQuery(service: service, account: "voice")
    }

    /// Generic-password query in the shared access group, reused by other YaH keychain items.
    static func keychainQuery(service: String, account: String) throws -> [String: Any] {
        guard let configuredGroup = Bundle.main.object(
            forInfoDictionaryKey: "YahKeychainAccessGroup"
        ) as? String,
            !configuredGroup.isEmpty,
            !configuredGroup.contains("$(") else {
            throw VoiceConfigurationError.keychainNotConfigured
        }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: configuredGroup
        ]
    }
}
