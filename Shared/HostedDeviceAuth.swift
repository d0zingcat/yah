import Foundation
import Security
import CryptoKit
import DeviceCheck

/// Device identity for YaH Hosted dictation, kept in the shared keychain so the keyboard can read it.
/// Only the host app creates it: App Attest is not available to extensions.
struct HostedDeviceState: Codable, Equatable {
    var keyId: String?
    var token: String?
    var expiresAt: Date?
    /// Random identity used only when App Attest is unsupported (simulator). Honored by development Workers only.
    var devDeviceID: String?
}

enum HostedCredential: Equatable {
    case token(String)
    case devDevice(String)

    func apply(to request: inout URLRequest) {
        switch self {
        case .token(let token): request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .devDevice(let id): request.setValue(id, forHTTPHeaderField: "X-Dev-Device")
        }
    }
}

struct HostedQuota: Codable, Equatable {
    let deviceRemainingSeconds: Int
    let deviceDailySeconds: Int
}

enum HostedAuthError: LocalizedError {
    case invalidResponse
    case server(status: Int)
    case unavailable

    var errorDescription: String? {
        switch self {
        case .invalidResponse: L10n.text("托管服务返回了无法识别的结果。", "The hosted service returned an unreadable result.")
        case .server(let status): L10n.text("托管服务验证失败（\(status)）。", "Hosted service sign-in failed (\(status)).")
        case .unavailable: L10n.text("托管服务暂时不可用。", "The hosted service is unavailable.")
        }
    }
}

enum HostedDeviceStore {
    private static let service = "local.yah.hosted-device"

    static func load() -> HostedDeviceState {
        guard var query = try? VoiceConfigurationStore.keychainQuery(service: service, account: "device") else { return HostedDeviceState() }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let state = try? JSONDecoder().decode(HostedDeviceState.self, from: data) else { return HostedDeviceState() }
        return state
    }

    static func save(_ state: HostedDeviceState) throws {
        let data = try JSONEncoder().encode(state)
        var query = try VoiceConfigurationStore.keychainQuery(service: service, account: "device")
        let attributes = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ] as [String: Any]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw VoiceConfigurationError.keychainFailure(status) }
        query.merge(attributes) { _, new in new }
        let addStatus = SecItemAdd(query as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw VoiceConfigurationError.keychainFailure(addStatus) }
    }
}

enum HostedDeviceAuth {
    /// Renew when the token is missing or expires within this window.
    static let refreshWindow: TimeInterval = 3 * 24 * 60 * 60

    // MARK: Pure helpers

    static func credential(for state: HostedDeviceState, now: Date = Date()) -> HostedCredential? {
        if let token = state.token, !token.isEmpty, let expiresAt = state.expiresAt, expiresAt > now {
            return .token(token)
        }
        if let id = state.devDeviceID, !id.isEmpty { return .devDevice(id) }
        return nil
    }

    static func needsRefresh(_ state: HostedDeviceState, now: Date = Date(), appAttestSupported: Bool) -> Bool {
        if !appAttestSupported { return state.devDeviceID?.isEmpty ?? true }
        guard let token = state.token, !token.isEmpty, let expiresAt = state.expiresAt else { return true }
        return expiresAt.timeIntervalSince(now) < refreshWindow
    }

    /// Readable by the keyboard and the host app.
    static func currentCredential() -> HostedCredential? {
        credential(for: HostedDeviceStore.load())
    }

    // MARK: Host app only

    private static func url(_ path: String, base: URL) -> URL { base.appendingPathComponent(path) }

    private static var defaultBase: URL { URL(string: YahHostedConfig.workerBaseURL)! }

    /// Registers this device with the Worker when no usable token exists. Call from the host app only.
    static func refreshIfNeeded(
        force: Bool = false,
        session: URLSession = .shared,
        baseURL: URL? = nil
    ) async throws {
        let base = baseURL ?? defaultBase
        var state = HostedDeviceStore.load()
        let service = DCAppAttestService.shared
        guard service.isSupported else {
            if state.devDeviceID?.isEmpty ?? true {
                state.devDeviceID = UUID().uuidString
                try HostedDeviceStore.save(state)
            }
            return
        }
        guard force || needsRefresh(state, appAttestSupported: true) else { return }

        let challengeData = try await post(url("v1/attest/challenge", base: base), body: Data(), session: session)
        guard let challenge = (try? JSONSerialization.jsonObject(with: challengeData) as? [String: Any])?["challenge"] as? String else {
            throw HostedAuthError.invalidResponse
        }
        // App Attest keys can be attested once, so every renewal uses a fresh key.
        let keyId = try await service.generateKey()
        let clientDataHash = Data(SHA256.hash(data: Data(challenge.utf8)))
        let attestation = try await service.attestKey(keyId, clientDataHash: clientDataHash)
        let payload = try JSONSerialization.data(withJSONObject: [
            "keyId": keyId,
            "attestation": attestation.base64EncodedString(),
            "challenge": challenge
        ])
        let data = try await post(url("v1/attest/register", base: base), body: payload, session: session)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = object["token"] as? String,
              let expires = object["expiresAt"] as? Double else {
            throw HostedAuthError.invalidResponse
        }
        state.keyId = keyId
        state.token = token
        state.expiresAt = Date(timeIntervalSince1970: expires)
        try HostedDeviceStore.save(state)
    }

    /// Launch/foreground hook: renews the token when the saved configuration uses hosted mode and consent was given.
    static func refreshForStoredConfiguration() async {
        guard HostedConsent.isGranted(),
              let stored = try? VoiceConfigurationStore.load(), stored.isHosted else { return }
        try? await refreshIfNeeded()
    }

    /// Best-effort remaining daily quota.
    static func fetchQuota(session: URLSession = .shared, baseURL: URL? = nil) async -> HostedQuota? {
        guard let credential = currentCredential() else { return nil }
        var request = URLRequest(url: url("v1/quota", base: baseURL ?? defaultBase), timeoutInterval: 15)
        credential.apply(to: &request)
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(HostedQuota.self, from: data)
    }

    private static func post(_ url: URL, body: Data, session: URLSession) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HostedAuthError.invalidResponse }
        guard (200...299).contains(http.statusCode) else { throw HostedAuthError.server(status: http.statusCode) }
        return data
    }
}
