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
        identifier == "dev.d0zingcat.yah" || identifier.hasPrefix("dev.d0zingcat.yah.") || identifier.hasPrefix("local.yah.")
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

    static func issueKeyboardTicket() throws { try Store.writeData(Data(UUID().uuidString.utf8), to: .ticket) }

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
        Store.readValid(Self.self, .transcript) { $0.expires > Date() }
    }

    static func pending(for recording: UUID) -> VoiceHandoff? {
        Store.readValid(Self.self, .results, resultID: recording) { $0.recordingID == recording && $0.expires > Date() }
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
        Store.readValid(Recording.self, .recording) { (0..<5).contains(Date().timeIntervalSince($0.updated)) }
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
        Store.readValid(Recovery.self, .recovery) { $0.expires > Date() }
    }

    static func clearRecovery(_ id: UUID) {
        removeIfMatching(Recovery.self, at: .recovery, locked: false) { $0.recording == id }
    }

    static func endRecording(_ id: UUID) {
        if removeIfMatching(Recording.self, at: .recording, locked: false, where: { $0.id == id }) {
            notifyStateChanged()
            Store.transition(.recordingEnded)
        }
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
    static func notifyStateChanged() { notify_post(stateNotification) }

    struct Standby: Codable {
        let id: UUID
        var expires: Date
        var updated = Date()
        var signal: String { "local.yah.voice.control." + id.uuidString }
    }

    private struct Start: Codable { let session, recording: UUID; let issued: Date }
    private struct Failure: Codable { let id: UUID; let message: String; let expires: Date }

    static let startRequestLifetime: TimeInterval = 6

    static func standby() -> Standby? {
        Store.readValid(Standby.self, .standby) {
            $0.expires > Date() && (0..<5).contains(Date().timeIntervalSince($0.updated))
        }
    }

    static func publishStandby(_ value: Standby, notify: Bool = false) throws {
        try Store.write(value, .standby)
        if notify { notifyStateChanged(); Store.transition(.standbyPublished) }
    }

    static func finishStandby(_ session: Standby, startFailure: String? = nil) {
        let removed = (try? Store.withControlLock { () -> Bool in
            guard Store.read(Standby.self, .standby)?.id == session.id else { return false }
            if let startFailure, let id = pendingStart(in: session), failure(for: id) == nil {
                writeFailure(startFailure, for: id)
            }
            for artifact in [Store.Artifact.standby, .start, .end, .retry, .armed] { try? Store.remove(artifact) }
            return true
        }) ?? false
        if removed { notifyStateChanged() }
    }

    static func pendingStart(in session: Standby) -> UUID? {
        Store.readValid(Start.self, .start) {
            $0.session == session.id && (0..<startRequestLifetime).contains(Date().timeIntervalSince($0.issued))
        }?.recording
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

    static func clearStart(_ id: UUID) { removeIfMatching(Start.self, at: .start) { $0.recording == id } }

    struct Retry: Codable { let id, session, recording: UUID; let issued: Date }

    static func requestRetry(in session: Standby, recording: UUID) throws {
        try Store.withControlLock {
            guard standby()?.id == session.id, recovery()?.recording == recording else { throw CocoaError(.userCancelled) }
            if pendingRetry(in: session)?.recording == recording { return }
            if Store.read(Failure.self, .failure)?.id == recording { try? Store.remove(.failure) }
            try Store.write(Retry(id: UUID(), session: session.id, recording: recording, issued: Date()), .retry)
            notify_post(session.signal)
            Store.transition(.standbyRetryRequested)
        }
    }

    static func pendingRetry(in session: Standby) -> Retry? {
        Store.readValid(Retry.self, .retry) {
            $0.session == session.id && (0..<startRequestLifetime).contains(Date().timeIntervalSince($0.issued))
        }
    }

    static func acknowledgeRetry(_ request: Retry) { removeIfMatching(Retry.self, at: .retry) { $0.id == request.id } }

    static func requestStandbyEnd(_ session: Standby) throws {
        try Store.withControlLock {
            guard standby()?.id == session.id else { throw CocoaError(.userCancelled) }
            try Store.write(session.id, .end)
            notify_post(session.signal)
            Store.transition(.standbyEndRequested)
        }
    }

    static func hasRequestedEnd(_ session: Standby) -> Bool { Store.read(UUID.self, .end) == session.id }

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
        Store.readValid(Failure.self, .failure) { $0.id == id && $0.expires > Date() }?.message
    }
}

