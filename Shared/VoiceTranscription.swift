import Foundation

protocol VoiceTranscriptionProvider {
    func transcribe(
        audioURL: URL,
        configuration: VoiceConfiguration
    ) async throws -> String
}

enum VoiceTranscriptionError: LocalizedError {
    case missingAPIKey
    case invalidEndpoint
    case unreadableAudio
    case invalidResponse
    case noSpeech
    case server(status: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            L10n.text("请在 YaH 中填写语音服务 API Key。", "Enter your voice service API key in YaH.")
        case .invalidEndpoint:
            L10n.text("语音服务地址无效，必须使用 HTTPS。", "The voice service URL must be a valid HTTPS address.")
        case .unreadableAudio:
            L10n.text("录音文件读取失败。", "Could not read the recording.")
        case .invalidResponse:
            L10n.text("语音服务返回了无法识别的结果。", "The voice service returned an unreadable result.")
        case .noSpeech:
            L10n.text("未识别到语音内容。", "No speech was detected.")
        case .server(let status, let message):
            L10n.text("转写失败（\(status)）：\(message)", "Transcription failed (\(status)). \(message)")
        }
    }
}

extension VoiceTranscriptionError {
    static func isTransient(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                 .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed:
                return true
            default: return false
            }
        }
        if case .server(let status, _) = error as? VoiceTranscriptionError {
            return status == 408 || status == 429 || status >= 500
        }
        return false
    }

    static func reason(for error: Error) -> String {
        if let urlError = error as? URLError {
            return urlError.code == .timedOut ? L10n.text("网络超时", "the connection timed out") : L10n.text("网络连接失败", "the network connection failed")
        }
        switch error as? VoiceTranscriptionError {
        case .server(let status, _): return status == 429 ? L10n.text("服务繁忙", "the service is busy") : L10n.text("服务异常 \(status)", "the service returned error \(status)")
        case .invalidResponse: return L10n.text("服务返回格式异常", "the service returned an invalid response")
        case .noSpeech: return L10n.text("未识别到语音内容", "no speech was detected")
        case .unreadableAudio: return L10n.text("录音读取失败", "the recording could not be read")
        default: return L10n.text("未知原因", "unknown reason")
        }
    }
}

enum VoiceTranscriptionProviderFactory {
    static func make(for configuration: VoiceConfiguration) -> VoiceTranscriptionProvider {
        switch configuration.provider {
        case .elevenLabs:
            ElevenLabsTranscriptionProvider()
        case .openAI:
            OpenAITranscriptionProvider()
        }
    }
}

struct OpenAITranscriptionProvider: VoiceTranscriptionProvider {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func transcribe(
        audioURL: URL,
        configuration: VoiceConfiguration
    ) async throws -> String {
        let apiKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            throw VoiceTranscriptionError.missingAPIKey
        }
        guard configuration.hasValidEndpoint, let endpoint = URL(string: configuration.endpoint) else {
            throw VoiceTranscriptionError.invalidEndpoint
        }
        guard let audio = try? Data(contentsOf: audioURL) else {
            throw VoiceTranscriptionError.unreadableAudio
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: endpoint, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = multipartBody(
            boundary: boundary,
            audio: audio,
            configuration: configuration
        )

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw VoiceTranscriptionError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let body = try? JSONDecoder().decode(OpenAIErrorResponse.self, from: data)
            throw VoiceTranscriptionError.server(
                status: http.statusCode,
                message: body?.error?.message ?? L10n.text("服务暂时不可用", "The service is temporarily unavailable.")
            )
        }

        guard let decoded = try? JSONDecoder().decode(OpenAITranscriptionResponse.self, from: data) else {
            throw VoiceTranscriptionError.invalidResponse
        }
        let text = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw VoiceTranscriptionError.noSpeech }
        return text
    }

    private func multipartBody(
        boundary: String,
        audio: Data,
        configuration: VoiceConfiguration
    ) -> Data {
        var body = Data()
        body.appendFormField(name: "model", value: configuration.model, boundary: boundary)
        body.appendFormField(name: "response_format", value: "json", boundary: boundary)
        if !configuration.language.isEmpty {
            body.appendFormField(name: "language", value: configuration.language, boundary: boundary)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append(
            "Content-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\n"
                .data(using: .utf8)!
        )
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(audio)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        return body
    }
}

private struct OpenAITranscriptionResponse: Decodable {
    let text: String
}

