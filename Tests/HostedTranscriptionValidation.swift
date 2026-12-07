import Foundation

// Run from the repository root on macOS:
// (work=$(mktemp -d) && trap 'rm -rf "$work"' EXIT && \
//   swiftc -module-cache-path "$work/cache" Shared/VoiceConfiguration.swift Shared/VoiceTranscription.swift \
//   Shared/HostedDeviceAuth.swift Shared/Localization.swift Tests/HostedTranscriptionValidation.swift \
//   -o "$work/validate" && "$work/validate")
private final class HostedStubProtocol: URLProtocol {
    static var status = 200
    static var response = Data()
    static var lastRequest: URLRequest?
    static var lastBody = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        if let body = request.httpBody {
            Self.lastBody = body
        } else if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            stream.close()
            Self.lastBody = data
        }
        let http = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.response)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
enum HostedTranscriptionValidation {
    static func main() async throws {
        // Old saved configurations (no hosted provider, no profiles) still decode.
        let legacy = #"{"provider":"openAI","apiKey":"k","endpoint":"https://api.openai.com/v1/audio/transcriptions","model":"gpt-transcribe","language":"zh"}"#
        let decoded = try JSONDecoder().decode(VoiceConfiguration.self, from: Data(legacy.utf8))
        try expect(decoded.provider == .openAI && decoded.apiKey == "k" && !decoded.polishTranscript, "Legacy config changed")
        try expect(Array(VoiceConfiguration.Provider.allCases.prefix(2)) == [.elevenLabs, .openAI], "Existing providers must stay first")

        // Hosted round trip keeps per-provider profiles.
        var config = VoiceConfiguration.defaults
        config.apiKey = "eleven-key"
        config.switchProvider(to: .yahHosted)
        try expect(config.isHosted && config.apiKey.isEmpty && config.model == "scribe_v3", "Hosted defaults wrong")
        try expect(config.supportsTranscriptCleanup, "Hosted scribe_v3 should support polish")
        let reloaded = try JSONDecoder().decode(VoiceConfiguration.self, from: JSONEncoder().encode(config))
        try expect(reloaded.provider == .yahHosted, "Hosted provider lost")
        var back = reloaded
        back.switchProvider(to: .elevenLabs)
        try expect(back.apiKey == "eleven-key", "ElevenLabs key lost after switching to hosted and back")

        // Error mapping.
        func body(_ error: String) -> Data { Data(#"{"error":"\#(error)"}"#.utf8) }
        try expect(VoiceTranscriptionError.hosted(status: 401, data: body("token_expired")) == .hostedTokenExpired, "401 mapping")
        try expect(VoiceTranscriptionError.hosted(status: 429, data: body("device_quota")) == .hostedDeviceQuota, "device quota mapping")
        try expect(VoiceTranscriptionError.hosted(status: 429, data: body("global_quota")) == .hostedGlobalQuota, "global quota mapping")
        if case .server(let status, _) = VoiceTranscriptionError.hosted(status: 502, data: Data()) {
            try expect(status == 502, "502 mapping")
        } else { throw failure("502 should be a server error") }
        try expect(!VoiceTranscriptionError.isTransient(VoiceTranscriptionError.hostedDeviceQuota), "Quota errors must not be retried")

        // Consent and credential gating.
        try expect(config.readinessError(hostedConsent: false, hasHostedCredential: true) == .hostedConsentRequired, "Consent not enforced")
        try expect(config.readinessError(hostedConsent: true, hasHostedCredential: false) == .hostedTokenMissing, "Token not enforced")
        try expect(config.readinessError(hostedConsent: true, hasHostedCredential: true) == nil, "Hosted should be ready")
        var keyed = VoiceConfiguration.defaults
        try expect(keyed.readinessError(hostedConsent: false, hasHostedCredential: false) == .missingAPIKey, "API key check lost")
        keyed.apiKey = "x"
        try expect(keyed.readinessError(hostedConsent: false, hasHostedCredential: false) == nil, "Own key should not need consent")

        // Token selection and refresh window.
        let now = Date()
        var state = HostedDeviceState(keyId: "k", token: "t", expiresAt: now.addingTimeInterval(10 * 86400), devDeviceID: nil)
        try expect(HostedDeviceAuth.credential(for: state, now: now) == .token("t"), "Valid token ignored")
        try expect(!HostedDeviceAuth.needsRefresh(state, now: now, appAttestSupported: true), "Fresh token should not refresh")
        state.expiresAt = now.addingTimeInterval(2 * 86400)
        try expect(HostedDeviceAuth.needsRefresh(state, now: now, appAttestSupported: true), "Token within 3 days should refresh")
        state.expiresAt = now.addingTimeInterval(-1)
        try expect(HostedDeviceAuth.credential(for: state, now: now) == nil, "Expired token used")
        state.devDeviceID = "dev-id"
        try expect(HostedDeviceAuth.credential(for: state, now: now) == .devDevice("dev-id"), "Dev fallback missing")

        // Provider: no audio is sent without consent; request carries no API key header.
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [HostedStubProtocol.self]
        let session = URLSession(configuration: sessionConfiguration)
        let audioURL = URL(fileURLWithPath: ".hosted-validation-\(UUID().uuidString).wav")
        try Data([0, 1, 2]).write(to: audioURL)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let base = URL(string: "https://example.invalid")!

        HostedStubProtocol.lastRequest = nil
        let noConsent = YahHostedTranscriptionProvider(session: session, baseURL: base, consent: { false }, credential: { .token("t") })
        do {
            _ = try await noConsent.transcribe(audioURL: audioURL, configuration: config)
            throw failure("Transcribed without consent")
        } catch let error as VoiceTranscriptionError {
            try expect(error == .hostedConsentRequired, "Wrong error without consent")
        }
        try expect(HostedStubProtocol.lastRequest == nil, "Network request made without consent")

        let provider = YahHostedTranscriptionProvider(session: session, baseURL: base, consent: { true }, credential: { .token("t") })
        HostedStubProtocol.response = Data(#"{"text":"你好"}"#.utf8)
        HostedStubProtocol.status = 200
        config.polishTranscript = true
        let text = try await provider.transcribe(audioURL: audioURL, configuration: config)
        try expect(text == "你好", "Hosted transcript wrong")
        let request = HostedStubProtocol.lastRequest!
        try expect(request.url?.path == "/v1/transcribe", "Wrong path")
        try expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer t", "Missing bearer token")
        try expect(request.value(forHTTPHeaderField: "xi-api-key") == nil, "Hosted request must not carry an API key")
        let sent = String(decoding: HostedStubProtocol.lastBody, as: UTF8.self)
        try expect(sent.contains("name=\"polish\"") && !sent.contains("model_id"), "Hosted form fields wrong")

        HostedStubProtocol.status = 429
        HostedStubProtocol.response = body("device_quota")
        do {
            _ = try await provider.transcribe(audioURL: audioURL, configuration: config)
            throw failure("Quota error not thrown")
        } catch let error as VoiceTranscriptionError {
            try expect(error == .hostedDeviceQuota, "Quota error mapping through provider")
        }

        // Consent persists in a dedicated suite.
        let defaults = UserDefaults(suiteName: "hosted-validation-\(UUID().uuidString)")!
        try expect(!HostedConsent.isGranted(defaults: defaults), "Consent should default to off")
        HostedConsent.setGranted(true, defaults: defaults)
        try expect(HostedConsent.isGranted(defaults: defaults), "Consent not persisted")
        try expect(defaults.bool(forKey: "hostedTranscriptionConsent"), "Consent key changed")

        print("Hosted transcription validation passed.")
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "HostedTranscriptionValidation", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw failure(message) }
    }
}