extension VoiceHandoff {
    private struct TimedRequest: Codable { let id: UUID; let issued: Date }
    struct ArmedStart: Codable, Equatable { let launchID, sessionID: UUID; let readyAt, expires: Date }

    @discardableResult
    private static func removeIfMatching<T: Decodable>(
        _ type: T.Type, at artifact: Store.Artifact, locked: Bool = true, where predicate: (T) -> Bool
    ) -> Bool {
        withoutActuallyEscaping(predicate) { predicate in
            let work = { () -> Bool in
                guard let existing = Store.read(type, artifact), predicate(existing) else { return false }
                return (try? Store.remove(artifact)) != nil
            }
            return locked ? ((try? Store.withControlLock(work)) ?? false) : work()
        }
    }

    private static func rememberRequest(id: UUID = UUID(), at artifact: Store.Artifact) throws -> UUID {
        let request = TimedRequest(id: id, issued: Date())
        try Store.withControlLock { try Store.write(request, artifact) }
        return request.id
    }

    private static func takeRequest(from artifact: Store.Artifact, lifetime: TimeInterval) -> UUID? {
        try? Store.withControlLock {
            guard let request = Store.read(TimedRequest.self, artifact) else { return nil }
            try Store.remove(artifact)
            return (0..<lifetime).contains(Date().timeIntervalSince(request.issued)) ? request.id : nil
        }
    }

    // Filled only by a microphone tap in the keyboard. It never wakes the app by itself.
    static func rememberForegroundStart() throws -> UUID { try rememberRequest(at: .foregroundStart) }
    static func cancelForegroundStart(_ id: UUID) { removeIfMatching(TimedRequest.self, at: .foregroundStart) { $0.id == id } }
    @MainActor static func takeForegroundStart() -> UUID? { takeRequest(from: .foregroundStart, lifetime: 15) }
    static func rememberStandbyLaunch(id: UUID) throws { _ = try rememberRequest(id: id, at: .standbyLaunch) }
    static func cancelStandbyLaunch(_ id: UUID) { removeIfMatching(TimedRequest.self, at: .standbyLaunch) { $0.id == id } }
    @MainActor static func takeStandbyLaunch() -> UUID? { takeRequest(from: .standbyLaunch, lifetime: 30) }

    static func publishArmedStart(launchID: UUID, sessionID: UUID, lifetime: TimeInterval = 60) throws {
        let now = Date()
        let item = ArmedStart(launchID: launchID, sessionID: sessionID, readyAt: now, expires: now.addingTimeInterval(lifetime))
        try Store.withControlLock { try Store.write(item, .armed) }
        notifyStateChanged()
        Store.transition(.standbyStartArmed)
    }

    static func pendingArmedStart(for session: Standby) -> ArmedStart? {
        Store.readValid(ArmedStart.self, .armed) { $0.sessionID == session.id && $0.expires > Date() }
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
        if let sessionID { removeIfMatching(ArmedStart.self, at: .armed) { $0.sessionID == sessionID } }
        else { try? Store.withControlLock { try Store.remove(.armed) } }
    }
}

private enum SharedFileLock {
    enum Outcome { case acquired(Int32), openFailed, lockFailed }

    static func acquire(path: String, mode: Int32, timeoutMs: Int) -> Outcome {
        let fd = open(path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return .openFailed }
        let deadline = DispatchTime.now() + .milliseconds(timeoutMs)
        while flock(fd, mode | LOCK_NB) != 0 {
            let failure = errno
            guard (failure == EWOULDBLOCK || failure == EINTR), DispatchTime.now() < deadline else {
                close(fd)
                return .lockFailed
            }
            usleep(100)
        }
        return .acquired(fd)
    }
}

