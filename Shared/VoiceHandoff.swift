import Foundation
import OSLog

private let voiceAppGroup = "group.local.yah.voice"

private func voiceContainer() -> URL? {
    #if VOICE_HANDOFF_VALIDATION
    return ProcessInfo.processInfo.environment["YAH_VOICE_VALIDATION_DIRECTORY"].map {
        URL(fileURLWithPath: $0, isDirectory: true)
    }
    #else
    return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: voiceAppGroup)
    #endif
}

struct VoiceHandoff: Codable {
    static let urlScheme = "dev.d0zingcat.yah.voice"

    static func ownsBundleIdentifier(_ identifier: String) -> Bool {
        identifier == "dev.d0zingcat.yah" || identifier.hasPrefix("dev.d0zingcat.yah.")
            || identifier.hasPrefix("local.yah.")
    }

    let id: UUID
    let text: String
    let expires: Date
    let recordingID: UUID?

    // Only the containing app issues and consumes tickets. An ordinary external link can open
    // the settings screen, but only an unused ticket from our app group can begin recording.
    static func keyboardTicket() -> UUID? {
        guard let data = Store.readData(.ticket) else { return nil }
        guard let value = String(data: data, encoding: .utf8), let ticket = UUID(uuidString: value) else {
            Store.report(.ticket, .decode, .invalidData)
            return nil
        }
        return ticket
    }

    static func issueKeyboardTicket() throws {
        try Store.writeData(Data(UUID().uuidString.utf8), to: .ticket)
    }

    @MainActor static func acceptKeyboardLink(_ url: URL) -> Bool {
        guard url.scheme == urlScheme, ["start", "standby", "resume"].contains(url.host),
              let ticket = UUID(uuidString: url.lastPathComponent), ticket == keyboardTicket() else { return false }
        do {
            try issueKeyboardTicket()
            Store.transition(.keyboardLinkAccepted)
            return true
        } catch { return false }
    }

    static func publish(_ text: String, recordingID: UUID? = nil) throws {
        clearExpired()
        let item = VoiceHandoff(id: UUID(), text: text, expires: Date().addingTimeInterval(300), recordingID: recordingID)
        let data = try Store.encode(item, for: .transcript)
        if let recordingID { try Store.writeResult(data, for: recordingID) }
        try Store.writeData(data, to: .transcript)
        notifyStateChanged()
        Store.transition(.transcriptPublished)
    }

    static func pending() -> VoiceHandoff? {
        guard let item = Store.read(Self.self, .transcript), item.expires > Date() else { return nil }
        return item
    }

    static func pending(for recording: UUID) -> VoiceHandoff? {
        guard let item = Store.read(Self.self, .results, resultID: recording),
              item.recordingID == recording, item.expires > Date() else { return nil }
        return item
    }

    // Only the containing app clears the shared file. The keyboard reads it.
    static func clearExpired() {
        Store.pruneResults()
        if pending() == nil { try? Store.remove(.transcript) }
    }
}

extension VoiceHandoff {
    struct Preview: Codable {
        let text: String
        let levels: [Float]
        let updated: Date
    }

    struct Recording: Codable {
        let id: UUID
        let started: Date
        var updated = Date()
        var transcribing = false
        var preview: Preview?

        var currentPreview: Preview? {
            guard !transcribing, let preview, (0..<5).contains(Date().timeIntervalSince(preview.updated)) else { return nil }
            return preview
        }

        mutating func updatePreview(text: String, levels: [Float]) {
            guard !transcribing else { preview = nil; return }
            updated = Date()
            let safeLevels = levels.suffix(16).map { $0.isFinite ? min(1, max(0, $0)) : 0 }
            preview = Preview(text: String(text.suffix(120)), levels: safeLevels, updated: updated)
        }

        var stopSignal: String { "local.yah.stop." + id.uuidString }
        var cancelSignal: String { "local.yah.cancel." + id.uuidString }
    }

    static func publishRecording(_ recording: Recording) throws {
        try Store.write(recording, .recording)
        notifyStateChanged()
    }

    static func activeRecording() -> Recording? {
        guard let recording = Store.read(Recording.self, .recording),
              (0..<5).contains(Date().timeIntervalSince(recording.updated)) else { return nil }
        return recording
    }

