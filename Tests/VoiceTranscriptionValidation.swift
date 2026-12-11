import Foundation

private final class StubTranscriptionProtocol: URLProtocol {
    static var response = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.response)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
enum VoiceTranscriptionValidation {
    static func main() async throws {
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [StubTranscriptionProtocol.self]
        let provider = ElevenLabsTranscriptionProvider(session: URLSession(configuration: sessionConfiguration))
        var configuration = VoiceConfiguration.defaults
        configuration.apiKey = "test-key"
        let audioURL = URL(fileURLWithPath: ".voice-transcription-test-\(UUID().uuidString).wav")
        try Data([0]).write(to: audioURL)
        defer { try? FileManager.default.removeItem(at: audioURL) }

        func transcribe(_ response: [String: Any]) async throws -> String {
            StubTranscriptionProtocol.response = try JSONSerialization.data(withJSONObject: response)
            return try await provider.transcribe(audioURL: audioURL, configuration: configuration)
        }

        let original = "请保留（声音设计）和[笑话]，以及(发音)。"
        let raw = try await transcribe(["text": original])
        try expect(raw == original, "Dictated text was lost: \(raw)")

        let events = try await transcribe(["text": "你好[写字声]，(咳嗽)世界（笑声）【掌声】！"])
        try expect(events == "你好，世界！", "Audio events were not removed: \(events)")

        let taggedQuestion = "我已经订好会议室了[说话者2咳嗽声]，你几点到？"
        let expectedQuestion = "我已经订好会议室了，你几点到？"
        let question = try await transcribe(["text": taggedQuestion])
        try expect(question == expectedQuestion, "Speaker audio event was not removed: \(question)")

        let speakerNote = "请保留[说话者2在咳嗽]。"
        let note = try await transcribe(["text": speakerNote + "（说话者 １２ 笑声）"])
        try expect(note == speakerNote, "Speaker audio event cleanup changed dictated text: \(note)")

        configuration.polishTranscript = true
        let edited = try await transcribe([
            "text": "原始文本",
            "edited_transcript": ["kind": "transcript", "text": original]
        ])
        try expect(edited == original, "Edited dictation was lost: \(edited)")
        let editedQuestion = try await transcribe([
            "text": original,
            "edited_transcript": ["kind": "transcript", "text": taggedQuestion]
        ])
        try expect(editedQuestion == expectedQuestion, "Edited speaker audio event was not removed: \(editedQuestion)")
        let fallback = try await transcribe([
            "text": original,
            "edited_transcript": ["kind": "transcript", "text": "（笑声）"]
        ])
        try expect(fallback == original, "Original dictation was lost when the edit was empty: \(fallback)")

        print("Voice transcription validation passed.")
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else {
            throw NSError(domain: "VoiceTranscriptionValidation", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
}