extension VoiceHandoff {
    private enum Store {
        enum Artifact: String {
            case ticket = "keyboard-ticket", transcript = "pending-transcript.json", results = "voice-results"
            case recording = "voice-session.json", recovery = "voice-recovery.json", lock = "voice-control.lock"
            case standby = "voice-standby.json", start = "voice-standby-start.json", end = "voice-standby-end.json"
            case retry = "voice-standby-retry.json", armed = "voice-standby-armed.json", failure = "voice-failure.json"
            case foregroundStart = "voice-foreground-start.json", standbyLaunch = "voice-standby-launch.json"
        }

        enum Operation: String { case locate, read, decode, encode, write, createDirectory, enumerate, metadata, remove, openLock, acquireLock }
        enum Reason: String { case containerUnavailable, invalidData, permissionDenied, outOfSpace, ioFailure }
        enum Event: String {
            case keyboardLinkAccepted = "keyboard link accepted", transcriptPublished = "transcript published"
            case recoveryPublished = "recovery published", recordingEnded = "recording ended"
            case standbyPublished = "standby published", standbyStartRequested = "standby start requested"
            case standbyRetryRequested = "standby retry requested", standbyEndRequested = "standby end requested"
            case recordingFailurePublished = "recording failure published", standbyStartArmed = "standby start armed"
            case armedStartConsumed = "armed start consumed"
        }

        private struct FailureKey: Hashable { let artifact: Artifact; let operation: Operation; let reason: Reason }

        private final class FailureThrottle: @unchecked Sendable {
            private let lock = NSLock()
            private var lastReported: [FailureKey: TimeInterval] = [:]
            private var reportedMissingContainer = false