    static func preview(for recording: UUID) -> Preview? {
        guard let state = activeRecording(), state.id == recording else { return nil }
        return state.currentPreview
    }

    struct Recovery: Codable {
        let recording: UUID
        let expires: Date
    }

    // Only the identifier crosses the app group. Audio stays in the containing app.
    static func publishRecovery(_ recording: UUID, expires: Date) throws {
        try Store.write(Recovery(recording: recording, expires: expires), .recovery)
        Store.transition(.recoveryPublished)
    }

    static func recovery() -> Recovery? {
        guard let job = Store.read(Recovery.self, .recovery), job.expires > Date() else { return nil }
        return job
    }

    static func clearRecovery(_ id: UUID) {
        guard Store.read(Recovery.self, .recovery)?.recording == id else { return }
        try? Store.remove(.recovery)
    }

    static func endRecording(_ id: UUID) {
        guard Store.read(Recording.self, .recording)?.id == id else { return }
        let removed = (try? Store.remove(.recording)) != nil
        notifyStateChanged()
        if removed { Store.transition(.recordingEnded) }
    }
}

import UserNotifications

enum VoicePrompt {
    static let identifier = "local.yah.voice.user-request"

    static func request() async throws -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized,
              settings.alertSetting == .enabled || settings.notificationCenterSetting == .enabled else { return false }
        let content = UNMutableNotificationContent()
        content.title = L10n.text("开始本次语音输入", "Start Voice Input")
        content.body = L10n.text("点此打开 YaH 并录音，然后返回原输入框。", "Tap to open YaH and record, then return to the original text field.")
        content.userInfo = ["requestedAt": Date().timeIntervalSince1970]
        try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        return true
    }

    static func recognizes(_ response: UNNotificationResponse) -> Bool {
        let request = response.notification.request
        guard request.identifier == identifier,
              response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let issued = request.content.userInfo["requestedAt"] as? TimeInterval else { return false }
        return (0..<60).contains(Date().timeIntervalSince1970 - issued)
    }
}

extension VoiceHandoff {
    static let stateNotification = "local.yah.voice.state"

    static func notifyStateChanged() {
        notify_post(stateNotification)
    }

    struct Standby: Codable {
        let id: UUID
        var expires: Date
        var updated = Date()
        var signal: String { "local.yah.voice.control." + id.uuidString }
    }

    private struct Start: Codable {
        let session: UUID
        let recording: UUID
        let issued: Date
    }

    private struct Failure: Codable {
        let id: UUID
        let message: String
        let expires: Date
    }

    static let startRequestLifetime: TimeInterval = 6

    static func standby() -> Standby? {
        guard let value = Store.read(Standby.self, .standby), value.expires > Date(),
              (0..<5).contains(Date().timeIntervalSince(value.updated)) else { return nil }
        return value
    }

    static func publishStandby(_ value: Standby, notify: Bool = false) throws {
        try Store.write(value, .standby)
        if notify {
            notifyStateChanged()
            Store.transition(.standbyPublished)
        }
    }

    static func finishStandby(_ session: Standby, startFailure: String? = nil) {
        let removed = (try? Store.withControlLock { () -> Bool in
            guard Store.read(Standby.self, .standby)?.id == session.id else { return false }
            if let startFailure, let id = pendingStart(in: session), failure(for: id) == nil {
                writeFailure(startFailure, for: id)
            }
            for artifact in [Store.Artifact.standby, .start, .end, .retry, .armed] {
                try? Store.remove(artifact)
            }
            return true
        }) ?? false
        if removed { notifyStateChanged() }
    }

    static func pendingStart(in session: Standby) -> UUID? {
        guard let item = Store.read(Start.self, .start), item.session == session.id,
              (0..<startRequestLifetime).contains(Date().timeIntervalSince(item.issued)) else { return nil }
        return item.recording
    }

    static func requestStart(in session: Standby) throws -> UUID {
        try Store.withControlLock {
            guard standby()?.id == session.id else { throw CocoaError(.userCancelled) }
            if let id = pendingStart(in: session) { return id }
            let id = UUID()
            try Store.write(Start(session: session.id, recording: id, issued: Date()), .start)
            notify_post(session.signal)
            Store.transition(.standbyStartRequested)
            return id
        }
    }

