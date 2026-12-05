import Foundation
import Security

struct VoiceConfiguration: Codable, Equatable {
    enum Provider: String, Codable, CaseIterable, Identifiable {
        case elevenLabs
        case openAI

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .elevenLabs: "ElevenLabs"
            case .openAI: "OpenAI"
            }
        }

        var defaultEndpoint: String {
            switch self {
            case .elevenLabs: "https://api.elevenlabs.io/v1/speech-to-text"
            case .openAI: "https://api.openai.com/v1/audio/transcriptions"
            }
        }

        var defaultModel: String {
            switch self {
            case .elevenLabs: "scribe_v3"
            case .openAI: "gpt-4o-transcribe"
            }
        }

        var apiKeyPlaceholder: String {
            "\(displayName) API Key"
        }
    }

    var provider: Provider
    var apiKey: String
    var endpoint: String
    var model: String
    var language: String
    var polishTranscript: Bool

    static let defaults = VoiceConfiguration(
        provider: .elevenLabs,
        apiKey: "",
        endpoint: Provider.elevenLabs.defaultEndpoint,
        model: Provider.elevenLabs.defaultModel,
        language: "zh",
        polishTranscript: false
    )

    var supportsTranscriptCleanup: Bool {
        provider == .elevenLabs && ["scribe_v3", "scribe_v2", "scribe_v2_medical"].contains(model)
    }

    mutating func applyDefaults(for newProvider: Provider) {
        let defaultEndpoints = Set(Provider.allCases.map(\.defaultEndpoint))
        let defaultModels = Set(Provider.allCases.map(\.defaultModel))
        if endpoint.isEmpty || defaultEndpoints.contains(endpoint) {
            endpoint = newProvider.defaultEndpoint
        }
        if model.isEmpty || defaultModels.contains(model) {
            model = newProvider.defaultModel
        }
        if !supportsTranscriptCleanup {
            polishTranscript = false
        }
    }

    private init(provider: Provider, apiKey: String, endpoint: String, model: String, language: String, polishTranscript: Bool) {
        self.provider = provider
        self.apiKey = apiKey
        self.endpoint = endpoint
        self.model = model
        self.language = language
        self.polishTranscript = polishTranscript
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        provider = try values.decode(Provider.self, forKey: .provider)
        apiKey = try values.decode(String.self, forKey: .apiKey)
        endpoint = try values.decode(String.self, forKey: .endpoint)
        model = try values.decode(String.self, forKey: .model)
        language = try values.decode(String.self, forKey: .language)
        let savedPolish = try values.decodeIfPresent(Bool.self, forKey: .polishTranscript)
        polishTranscript = savedPolish ?? false
        // Upgrade the previous default while preserving custom endpoints and newly saved model choices.
        if savedPolish == nil, endpoint == Self.defaults.endpoint, model == "scribe_v2" {
            model = Self.defaults.model
        }
    }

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
            kSecAttrAccount as String: "voice",
            kSecAttrAccessGroup as String: configuredGroup
        ]
    }
}