            func shouldReport(_ key: FailureKey) -> Bool {
                lock.withLock {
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
        }

        private struct FileStamp: Equatable {
            let ino: ino_t; let mtimeSec, mtimeNsec: Int; let size: off_t
            init(_ st: stat) { ino = st.st_ino; mtimeSec = st.st_mtimespec.tv_sec; mtimeNsec = st.st_mtimespec.tv_nsec; size = st.st_size }
        }

        private struct CacheEntry { let stamp: FileStamp; let typeID: ObjectIdentifier; let value: Any? }

        private static let failureThrottle = FailureThrottle()
        private static let systemLog = Logger(subsystem: "dev.d0zingcat.yah", category: "VoiceHandoff")
        private static let coderLock = NSLock(), decoder = JSONDecoder(), encoder = JSONEncoder()
        private static let cacheLock = NSLock()
        private static var readCache: [String: CacheEntry] = [:]
        private static let maxCacheEntries = 64

        private static func invalidateCache(at path: String) { cacheLock.withLock { _ = readCache.removeValue(forKey: path) } }

        static func report(_ artifact: Artifact, _ operation: Operation, _ reason: Reason) {
            guard failureThrottle.shouldReport(FailureKey(artifact: artifact, operation: operation, reason: reason)) else { return }
            let message = "\(operation.rawValue) \(artifact.rawValue): \(reason.rawValue)"
            if reason == .containerUnavailable { systemLog.info("\(message, privacy: .public)") }
            else { VoiceDebugLog.warning("Handoff", message) }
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
            return resultID.map { location.appendingPathComponent($0.uuidString) } ?? location
        }

        private static func perform<T>(_ operation: Operation, on artifact: Artifact, _ work: () throws -> T) throws -> T {
            do { return try work() }
            catch {
                let code = (error as? CocoaError)?.code
                let permitsMissing = [.read, .remove, .enumerate, .metadata].contains(operation)
                // A poll or cleanup can race the other process removing a file.
                if permitsMissing, code == .fileNoSuchFile || code == .fileReadNoSuchFile { throw error }
                let reason: Reason
                switch code {
                case .fileReadNoPermission, .fileWriteNoPermission: reason = .permissionDenied
                case .fileWriteOutOfSpace: reason = .outOfSpace
                default: reason = .ioFailure
                }
                report(artifact, operation, reason)
                throw error
            }
        }

        static func readData(_ artifact: Artifact, resultID: UUID? = nil) -> Data? {
            guard let location = try? url(for: artifact, resultID: resultID) else { return nil }
            return try? perform(.read, on: artifact) { try Data(contentsOf: location) }
        }

        static func readValid<T: Decodable>(_ type: T.Type, _ artifact: Artifact, resultID: UUID? = nil,
                                            where predicate: (T) -> Bool) -> T? {
            guard let item = read(type, artifact, resultID: resultID), predicate(item) else { return nil }
            return item
        }

        static func read<T: Decodable>(_ type: T.Type, _ artifact: Artifact, resultID: UUID? = nil) -> T? {
            guard let location = try? url(for: artifact, resultID: resultID) else { return nil }
            let path = location.path, typeID = ObjectIdentifier(type)
            var st = stat()
            let stamp: FileStamp?
            if lstat(path, &st) == 0 {
                let current = FileStamp(st)
                if let hit = cacheLock.withLock({ () -> T?? in
                    guard let cached = readCache[path], cached.stamp == current, cached.typeID == typeID else { return nil }
                    return .some(cached.value as? T)
                }) {
                    return hit
                }
                stamp = current
            } else {
                invalidateCache(at: path)
                if errno == ENOENT { return nil }
                stamp = nil
            }

            guard let data = try? perform(.read, on: artifact, { try Data(contentsOf: location) }) else {
                invalidateCache(at: path)
                return nil
            }
            let decoded: T?
            do {
                decoded = try coderLock.withLock { try decoder.decode(type, from: data) }
            } catch {
                report(artifact, .decode, .invalidData)
                decoded = nil
            }
            if let stamp {
                cacheLock.withLock {
                    if readCache.count >= maxCacheEntries { readCache.removeAll(keepingCapacity: true) }
                    readCache[path] = CacheEntry(stamp: stamp, typeID: typeID, value: decoded)
                }
            }
            return decoded
        }

        static func encode<T: Encodable>(_ value: T, for artifact: Artifact) throws -> Data {
            do { return try coderLock.withLock { try encoder.encode(value) } }
            catch { report(artifact, .encode, .invalidData); throw error }
        }

        private static func writeData(_ data: Data, at location: URL, for artifact: Artifact) throws {
            invalidateCache(at: location.path)
            try perform(.write, on: artifact) {
                #if VOICE_HANDOFF_VALIDATION
                try data.write(to: location, options: .atomic)
                #else
                try data.write(to: location, options: [.atomic, .completeFileProtection])
                #endif
            }
        }

        static func writeData(_ data: Data, to artifact: Artifact) throws { try writeData(data, at: url(for: artifact), for: artifact) }
        static func write<T: Encodable>(_ value: T, _ artifact: Artifact) throws { try writeData(encode(value, for: artifact), to: artifact) }

        static func remove(_ artifact: Artifact) throws {
            let location = try url(for: artifact)
            invalidateCache(at: location.path)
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
            switch SharedFileLock.acquire(path: lock.path, mode: LOCK_EX, timeoutMs: 100) {
            case .openFailed:
                report(.lock, .openLock, .ioFailure)
                throw CocoaError(.fileWriteNoPermission)
            case .lockFailed:
                report(.lock, .acquireLock, .ioFailure)
                throw CocoaError(.fileWriteUnknown)
            case .acquired(let fd):
                defer { flock(fd, LOCK_UN); close(fd) }
                return try perform()
            }
        }
    }
}

enum VoiceDebugLog {
    enum Level: Int, CaseIterable, Identifiable, Comparable {
        case debug = 0, info = 1, warning = 2, error = 3
        var id: Int { rawValue }
        var tag: String { ["DEBUG", "INFO", "WARN", "ERROR"][rawValue] }
        var displayName: String {
            switch self {
            case .debug: return L10n.text("Debug（全量）", "Debug (all events)")
            case .info: return L10n.text("Info（关键节点）", "Info (key events)")
            case .warning: return L10n.text("Warning（默认）", "Warning (default)")
            case .error: return L10n.text("Error（仅错误）", "Error (errors only)")
            }
        }
        static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private static let levelKey = "voiceDebugLogLevel", maxBytes = 65_536
    #if os(iOS)
    private static let sharedDefaults = L10n.sharedDefaults
    #else
    private static let sharedDefaults = UserDefaults(suiteName: voiceAppGroup)
    #endif
    private static let logQueue = DispatchQueue(label: "local.yah.voice-debug-log", qos: .utility)
    private static let levelLock = NSLock()
    private static var cachedMinimumLevel: Level?
    private static let levelObserverInstalled: Void = {
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: sharedDefaults, queue: nil) { _ in
            levelLock.withLock { cachedMinimumLevel = nil }
        }
    }()
    private static let exitFlushRegistered: Void = { atexit { VoiceDebugLog.flush() } }()
    private static let formatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()