    static func clearStart(_ id: UUID) {
        try? Store.withControlLock {
            guard Store.read(Start.self, .start)?.recording == id else { return }
            try Store.remove(.start)
        }
    }

    struct Retry: Codable {
        let id: UUID
        let session: UUID
        let recording: UUID
        let issued: Date
    }

    static func requestRetry(in session: Standby, recording: UUID) throws {
        try Store.withControlLock {
            guard standby()?.id == session.id, recovery()?.recording == recording else { throw CocoaError(.userCancelled) }
            if let existing = pendingRetry(in: session), existing.recording == recording { return }
            if let failure = Store.read(Failure.self, .failure), failure.id == recording {
                try? Store.remove(.failure)
            }
            try Store.write(Retry(id: UUID(), session: session.id, recording: recording, issued: Date()), .retry)
            notify_post(session.signal)
            Store.transition(.standbyRetryRequested)
        }
    }

    static func pendingRetry(in session: Standby) -> Retry? {
        guard let item = Store.read(Retry.self, .retry), item.session == session.id,
              (0..<startRequestLifetime).contains(Date().timeIntervalSince(item.issued)) else { return nil }
        return item
    }

    static func acknowledgeRetry(_ request: Retry) {
        try? Store.withControlLock {
            if Store.read(Retry.self, .retry)?.id == request.id {
                try Store.remove(.retry)
            }
        }
    }

    static func requestStandbyEnd(_ session: Standby) throws {
        try Store.withControlLock {
            guard standby()?.id == session.id else { throw CocoaError(.userCancelled) }
            try Store.write(session.id, .end)
            notify_post(session.signal)
            Store.transition(.standbyEndRequested)
        }
    }

    static func hasRequestedEnd(_ session: Standby) -> Bool {
        Store.read(UUID.self, .end) == session.id
    }

    static func publishFailure(_ message: String, for id: UUID) {
        writeFailure(message, for: id)
        notifyStateChanged()
    }

    private static func writeFailure(_ message: String, for id: UUID) {
        if (try? Store.write(Failure(id: id, message: message, expires: Date().addingTimeInterval(30)), .failure)) != nil {
            Store.transition(.recordingFailurePublished, level: .warning)
        }
    }

    static func failure(for id: UUID) -> String? {
        guard let item = Store.read(Failure.self, .failure), item.id == id, item.expires > Date() else { return nil }
        return item.message
    }
}


extension VoiceHandoff {
    private struct ForegroundStart: Codable {
        let id: UUID
        let issued: Date
    }

    // Filled only by a microphone tap in the keyboard. It never wakes the app by itself.
    static func rememberForegroundStart() throws -> UUID {
        let request = ForegroundStart(id: UUID(), issued: Date())
        try Store.withControlLock { try Store.write(request, .foregroundStart) }
        return request.id
    }

    static func cancelForegroundStart(_ id: UUID) {
        try? Store.withControlLock {
            guard Store.read(ForegroundStart.self, .foregroundStart)?.id == id else { return }
            try Store.remove(.foregroundStart)
        }
    }

    @MainActor static func takeForegroundStart() -> UUID? {
        try? Store.withControlLock {
            guard let request = Store.read(ForegroundStart.self, .foregroundStart) else { return nil }
            try Store.remove(.foregroundStart)
            return (0..<15).contains(Date().timeIntervalSince(request.issued)) ? request.id : nil
        }
    }
}

extension VoiceHandoff {
    private struct StandbyLaunch: Codable {
        let id: UUID
        let issued: Date
    }

    struct ArmedStart: Codable, Equatable {
        let launchID: UUID
        let sessionID: UUID
        let readyAt: Date
        let expires: Date
    }

    static func rememberStandbyLaunch(id: UUID) throws {
        let request = StandbyLaunch(id: id, issued: Date())
        try Store.withControlLock { try Store.write(request, .standbyLaunch) }
    }

    static func cancelStandbyLaunch(_ id: UUID) {
        try? Store.withControlLock {
            guard Store.read(StandbyLaunch.self, .standbyLaunch)?.id == id else { return }
            try Store.remove(.standbyLaunch)
        }
    }