private struct OpenAIErrorResponse: Decodable {
    let error: Detail?

    struct Detail: Decodable {
        let message: String?
    }
}

struct ElevenLabsTranscriptionProvider: VoiceTranscriptionProvider {
    private static let polishInstruction = """
        Lightly edit this dictation in its original language or mixture of languages. \
        Fix punctuation and sentence breaks. Remove filler sounds, abandoned false starts, \
        and accidental repetition. When the speaker clearly corrects themselves, keep the final wording. \
        Preserve meaning, tone, names, numbers, and deliberate emphasis. Return only the edited dictation.
        """

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func transcribe(
        audioURL: URL,
        configuration: VoiceConfiguration
    ) async throws -> String {
        guard !configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VoiceTranscriptionError.missingAPIKey
        }
        guard configuration.hasValidEndpoint, let endpoint = URL(string: configuration.endpoint) else {
            throw VoiceTranscriptionError.invalidEndpoint
        }
        guard let audio = try? Data(contentsOf: audioURL) else {
            throw VoiceTranscriptionError.unreadableAudio
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: endpoint, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue(configuration.apiKey, forHTTPHeaderField: "xi-api-key")
        request.httpBody = multipartBody(
            boundary: boundary,
            audio: audio,
            configuration: configuration
        )

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw VoiceTranscriptionError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let body = try? JSONDecoder().decode(ElevenLabsErrorResponse.self, from: data)
            throw VoiceTranscriptionError.server(
                status: http.statusCode,
                message: body?.detail?.message ?? body?.detail?.status ?? L10n.text("服务暂时不可用", "The service is temporarily unavailable.")
            )
        }

        guard let decoded = try? JSONDecoder().decode(ElevenLabsTranscriptionResponse.self, from: data) else {
            throw VoiceTranscriptionError.invalidResponse
        }
        if configuration.supportsTranscriptCleanup, configuration.polishTranscript,
           let edit = decoded.editedTranscript, edit.kind == "transcript", let editedText = edit.text {
            let text = Self.cleanedTranscript(editedText)
            if !text.isEmpty { return text }
        }
        let text = Self.cleanedTranscript(decoded.text)
        guard !text.isEmpty else { throw VoiceTranscriptionError.noSpeech }
        return text
    }

    private static func cleanedTranscript(_ text: String) -> String {
        stripAudioEventTags(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Remove only known event labels; ordinary bracketed dictation must not be discarded.
    private static func stripAudioEventTags(_ text: String) -> String {
        let event = #"写字声|笑声|哭声|咳嗽声|咳嗽|叹气|呼吸声|呼吸|鼓掌|掌声|音乐|噪声|噪音|杂音|静默|沉默|静音"#
        let pattern = #"\[(?:"# + event + #")\]|\((?:"# + event + #")\)|（(?:"# + event + #")）|【(?:"# + event + #")】"#
        let stripped = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        return stripped.replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
    }

    private func multipartBody(
        boundary: String,
        audio: Data,
        configuration: VoiceConfiguration
    ) -> Data {
        var body = Data()
        body.appendFormField(name: "model_id", value: configuration.model, boundary: boundary)
        body.appendFormField(name: "tag_audio_events", value: "false", boundary: boundary)
        if configuration.supportsTranscriptCleanup, configuration.polishTranscript {
            body.appendFormField(name: "no_verbatim", value: "true", boundary: boundary)
            body.appendFormField(name: "transcript_edit", value: Self.polishInstruction, boundary: boundary)
        }
        if !configuration.language.isEmpty {
            body.appendFormField(name: "language_code", value: configuration.language, boundary: boundary)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append(
            "Content-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\n"
                .data(using: .utf8)!
        )
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(audio)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        return body
    }
}

private extension Data {
    mutating func appendFormField(name: String, value: String, boundary: String) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
        append(value.data(using: .utf8)!)
        append("\r\n".data(using: .utf8)!)
    }
}

private struct ElevenLabsTranscriptionResponse: Decodable {
    let text: String
    let editedTranscript: Edit?

    enum CodingKeys: String, CodingKey {
        case text
        case editedTranscript = "edited_transcript"
    }

    struct Edit: Decodable {
        let kind: String
        let text: String?
    }
}

private struct ElevenLabsErrorResponse: Decodable {
    let detail: Detail?

    struct Detail: Decodable {
        let message: String?
        let status: String?
    }
}