    static var minimumLevel: Level {
        get {
            _ = levelObserverInstalled
            if let cached = levelLock.withLock({ cachedMinimumLevel }) { return cached }
            let resolved = sharedDefaults.flatMap {
                $0.object(forKey: levelKey) != nil ? Level(rawValue: $0.integer(forKey: levelKey)) : nil
            } ?? .warning
            return levelLock.withLock { cachedMinimumLevel = resolved; return resolved }
        }
        set {
            _ = levelObserverInstalled
            sharedDefaults?.set(newValue.rawValue, forKey: levelKey)
            levelLock.withLock { cachedMinimumLevel = newValue }
        }
    }

    // Keep the lock file separate from the log because atomic writes replace the log inode.
    private static func withLogLock<T>(_ mode: Int32, _ work: (URL) -> T) -> T? {
        guard let directory = voiceContainer() else { return nil }
        // A suspended process can retain the lock while the keyboard is active.
        guard case .acquired(let fd) = SharedFileLock.acquire(
            path: directory.appendingPathComponent("voice-debug.lock").path, mode: mode, timeoutMs: 25
        ) else { return nil }
        defer { flock(fd, LOCK_UN); close(fd) }
        return work(directory.appendingPathComponent("voice-debug.log"))
    }

    static func debug(_ source: String, _ message: String) { record(.debug, source, message) }
    static func info(_ source: String, _ message: String) { record(.info, source, message) }
    static func warning(_ source: String, _ message: String) { record(.warning, source, message) }
    static func error(_ source: String, _ message: String) { record(.error, source, message) }
    static func flush() { logQueue.sync {} }

    static func record(_ level: Level, _ source: String, _ message: String) {
        guard level >= minimumLevel else { return }
        _ = exitFlushRegistered
        let timestamp = Date()
        logQueue.async {
            withLogLock(LOCK_EX) { url in
                let data = Data("\(formatter.string(from: timestamp)) [\(level.tag)] [\(source)] \(message)\n".utf8)
                guard data.count <= maxBytes else { return }
                var combined = (try? Data(contentsOf: url)) ?? Data()
                combined.append(data)
                if combined.count > maxBytes {
                    let tail = combined.suffix(maxBytes)
                    combined = tail.dropLast().firstIndex(of: 0x0A).map { Data(tail[tail.index(after: $0)...]) } ?? data
                }
                try? combined.write(to: url, options: .atomic)
            }
        }
    }

    static func read() -> String {
        logQueue.sync {
            withLogLock(LOCK_SH) { url in
                (try? Data(contentsOf: url)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            } ?? ""
        }
    }

    static func clear() {
        logQueue.sync { withLogLock(LOCK_EX) { try? FileManager.default.removeItem(at: $0) } }
    }
}