    @MainActor static func takeStandbyLaunch() -> UUID? {
        try? Store.withControlLock {
            guard let request = Store.read(StandbyLaunch.self, .standbyLaunch) else { return nil }
            try Store.remove(.standbyLaunch)
            return (0..<30).contains(Date().timeIntervalSince(request.issued)) ? request.id : nil
        }
    }

    static func publishArmedStart(launchID: UUID, sessionID: UUID, lifetime: TimeInterval = 60) throws {
        let now = Date()
        let item = ArmedStart(launchID: launchID, sessionID: sessionID, readyAt: now, expires: now.addingTimeInterval(lifetime))
        try Store.withControlLock { try Store.write(item, .armed) }
        notifyStateChanged()
        Store.transition(.standbyStartArmed)
    }

    static func pendingArmedStart(for session: Standby) -> ArmedStart? {
        guard let item = Store.read(ArmedStart.self, .armed),
              item.sessionID == session.id, item.expires > Date() else { return nil }
        return item
    }

    static func consumeArmedStart(_ launchID: UUID, in session: Standby) -> ArmedStart? {
        try? Store.withControlLock {
            guard let item = Store.read(ArmedStart.self, .armed),
                  item.launchID == launchID, item.sessionID == session.id, item.expires > Date() else { return nil }
            try Store.remove(.armed)
            Store.transition(.armedStartConsumed)
            return item
        }
    }

    static func clearArmedStart(sessionID: UUID? = nil) {
        try? Store.withControlLock {
            if let sessionID {
                guard Store.read(ArmedStart.self, .armed)?.sessionID == sessionID else { return }
            }
            try Store.remove(.armed)
        }
    }
}

extension VoiceHandoff {
    private enum Store {
        enum Artifact: String {
            case ticket = "keyboard-ticket"
            case transcript = "pending-transcript.json"
            case results = "voice-results"
            case recording = "voice-session.json"
            case recovery = "voice-recovery.json"
            case lock = "voice-control.lock"
            case standby = "voice-standby.json"
            case start = "voice-standby-start.json"
            case end = "voice-standby-end.json"
            case retry = "voice-standby-retry.json"
            case armed = "voice-standby-armed.json"
            case failure = "voice-failure.json"
            case foregroundStart = "voice-foreground-start.json"
            case standbyLaunch = "voice-standby-launch.json"
        }

        enum Operation: String {
            case locate, read, decode, encode, write, createDirectory, enumerate, metadata, remove, openLock, acquireLock
        }

        enum Reason: String {
            case containerUnavailable, invalidData, permissionDenied, outOfSpace, ioFailure
        }

        enum Event: String {
            case keyboardLinkAccepted = "keyboard link accepted"
            case transcriptPublished = "transcript published"
            case recoveryPublished = "recovery published"
            case recordingEnded = "recording ended"
            case standbyPublished = "standby published"
            case standbyStartRequested = "standby start requested"
            case standbyRetryRequested = "standby retry requested"
            case standbyEndRequested = "standby end requested"
            case recordingFailurePublished = "recording failure published"
            case standbyStartArmed = "standby start armed"
            case armedStartConsumed = "armed start consumed"
        }

        private struct FailureKey: Hashable {
            let artifact: Artifact
            let operation: Operation
            let reason: Reason
        }

        private final class FailureThrottle: @unchecked Sendable {
            private let lock = NSLock()
            private var lastReported: [FailureKey: TimeInterval] = [:]
            private var reportedMissingContainer = false

            func shouldReport(_ key: FailureKey) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if key.reason == .containerUnavailable {
                    guard !reportedMissingContainer else { return false }
                    reportedMissingContainer = true
                    return true
                }
                let now = ProcessInfo.processInfo.systemUptime
                if let previous = lastReported[key], now - previous < 30 { return false }
                lastReported[key] = now
                return true
            }
        }

        private static let failureThrottle = FailureThrottle()
        private static let systemLog = Logger(subsystem: "dev.d0zingcat.yah", category: "VoiceHandoff")

        static func report(_ artifact: Artifact, _ operation: Operation, _ reason: Reason) {
            let key = FailureKey(artifact: artifact, operation: operation, reason: reason)
            guard failureThrottle.shouldReport(key) else { return }
            let message = "\(operation.rawValue) \(artifact.rawValue): \(reason.rawValue)"
            if reason == .containerUnavailable {
                systemLog.info("\(message, privacy: .public)")
            } else {
                VoiceDebugLog.warning("Handoff", message)
            }
        }

