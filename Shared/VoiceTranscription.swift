import Foundation

protocol VoiceTranscriptionProvider {
    func transcribe(
        audioURL: URL,
        configuration: VoiceConfiguration
    ) async throws -> String
}

enum VoiceTranscriptionTimeout {
    static let requestTimeout: TimeInterval = 15
    static let resourceTimeout: TimeInterval = 20
    static let totalTimeout: TimeInterval = 30

    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()
}

enum VoiceTranscriptionError: LocalizedError {
    case missingAPIKey
    case invalidEndpoint
    case unreadableAudio
    case invalidResponse
    case noSpeech
    case timedOut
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
        case .timedOut:
            L10n.text("语音转写超时，请检查网络后重试。", "Voice transcription timed out. Check your connection and try again.")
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
        switch error as? VoiceTranscriptionError {
        case .timedOut:
            return true
        case .server(let status, _):
            return status == 408 || status == 429 || status >= 500
        default:
            return false
        }
    }

    static func reason(for error: Error) -> String {
        if let urlError = error as? URLError {
            return urlError.code == .timedOut ? L10n.text("网络超时", "the connection timed out") : L10n.text("网络连接失败", "the network connection failed")
        }
        switch error as? VoiceTranscriptionError {
        case .timedOut: return L10n.text("网络超时", "the connection timed out")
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

private enum TranscriptionHTTPClient {
    private static let decoder = JSONDecoder()

    static func sendMultipart<Response: Decodable, ErrorBody: Decodable>(
        session: URLSession,
        audioURL: URL,
        configuration: VoiceConfiguration,
        authHeader: (name: String, value: (String) -> String),
        fields: [(name: String, value: String)],
        responseType: Response.Type,
        errorType: ErrorBody.Type,
        extractErrorMessage: (ErrorBody) -> String?
    ) async throws -> Response {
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
        var body = Data()
        for field in fields {
            body.appendFormField(name: field.name, value: field.value, boundary: boundary)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append(
            "Content-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\n"
                .data(using: .utf8)!
        )
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(audio)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var request = URLRequest(url: endpoint, timeoutInterval: VoiceTranscriptionTimeout.requestTimeout)
        request.httpMethod = "POST"
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue(authHeader.value(apiKey), forHTTPHeaderField: authHeader.name)
        request.httpBody = body

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw VoiceTranscriptionError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let errorBody = try? decoder.decode(errorType, from: data)
            throw VoiceTranscriptionError.server(
                status: http.statusCode,
                message: errorBody.flatMap(extractErrorMessage)
                    ?? L10n.text("服务暂时不可用", "The service is temporarily unavailable.")
            )
        }

        guard let decoded = try? decoder.decode(responseType, from: data) else {
            throw VoiceTranscriptionError.invalidResponse
        }
        return decoded
    }
}

struct OpenAITranscriptionProvider: VoiceTranscriptionProvider {
    private let session: URLSession

    init(session: URLSession = VoiceTranscriptionTimeout.defaultSession) {
        self.session = session
    }

    func transcribe(
        audioURL: URL,
        configuration: VoiceConfiguration
    ) async throws -> String {
        var fields: [(String, String)] = [
            ("model", configuration.model),
            ("response_format", "json")
        ]
        if !configuration.language.isEmpty {
            fields.append(("language", configuration.language))
        }
        let decoded = try await TranscriptionHTTPClient.sendMultipart(
            session: session,
            audioURL: audioURL,
            configuration: configuration,
            authHeader: (name: "Authorization", value: { "Bearer \($0)" }),
            fields: fields,
            responseType: OpenAITranscriptionResponse.self,
            errorType: OpenAIErrorResponse.self,
            extractErrorMessage: { $0.error?.message }
        )
        let text = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw VoiceTranscriptionError.noSpeech }
        return text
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

    private static let audioEventRegex: NSRegularExpression = {
        let event = #"写字声|笑声|哭声|咳嗽声|咳嗽|叹气|呼吸声|呼吸|鼓掌|掌声|音乐|噪声|噪音|杂音|静默|沉默|静音"#
        let label = #"(?:说话者\h*\d+\h*)?(?:"# + event + ")"
        let pattern = #"\["# + label + #"\]|\("# + label + #"\)|（"# + label + #"）|【"# + label + #"】"#
        return try! NSRegularExpression(pattern: pattern)
    }()

    private static let multiSpaceRegex = try! NSRegularExpression(pattern: #" {2,}"#)

    private let session: URLSession

    init(session: URLSession = VoiceTranscriptionTimeout.defaultSession) {
        self.session = session
    }

    func transcribe(
        audioURL: URL,
        configuration: VoiceConfiguration
    ) async throws -> String {
        var fields: [(String, String)] = [
            ("model_id", configuration.model),
            ("tag_audio_events", "false")
        ]
        if configuration.supportsTranscriptCleanup, configuration.polishTranscript {
            fields.append(("no_verbatim", "true"))
            fields.append(("transcript_edit", Self.polishInstruction))
        }
        if !configuration.language.isEmpty {
            fields.append(("language_code", configuration.language))
        }
        let decoded = try await TranscriptionHTTPClient.sendMultipart(
            session: session,
            audioURL: audioURL,
            configuration: configuration,
            authHeader: (name: "xi-api-key", value: { $0 }),
            fields: fields,
            responseType: ElevenLabsTranscriptionResponse.self,
            errorType: ElevenLabsErrorResponse.self,
            extractErrorMessage: { $0.detail?.message ?? $0.detail?.status }
        )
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
        let range = NSRange(text.startIndex..., in: text)
        let stripped = audioEventRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        let strippedRange = NSRange(stripped.startIndex..., in: stripped)
        return multiSpaceRegex.stringByReplacingMatches(in: stripped, range: strippedRange, withTemplate: " ")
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
