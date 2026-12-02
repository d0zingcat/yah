import Foundation

// Run from the repository root on macOS:
// (work=$(mktemp -d) && trap 'rm -rf "$work"' EXIT && \
//   swiftc -module-cache-path "$work/cache" -D VOICE_HANDOFF_VALIDATION \
//   -import-objc-header Shared/VoiceNotifications.h Shared/VoiceHandoff.swift \
//   Tests/VoiceHandoffValidation.swift -o "$work/validate" && "$work/validate")
@main
enum VoiceHandoffValidation {
    @MainActor
    static func main() throws {
        if let index = CommandLine.arguments.firstIndex(of: "--writer") {
            let writer = CommandLine.arguments[index + 1]
            for line in 0..<200 {
                VoiceDebugLog.warning("validation", "\(writer)-\(line)")
            }
            return
        }
        if ProcessInfo.processInfo.environment["YAH_VOICE_VALIDATION_DIRECTORY"] == nil {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let validation = try launch(in: directory, arguments: [])
            try wait(for: validation)
            return
        }

        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAH_VOICE_VALIDATION_DIRECTORY"]!)
        try validateHandoff(at: root)
        try validateDiagnostics(at: root)
        print("Voice handoff and cross-process log validation passed.")
    }

    @MainActor
    private static func validateHandoff(at root: URL) throws {
        precondition(VoiceHandoff.pending() == nil)
        VoiceHandoff.clearExpired()
        precondition(VoiceDebugLog.read().isEmpty)

        try VoiceHandoff.issueKeyboardTicket()
        let ticket = VoiceHandoff.keyboardTicket()!
        let ticketURL = URL(string: "\(VoiceHandoff.urlScheme)://start/\(ticket.uuidString)")!
        precondition(VoiceHandoff.acceptKeyboardLink(ticketURL))
        precondition(!VoiceHandoff.acceptKeyboardLink(ticketURL))

        let id = UUID()
        let transcript = "private transcript"
        try VoiceHandoff.publish(transcript, recordingID: id)
        precondition(VoiceHandoff.pending()?.text == transcript)
        precondition(VoiceHandoff.pending(for: id)?.text == transcript)
        let resultFile = root.appendingPathComponent("voice-results").appendingPathComponent(id.uuidString)
        let globalData = try Data(contentsOf: root.appendingPathComponent("pending-transcript.json"))
        let recordingData = try Data(contentsOf: resultFile)
        precondition(globalData == recordingData)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-301)], ofItemAtPath: resultFile.path)
        VoiceHandoff.clearExpired()
        precondition(VoiceHandoff.pending(for: id) == nil)
        precondition(VoiceHandoff.pending()?.text == transcript)

        let session = VoiceHandoff.Standby(id: id, expires: Date().addingTimeInterval(30))
        try VoiceHandoff.publishStandby(session, notify: true)
        let start = try VoiceHandoff.requestStart(in: session)
        let duplicate = try VoiceHandoff.requestStart(in: session)
        precondition(start == duplicate)
        VoiceHandoff.clearStart(start)
        precondition(VoiceHandoff.pendingStart(in: session) == nil)

        try VoiceHandoff.publishArmedStart(launchID: id, sessionID: id)
        precondition(VoiceHandoff.consumeArmedStart(UUID(), in: session) == nil)
        precondition(VoiceHandoff.consumeArmedStart(id, in: session)?.launchID == id)
        precondition(VoiceHandoff.consumeArmedStart(id, in: session) == nil)
        VoiceHandoff.finishStandby(session)
        precondition(VoiceHandoff.standby() == nil)

        let stale = VoiceHandoff.Recording(id: id, started: Date(), updated: Date().addingTimeInterval(-6))
        try VoiceHandoff.publishRecording(stale)
        precondition(VoiceHandoff.activeRecording() == nil)
        VoiceHandoff.endRecording(id)

        let log = VoiceDebugLog.read()
        precondition(log.components(separatedBy: "standby start requested").count == 2)
        precondition(!log.contains(transcript) && !log.contains(id.uuidString) && !log.contains(ticket.uuidString))
    }

    private static func validateDiagnostics(at root: URL) throws {
        let invalidPayload = "private invalid payload"
        try Data(invalidPayload.utf8).write(to: root.appendingPathComponent("voice-session.json"))
        for _ in 0..<100 {
            precondition(VoiceHandoff.activeRecording() == nil)
        }
        let lock = root.appendingPathComponent("voice-control.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        do {
            _ = try VoiceHandoff.rememberForegroundStart()
            preconditionFailure("Expected opening control lock to throw")
        } catch {}

        let diagnostics = VoiceDebugLog.read()
        precondition(diagnostics.components(separatedBy: "decode voice-session.json: invalidData").count == 2)
        precondition(diagnostics.contains("openLock voice-control.lock: ioFailure"))
        precondition(!diagnostics.contains(invalidPayload) && !diagnostics.contains(root.path))

        VoiceDebugLog.clear()
        let writerA = try launch(in: root, arguments: ["--writer", "writer-a"])
        let writerB = try launch(in: root, arguments: ["--writer", "writer-b"])
        try wait(for: writerA)
        try wait(for: writerB)
        let lines = VoiceDebugLog.read().split(separator: "\n")
        let messages = Set(lines.compactMap { $0.split(separator: " ").last.map(String.init) })
        precondition(lines.count == 400)
        for line in 0..<200 {
            precondition(messages.contains("writer-a-\(line)") && messages.contains("writer-b-\(line)"))
        }

        let largeMessage = String(repeating: "語", count: 10_000)
        for _ in 0..<3 { VoiceDebugLog.warning("validation", largeMessage) }
        let boundedLog = VoiceDebugLog.read()
        precondition(boundedLog.utf8.count <= 65_536 && boundedLog.hasSuffix(largeMessage + "\n"))
        VoiceDebugLog.clear()
        precondition(VoiceDebugLog.read().isEmpty)
    }

    private static func launch(in directory: URL, arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["-voiceDebugLogLevel", "1"] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["YAH_VOICE_VALIDATION_DIRECTORY"] = directory.path
        process.environment = environment
        try process.run()
        return process
    }

    private static func wait(for process: Process) throws {
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "VoiceHandoffValidation", code: Int(process.terminationStatus))
        }
    }
}