        static func transition(_ event: Event, level: VoiceDebugLog.Level = .info) {
            VoiceDebugLog.record(level, "Handoff", event.rawValue)
        }

        private static func url(for artifact: Artifact, resultID: UUID? = nil) throws -> URL {
            guard let directory = voiceContainer() else {
                report(artifact, .locate, .containerUnavailable)
                throw CocoaError(.fileReadNoPermission)
            }
            let location = directory.appendingPathComponent(artifact.rawValue)
            if let resultID { return location.appendingPathComponent(resultID.uuidString) }
            return location
        }

        private static func perform<T>(_ operation: Operation, on artifact: Artifact, _ work: () throws -> T) throws -> T {
            do { return try work() }
            catch {
                let code = (error as? CocoaError)?.code
                let permitsMissing = operation == .read || operation == .remove || operation == .enumerate || operation == .metadata
                // A poll or cleanup can race the other process removing a file.
                if permitsMissing, code == .fileNoSuchFile || code == .fileReadNoSuchFile { throw error }
                let reason: Reason
                switch code {
                case .fileReadNoPermission, .fileWriteNoPermission:
                    reason = .permissionDenied
                case .fileWriteOutOfSpace:
                    reason = .outOfSpace
                default:
                    reason = .ioFailure
                }
                report(artifact, operation, reason)
                throw error
            }
        }

        static func readData(_ artifact: Artifact, resultID: UUID? = nil) -> Data? {
            guard let location = try? url(for: artifact, resultID: resultID) else { return nil }
            return try? perform(.read, on: artifact) { try Data(contentsOf: location) }
        }

        static func read<T: Decodable>(_ type: T.Type, _ artifact: Artifact, resultID: UUID? = nil) -> T? {
            guard let data = readData(artifact, resultID: resultID) else { return nil }
            do { return try JSONDecoder().decode(type, from: data) }
            catch {
                report(artifact, .decode, .invalidData)
                return nil
            }
        }

        static func encode<T: Encodable>(_ value: T, for artifact: Artifact) throws -> Data {
            do { return try JSONEncoder().encode(value) }
            catch {
                report(artifact, .encode, .invalidData)
                throw error
            }
        }

        private static func writeData(_ data: Data, at location: URL, for artifact: Artifact) throws {
            try perform(.write, on: artifact) {
                #if VOICE_HANDOFF_VALIDATION
                try data.write(to: location, options: .atomic)
                #else
                try data.write(to: location, options: [.atomic, .completeFileProtection])
                #endif
            }
        }

        static func writeData(_ data: Data, to artifact: Artifact) throws {
            try writeData(data, at: url(for: artifact), for: artifact)
        }

        static func write<T: Encodable>(_ value: T, _ artifact: Artifact) throws {
            try writeData(encode(value, for: artifact), to: artifact)
        }

        static func remove(_ artifact: Artifact) throws {
            let location = try url(for: artifact)
            try perform(.remove, on: artifact) { try FileManager.default.removeItem(at: location) }
        }

        static func writeResult(_ data: Data, for recording: UUID) throws {
            let folder = try url(for: .results)
            try perform(.createDirectory, on: .results) {
                #if VOICE_HANDOFF_VALIDATION
                let attributes: [FileAttributeKey: Any]? = nil
                #else
                let attributes: [FileAttributeKey: Any]? = [.protectionKey: FileProtectionType.complete]
                #endif
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: attributes)
            }
            try writeData(data, at: folder.appendingPathComponent(recording.uuidString), for: .results)
        }

        static func pruneResults() {
            let key = URLResourceKey.contentModificationDateKey
            guard let folder = try? url(for: .results),
                  let urls = try? perform(.enumerate, on: .results, {
                      try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [key])
                  }) else { return }
            let cutoff = Date().addingTimeInterval(-300)
            for url in urls {
                if let date = try? perform(.metadata, on: .results, {
                    try url.resourceValues(forKeys: [key]).contentModificationDate
                }), date <= cutoff {
                    try? perform(.remove, on: .results) { try FileManager.default.removeItem(at: url) }
                }
            }
        }

        static func withControlLock<T>(_ perform: () throws -> T) throws -> T {
            let lock = try url(for: .lock)
            let fd = open(lock.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
            guard fd >= 0 else {
                report(.lock, .openLock, .ioFailure)
                throw CocoaError(.fileWriteNoPermission)
            }
            defer { close(fd) }
            // A suspended peer can retain the control lock across extension suspension.
            let deadline = DispatchTime.now() + .milliseconds(100)
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let failure = errno
                guard failure == EWOULDBLOCK || failure == EINTR else {
                    report(.lock, .acquireLock, .ioFailure)
                    throw CocoaError(.fileWriteUnknown)
                }
                guard DispatchTime.now() < deadline else {
                    report(.lock, .acquireLock, .ioFailure)
                    throw CocoaError(.fileWriteUnknown)
                }
                usleep(100)
            }
            defer { flock(fd, LOCK_UN) }
            return try perform()
        }
    }
}

enum VoiceDebugLog {
    enum Level: Int, CaseIterable, Identifiable, Comparable {
        case debug = 0
        case info = 1
        case warning = 2
        case error = 3

        var id: Int { rawValue }

        var tag: String {
            switch self {
            case .debug: return "DEBUG"
            case .info: return "INFO"
            case .warning: return "WARN"
            case .error: return "ERROR"
            }
        }

        var displayName: String {
            switch self {
            case .debug: return L10n.text("Debug（全量）", "Debug (all events)")
            case .info: return L10n.text("Info（关键节点）", "Info (key events)")
            case .warning: return L10n.text("Warning（默认）", "Warning (default)")
            case .error: return L10n.text("Error（仅错误）", "Error (errors only)")
            }
        }

        static func < (lhs: Level, rhs: Level) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private static let levelKey = "voiceDebugLogLevel"
    private static let maxBytes = 65_536
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static var minimumLevel: Level {
        get {
            guard let defaults = UserDefaults(suiteName: voiceAppGroup),
                  defaults.object(forKey: levelKey) != nil,
                  let level = Level(rawValue: defaults.integer(forKey: levelKey)) else {
                return .warning
            }
            return level
        }
        set {
            UserDefaults(suiteName: voiceAppGroup)?.set(newValue.rawValue, forKey: levelKey)
        }
    }

    // Keep the lock file separate from the log because atomic writes replace the log inode.
    private static func withLogLock<T>(_ mode: Int32, _ work: (URL) -> T) -> T? {
        guard let directory = voiceContainer() else { return nil }
        let lockURL = directory.appendingPathComponent("voice-debug.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // A suspended process can retain the lock while the keyboard is active.
        let deadline = DispatchTime.now() + .milliseconds(25)
        while flock(fd, mode | LOCK_NB) != 0 {
            let failure = errno
            guard failure == EWOULDBLOCK || failure == EINTR else { return nil }
            usleep(100)
            guard DispatchTime.now() < deadline else { return nil }
        }
        defer { flock(fd, LOCK_UN) }
        return work(directory.appendingPathComponent("voice-debug.log"))
    }

    static func debug(_ source: String, _ message: String) { record(.debug, source, message) }
    static func info(_ source: String, _ message: String) { record(.info, source, message) }
    static func warning(_ source: String, _ message: String) { record(.warning, source, message) }
    static func error(_ source: String, _ message: String) { record(.error, source, message) }

    static func record(_ level: Level, _ source: String, _ message: String) {
        guard level >= minimumLevel else { return }
        withLogLock(LOCK_EX) { url in
            let line = "\(formatter.string(from: Date())) [\(level.tag)] [\(source)] \(message)\n"
            let data = Data(line.utf8)
            guard data.count <= maxBytes else { return }
            var combined = (try? Data(contentsOf: url)) ?? Data()
            combined.append(data)
            if combined.count > maxBytes {
                let tail = combined.suffix(maxBytes)
                if let newline = tail.dropLast().firstIndex(of: 0x0A) {
                    combined = Data(tail[tail.index(after: newline)...])
                } else {
                    combined = data
                }
            }
            try? combined.write(to: url, options: .atomic)
        }
    }

    static func read() -> String {
        withLogLock(LOCK_SH) { url in
            guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { return "" }
            return text
        } ?? ""
    }

    static func clear() {
        withLogLock(LOCK_EX) { url in
            try? FileManager.default.removeItem(at: url)
        }
    }
}
