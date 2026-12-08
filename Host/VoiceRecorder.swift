import AVFAudio
import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import UIKit

private let previewSampleInterval: TimeInterval = 0.08

private func voiceLevel(decibels: Float) -> Float {
    guard decibels.isFinite else { return 0 }
    return min(1, max(0, (decibels + 56) / 50))
}

private struct StandbyLevelMeter {
    private let framesPerLevel: Int
    private var frameCount = 0
    private var powerSum: Double = 0
    private var levels: [Float] = []

    init(sampleRate: Double) {
        framesPerLevel = max(1, Int((sampleRate * previewSampleInterval).rounded()))
    }

    // Meter fixed audio windows even when a tap delivers several windows at once.
    mutating func append(_ samples: UnsafeBufferPointer<Float>) {
        for sample in samples {
            let amplitude = Double(sample)
            powerSum += amplitude * amplitude
            frameCount += 1
            if frameCount == framesPerLevel {
                let power = powerSum / Double(framesPerLevel)
                levels.append(power > 0 ? voiceLevel(decibels: Float(10 * log10(power))) : 0)
                if levels.count > 16 { levels.removeFirst() }
                powerSum = 0
                frameCount = 0
            }
        }
    }

    mutating func takeLevels() -> [Float] {
        defer { levels.removeAll(keepingCapacity: true) }
        return levels
    }
}

enum StandbyAudioStrategy: String, CaseIterable, Identifiable {
    case engineAlwaysOn
    case pictureInPicture

    static let defaultsKey = "voiceStandbyAudioStrategy"
    static let userSelectable: [StandbyAudioStrategy] = [.engineAlwaysOn, .pictureInPicture]

    static var current: StandbyAudioStrategy {
        get {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let value = StandbyAudioStrategy(rawValue: raw) else { return .engineAlwaysOn }
            return value
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .engineAlwaysOn:
            L10n.text("灵动岛模式（极速起录）", "Dynamic Island (Instant start)")
        case .pictureInPicture:
            L10n.text("画中画模式（待机不占麦克风）", "Picture in Picture (No mic in standby)")
        }
    }
}

enum VoiceRecorderError: LocalizedError {
    case permissionDenied
    case recordingUnavailable
    case noRecording
    case standbyEnded

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            L10n.text("请在系统设置中允许 YaH 使用麦克风。", "Allow YaH to use the microphone in Settings.")
        case .recordingUnavailable:
            L10n.text("麦克风暂时不可用。", "The microphone is temporarily unavailable.")
        case .noRecording:
            L10n.text("没有可转写的录音。", "There’s no recording to transcribe.")
        case .standbyEnded:
            L10n.text("连续听写已结束，本段录音已丢弃。", "Continuous dictation ended and this recording was discarded.")
        }
    }
}

// Only an explicit segment owns a file and a converter. The tap consumes no samples while idle.
private final class StandbyCapture: @unchecked Sendable {
    enum Boundary { case expired, segmentLimit(UUID), failed(UUID) }

    private final class Segment: @unchecked Sendable {
        let id = UUID()
        let openedAt = mach_absolute_time()
        let limit: TimeInterval
        let url: URL
        private let converter: AVAudioConverter
        private let output: AVAudioFormat
        private let cancelLock = NSLock()
        private let meterLock = NSLock()
        private var cancelled = false
        private var file: AVAudioFile?
        var stopped = false
        private var failed = false
        private var frames: AVAudioFramePosition = 0
        private var meter: StandbyLevelMeter

        init(input: AVAudioFormat, maximum: TimeInterval, url: URL, settings: [String: Any]) throws {
            guard let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: input, to: output) else { throw VoiceRecorderError.recordingUnavailable }
            self.url = url
            self.output = output
            self.converter = converter
            self.limit = ProcessInfo.processInfo.systemUptime + maximum
            self.file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            self.meter = StandbyLevelMeter(sampleRate: output.sampleRate)
        }

        var isCancelled: Bool {
            cancelLock.lock()
            defer { cancelLock.unlock() }
            return cancelled
        }

        func markCancelled() {
            cancelLock.lock()
            cancelled = true
            cancelLock.unlock()
        }

        func takeLevels() -> [Float] {
            meterLock.lock()
            defer { meterLock.unlock() }
            return meter.takeLevels()
        }

        /// Executes on `writerQueue` only.
        func write(_ buffer: AVAudioPCMBuffer) -> Bool {
            guard !isCancelled, !failed else { return true }
            do {
                try append(buffer)
                return true
            } catch {
                failed = true
                return false
            }
        }

        private func append(_ buffer: AVAudioPCMBuffer) throws {
            let needed = ceil(Double(buffer.frameLength) * output.sampleRate / buffer.format.sampleRate)
            guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(needed) + 256) else {
                throw VoiceRecorderError.recordingUnavailable
            }
            var used = false
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, state in
                if used { state.pointee = .noDataNow; return nil }
                used = true
                state.pointee = .haveData
                return buffer
            }
            guard status != .error && error == nil else { throw VoiceRecorderError.recordingUnavailable }
            if converted.frameLength > 0 {
                try file?.write(from: converted)
                frames += AVAudioFramePosition(converted.frameLength)
                if let samples = converted.floatChannelData?[0] {
                    meterLock.lock()
                    meter.append(UnsafeBufferPointer(start: samples, count: Int(converted.frameLength)))
                    meterLock.unlock()
                }
            }
        }

        /// Executes on `writerQueue` only.
        func finish(keeping: Bool) -> Result<URL, Error> {
            do {
                guard keeping else { throw VoiceRecorderError.standbyEnded }
                guard !failed else { throw VoiceRecorderError.recordingUnavailable }
                guard frames > 0, let tail = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 512) else {
                    throw VoiceRecorderError.noRecording
                }
                // Flush samples retained in the sample-rate converter before closing the file.
                while true {
                    tail.frameLength = 0
                    var error: NSError?
                    let status = converter.convert(to: tail, error: &error) { _, state in
                        state.pointee = .endOfStream
                        return nil
                    }
                    guard status != .error && error == nil else { throw VoiceRecorderError.recordingUnavailable }
                    if tail.frameLength > 0 { try file?.write(from: tail) }
                    if status == .endOfStream || tail.frameLength == 0 { break }
                }
                file = nil
                return .success(url)
            } catch {
                file = nil
                try? FileManager.default.removeItem(at: url)
                return .failure(error)
            }
        }
    }

    private let lock = NSLock()
    private let writerQueue = DispatchQueue(label: "local.yah.voice-recorder.writer", qos: .userInitiated)
    private let input: AVAudioFormat
    private var limit: TimeInterval
    private var notifiedExpiry = false
    private var current: Segment?
    private var reportBoundary: (@Sendable (Boundary) -> Void)?

    init(input: AVAudioFormat, duration: TimeInterval) {
        self.input = input
        self.limit = ProcessInfo.processInfo.systemUptime + duration
    }

    func extend(by duration: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        guard !notifiedExpiry, now < limit else { return false }
        limit = now + duration
        return true
    }

    func begin(url: URL, settings: [String: Any], maximum: TimeInterval) throws -> UUID {
        let segment = try Segment(input: input, maximum: maximum, url: url, settings: settings)
        lock.lock()
        defer { lock.unlock() }
        guard current == nil, ProcessInfo.processInfo.systemUptime < limit else {
            segment.markCancelled()
            writerQueue.async { _ = segment.finish(keeping: false) }
            throw VoiceRecorderError.recordingUnavailable
        }
        current = segment
        return segment.id
    }

    func install(on node: AVAudioInputNode, report: @escaping @Sendable (Boundary) -> Void) {
        reportBoundary = report
        node.installTap(onBus: 0, bufferSize: 1024, format: nil) { [self] buffer, time in
            if let boundary = receive(buffer, at: time) { report(boundary) }
        }
    }

    func receive(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) -> Boundary? {
        let segment: Segment
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        if now >= limit {
            let shouldNotify = !notifiedExpiry
            notifiedExpiry = true
            lock.unlock()
            return shouldNotify ? .expired : nil
        }
        guard let current, !current.stopped else {
            lock.unlock()
            return nil
        }
        if now >= current.limit {
            current.stopped = true
            let id = current.id
            lock.unlock()
            return .segmentLimit(id)
        }
        // A hardware buffer delivered after the button tap can begin before it.
        guard time.isHostTimeValid, time.hostTime >= current.openedAt else {
            lock.unlock()
            return nil
        }
        segment = current
        lock.unlock()

        guard let copy = Self.copyBuffer(buffer) else { return nil }
        writerQueue.async { [weak self] in
            guard !segment.isCancelled else { return }
            if !segment.write(copy) {
                self?.reportBoundary?(.failed(segment.id))
            }
        }
        return nil
    }

    private static func copyBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frameCount = source.frameLength
        guard frameCount > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: frameCount) else {
            return nil
        }
        copy.frameLength = frameCount
        let channelCount = Int(source.format.channelCount)
        if let src = source.floatChannelData, let dst = copy.floatChannelData {
            let byteCount = Int(frameCount) * MemoryLayout<Float>.size
            if source.format.isInterleaved {
                memcpy(dst[0], src[0], byteCount * channelCount)
            } else {
                for ch in 0..<channelCount {
                    memcpy(dst[ch], src[ch], byteCount)
                }
            }
            return copy
        }
        let srcList = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for index in 0..<min(srcList.count, dstList.count) {
            if let srcData = srcList[index].mData, let dstData = dstList[index].mData {
                let bytes = min(Int(srcList[index].mDataByteSize), Int(dstList[index].mDataByteSize))
                memcpy(dstData, srcData, bytes)
                dstList[index].mDataByteSize = UInt32(bytes)
            }
        }
        return copy
    }

    func takeLevels() -> [Float] {
        lock.lock()
        let segment = current
        lock.unlock()
        return segment?.takeLevels() ?? []
    }

    func matches(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return current?.id == id
    }

    func end(keeping: Bool) -> Result<URL, Error>? {
        lock.lock()
        guard let segment = current else {
            lock.unlock()
            return nil
        }
        current = nil
        segment.stopped = true
        if !keeping { segment.markCancelled() }
        lock.unlock()
        return writerQueue.sync {
            segment.finish(keeping: keeping)
        }
    }
}

@MainActor
final class VoiceRecorder: NSObject {
    static let maximumDuration: TimeInterval = 5 * 60

    var didFinish: ((Result<URL, Error>) -> Void)?
    var didCancelFromKeyboard: (() -> Void)?

    private static let keyboardPublishInterval: TimeInterval = 0.22

    private var keyboardSession: VoiceHandoff.Recording?
    private var stopToken: Int32?
    private var cancelToken: Int32?
    private var heartbeat: Timer?
    private var lastKeyboardPublishUptime: TimeInterval = 0

    private func publishKeyboardSession(_ session: VoiceHandoff.Recording) throws {
        try VoiceHandoff.publishRecording(session)
        lastKeyboardPublishUptime = ProcessInfo.processInfo.systemUptime
    }

    func connectKeyboard(id: UUID = UUID()) throws {
        if let existing = keyboardSession {
            guard existing.id == id else { throw VoiceRecorderError.recordingUnavailable }
            return
        }
        let session = VoiceHandoff.Recording(id: id, started: Date())
        var token: Int32 = 0
        guard notify_register_dispatch(session.stopSignal, &token, .main, { [weak self] _ in
            guard let self, self.keyboardSession?.id == session.id else { return }
            self.stop()
        }) == NOTIFY_STATUS_OK else { throw VoiceRecorderError.recordingUnavailable }
        var cToken: Int32 = 0
        guard notify_register_dispatch(session.cancelSignal, &cToken, .main, { [weak self] _ in
            guard let self, self.keyboardSession?.id == session.id else { return }
            if let handler = self.didCancelFromKeyboard { handler() }
            else { self.cancel() }
        }) == NOTIFY_STATUS_OK else {
            notify_cancel(token)
            throw VoiceRecorderError.recordingUnavailable
        }
        stopToken = token
        cancelToken = cToken
        keyboardSession = session
        do { try publishKeyboardSession(session) }
        catch { disconnectKeyboard(); throw error }
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, var current = self.keyboardSession else { return }
                current.updated = Date()
                try? self.publishKeyboardSession(current)
            }
        }
    }

    var keyboardSessionID: UUID? { keyboardSession?.id }

    func markTranscribing() {
        keyboardSession?.transcribing = true
        if let session = keyboardSession { try? publishKeyboardSession(session) }
    }

    func disconnectKeyboard() {
        if let token = stopToken { notify_cancel(token) }
        stopToken = nil
        if let token = cancelToken { notify_cancel(token) }
        cancelToken = nil
        heartbeat?.invalidate()
        heartbeat = nil
        lastKeyboardPublishUptime = 0
        if let session = keyboardSession { VoiceHandoff.endRecording(session.id) }
        keyboardSession = nil
    }

    private var recorder: AVAudioRecorder?

    private var previewConfiguration: ((String, [Float]) -> Void)?
    private var levelTask: Task<Void, Never>?
    private var previewDraft = ""
    private var previewLevels: [Float] = []
    private var previewID = UUID()

    func configurePreview(handler: @escaping (String, [Float]) -> Void) {
        previewConfiguration = handler
    }

    private func pushPreview() {
        previewConfiguration?(previewDraft, previewLevels)
        if var session = keyboardSession {
            session.updatePreview(text: previewDraft, levels: previewLevels)
            keyboardSession = session
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastKeyboardPublishUptime >= Self.keyboardPublishInterval {
                try? publishKeyboardSession(session)
            }
        }
    }

    private func startPreview() {
        stopPreview()
        let id = UUID()
        previewID = id
        previewDraft = ""
        previewLevels = []
        levelTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(previewSampleInterval))
                guard !Task.isCancelled, let self, self.previewID == id else { break }
                if let capture = self.capture {
                    let levels = capture.takeLevels()
                    guard !levels.isEmpty else { continue }
                    self.previewLevels.append(contentsOf: levels)
                } else if let recorder = self.recorder {
                    recorder.updateMeters()
                    self.previewLevels.append(voiceLevel(decibels: recorder.averagePower(forChannel: 0)))
                } else {
                    break
                }
                if self.previewLevels.count > 16 {
                    self.previewLevels.removeFirst(self.previewLevels.count - 16)
                }
                self.pushPreview()
            }
        }
    }

    private func stopPreview() {
        levelTask?.cancel()
        levelTask = nil
        previewDraft = ""
        previewLevels = []
    }

    private(set) var standbyDeadline: Date?
    var standbyDidEnd: (() -> Void)?
    private var engine: AVAudioEngine?
    private var capture: StandbyCapture?
    private var pipKeepAlive: PictureInPictureKeepAlive?
    private var standbyToken: UUID?
    private var activeStrategy: StandbyAudioStrategy = .engineAlwaysOn
    private var deadlineTimer: Timer?
    private var segmentTimer: Timer?
    private var configurationObserver: NSObjectProtocol?
    private var pendingStart: UUID?
    private var pendingStandby: UUID?

    private static var newFile: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("yah-voice-\(UUID().uuidString).wav")
    }

    private static let wavSettings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsFloatKey: false
    ]

    private func activateAudio(forStandby: Bool = false) throws {
        let session = AVAudioSession.sharedInstance()
        do {
            if forStandby {
                try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            } else {
                try session.setCategory(.record, mode: .measurement, options: [])
            }
            try session.setActive(true)
            let outs = session.currentRoute.outputs.map { "\($0.portType.rawValue)(\($0.portName))" }.joined(separator: ",")
            VoiceDebugLog.info("Recorder", "audio active standby=\(forStandby) outputs=[\(outs)] otherPlaying=\(session.isOtherAudioPlaying)")
        } catch { throw VoiceRecorderError.recordingUnavailable }
    }

    private func stopStandbyCaptureEngine() {
        if let observer = configurationObserver { NotificationCenter.default.removeObserver(observer) }
        configurationObserver = nil
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        self.engine = nil
        self.capture = nil
        VoiceDebugLog.info("Recorder", "stopStandbyCaptureEngine done")
    }

    private func startStandbyEngine(remaining: TimeInterval) throws -> StandbyCapture {
        let session = AVAudioSession.sharedInstance()
        guard session.isInputAvailable, !session.currentRoute.inputs.isEmpty,
              session.inputNumberOfChannels > 0, session.sampleRate.isFinite, session.sampleRate > 0 else {
            throw VoiceRecorderError.recordingUnavailable
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard hardware.sampleRate.isFinite, hardware.sampleRate > 0, hardware.channelCount > 0,
              format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
            throw VoiceRecorderError.recordingUnavailable
        }
        let capture = StandbyCapture(input: format, duration: remaining)
        capture.install(on: input) { [weak self, weak capture] boundary in
            Task { @MainActor in
                guard let self, let capture, self.capture === capture else { return }
                switch boundary {
                case .expired: self.endStandby(keeping: true)
                case .segmentLimit(let id): if capture.matches(id) { self.stop() }
                case .failed(let id): if capture.matches(id) { self.fail() }
                }
            }
        }
        do { try engine.start() }
        catch {
            let ns = error as NSError
            VoiceDebugLog.error("Recorder", "engine.start() failed: \(ns.domain) code=\(ns.code) \(ns.localizedDescription)")
            input.removeTap(onBus: 0)
            engine.reset()
            throw VoiceRecorderError.recordingUnavailable
        }
        VoiceDebugLog.info("Recorder", "engine.start() succeeded; sampleRate=\(format.sampleRate)")
        self.engine = engine
        self.capture = capture
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self, weak capture] _ in
            Task { @MainActor in
                guard let self, let capture, self.capture === capture else { return }
                self.disableStandby()
            }
        }
        return capture
    }

    func enableStandby(duration: TimeInterval = 10 * 60) async throws {
        if let deadline = standbyDeadline, deadline > Date() { return }
        guard recorder == nil, pendingStart == nil, pendingStandby == nil else { throw VoiceRecorderError.recordingUnavailable }
        if standbyToken != nil { endStandby(keeping: true) }
        let request = UUID()
        pendingStandby = request
        defer { if pendingStandby == request { pendingStandby = nil } }
        let granted = await requestPermission()
        try Task.checkCancellation()
        guard pendingStandby == request else { throw CancellationError() }
        guard granted else { throw VoiceRecorderError.permissionDenied }
        let strategy = StandbyAudioStrategy.current
        activeStrategy = strategy
        do {
            try activateAudio(forStandby: true)
            switch strategy {
            case .pictureInPicture:
                let pip = PictureInPictureKeepAlive()
                pip.onStopped = { [weak self] in
                    Task { @MainActor in
                        guard let self, self.pipKeepAlive === pip else { return }
                        self.endStandby(keeping: true)
                    }
                }
                pip.start()
                pipKeepAlive = pip
                VoiceDebugLog.info("Recorder", "enableStandby ready (pictureInPicture)")
            case .engineAlwaysOn:
                if #available(iOS 17.0, *) {
                    try? AVAudioApplication.shared.setInputMuted(false)
                }
                _ = try startStandbyEngine(remaining: duration)
                VoiceDebugLog.info("Recorder", "enableStandby ready (\(strategy.rawValue))")
            }
        } catch {
            stopStandbyCaptureEngine()
            pipKeepAlive?.stop()
            pipKeepAlive = nil
            deactivateAudio()
            throw error
        }
        let token = UUID()
        standbyToken = token
        standbyDeadline = Date().addingTimeInterval(duration)
        scheduleDeadlineTimer(for: token, duration: duration)
    }

    func disableStandby() {
        pendingStandby = nil
        endStandby(keeping: false)
    }

    func discardInterruptedCapture() {
        pendingStart = nil
        if standbyToken != nil {
            disableStandby()
        } else {
            pendingStandby = nil
            cancel()
        }
    }

    @discardableResult
    func extendStandby(duration: TimeInterval = 10 * 60) -> Date? {
        guard let token = standbyToken, let deadline = standbyDeadline, deadline > Date() else { return nil }
        _ = capture?.extend(by: duration)
        let next = Date().addingTimeInterval(duration)
        standbyDeadline = next
        scheduleDeadlineTimer(for: token, duration: duration)
        return next
    }

    private func scheduleDeadlineTimer(for token: UUID, duration: TimeInterval) {
        deadlineTimer?.invalidate()
        deadlineTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.standbyToken == token else { return }
                self.endStandby(keeping: true)
            }
        }
    }

    private func endStandby(keeping: Bool) {
        guard standbyToken != nil || capture != nil || engine != nil || pipKeepAlive != nil else { return }
        standbyToken = nil
        standbyDeadline = nil
        deadlineTimer?.invalidate()
        deadlineTimer = nil
        segmentTimer?.invalidate()
        segmentTimer = nil
        stopPreview()
        let result = capture?.end(keeping: keeping)
        if #available(iOS 17.0, *) {
            try? AVAudioApplication.shared.setInputMuted(false)
        }
        stopStandbyCaptureEngine()
        pipKeepAlive?.stop()
        pipKeepAlive = nil
        deactivateAudio()
        if let result { didFinish?(result) }
        standbyDidEnd?()
    }

    private func deactivateAudio() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func startStandbyCapture(url: URL) throws {
        guard let deadline = standbyDeadline, deadline > Date() else {
            endStandby(keeping: true)
            throw VoiceRecorderError.recordingUnavailable
        }
        let activeCapture: StandbyCapture
        switch activeStrategy {
        case .pictureInPicture:
            let remaining = max(1, deadline.timeIntervalSinceNow)
            activeCapture = try startStandbyEngine(remaining: remaining)
        case .engineAlwaysOn:
            guard let capture, engine?.isRunning == true else {
                VoiceDebugLog.error("Recorder", "startStandbyCapture: engine not running")
                throw VoiceRecorderError.recordingUnavailable
            }
            activeCapture = capture
        }
        let id = try activeCapture.begin(url: url, settings: Self.wavSettings, maximum: Self.maximumDuration)
        startPreview()
        segmentTimer = Timer.scheduledTimer(withTimeInterval: Self.maximumDuration, repeats: false) { [weak self, weak activeCapture] _ in
            Task { @MainActor in
                guard let self, let activeCapture, self.capture === activeCapture, activeCapture.matches(id) else { return }
                self.stop()
            }
        }
    }

    func start() async throws {
        try Task.checkCancellation()
        guard recorder == nil, pendingStart == nil, pendingStandby == nil else {
            throw VoiceRecorderError.recordingUnavailable
        }
        let url = Self.newFile
        if standbyToken != nil {
            do {
                try startStandbyCapture(url: url)
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
            return
        }
        let request = UUID()
        pendingStart = request
        defer { if pendingStart == request { pendingStart = nil } }
        let granted = await requestPermission()
        try Task.checkCancellation()
        guard pendingStart == request else { throw CancellationError() }
        guard granted else { throw VoiceRecorderError.permissionDenied }
        try activateAudio()
        do {
            let audioRecorder = try AVAudioRecorder(url: url, settings: Self.wavSettings)
            audioRecorder.delegate = self
            audioRecorder.isMeteringEnabled = true
            guard audioRecorder.record(forDuration: Self.maximumDuration) else {
                throw VoiceRecorderError.recordingUnavailable
            }
            recorder = audioRecorder
            startPreview()
        } catch {
            try? FileManager.default.removeItem(at: url)
            deactivateAudio()
            throw VoiceRecorderError.recordingUnavailable
        }
    }

    func stop() {
        stopPreview()
        segmentTimer?.invalidate()
        segmentTimer = nil
        if let capture {
            let result = capture.end(keeping: true)
            if activeStrategy == .pictureInPicture {
                stopStandbyCaptureEngine()
            }
            if let result { didFinish?(result) }
            return
        }
        guard let url = releaseRecording() else { return }
        didFinish?(.success(url))
    }

    func cancel() {
        stopPreview()
        pendingStart = nil
        segmentTimer?.invalidate()
        segmentTimer = nil
        if let capture {
            _ = capture.end(keeping: false)
            if activeStrategy == .pictureInPicture {
                stopStandbyCaptureEngine()
            }
            return
        }
        if let url = releaseRecording() { try? FileManager.default.removeItem(at: url) }
    }

    private func releaseRecording() -> URL? {
        guard let current = recorder else { return nil }
        recorder = nil
        current.delegate = nil
        current.stop()
        deactivateAudio()
        return current.url
    }

    private func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}

extension VoiceRecorder: @preconcurrency AVAudioRecorderDelegate {
    func audioRecorderDidFinishRecording(
        _ recorder: AVAudioRecorder,
        successfully flag: Bool
    ) {
        guard self.recorder === recorder else { return }
        if flag { stop() }
        else { fail() }
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        guard self.recorder === recorder else { return }
        fail()
    }

    func fail() {
        if standbyToken != nil || capture != nil || pendingStandby != nil { disableStandby(); return }
        guard recorder != nil else { return }
        cancel()
        didFinish?(.failure(VoiceRecorderError.recordingUnavailable))
    }
}

/// Keeps the host app alive in background during voice standby using an invisible
/// `AVSampleBufferDisplayLayer` + `AVPictureInPictureController` without holding the microphone open.
@MainActor
private final class PictureInPictureKeepAlive: NSObject,
    AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate {
    var onStopped: (() -> Void)?

    private static var markedAdapters = NSHashTable<AnyObject>.weakObjects()
    private static var markedPlaybackStates = NSHashTable<AnyObject>.weakObjects()
    private static var adapterHooksInstalled = false
    private static var updateStateHookedClasses = Set<String>()
    private static var contentTypeHookedClasses = Set<String>()

    private var hostView: UIView?
    private var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private var frameTimer: Timer?
    private var isActive = false

    func start() {
        guard !isActive, AVPictureInPictureController.isPictureInPictureSupported() else {
            VoiceDebugLog.warning("Recorder", "PiP not supported or already active")
            return
        }
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })?
            .windows.first(where: { $0.isKeyWindow }) ?? UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first?.windows.first else {
            VoiceDebugLog.warning("Recorder", "PiP start: no UIWindow available")
            return
        }

        Self.installAdapterClassHooksIfNeeded()

        let container = UIView(frame: CGRect(x: window.bounds.width - 369, y: -207, width: 369, height: 207))
        container.alpha = 1
        container.isOpaque = false
        container.backgroundColor = .clear
        container.isUserInteractionEnabled = false

        let layer = AVSampleBufferDisplayLayer()
        layer.frame = container.bounds
        layer.isOpaque = false
        layer.backgroundColor = UIColor.clear.cgColor
        layer.videoGravity = .resizeAspect
        layer.preventsDisplaySleepDuringVideoPlayback = false
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        ) == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1.0)
            layer.controlTimebase = timebase
        }
        container.layer.addSublayer(layer)
        window.insertSubview(container, at: 0)

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.requiresLinearPlayback = true
        Self.configureHiddenPresentation(for: controller)

        hostView = container
        displayLayer = layer
        pipController = controller
        isActive = true

        enqueueBlankFrame()
        frameTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.recoverIfFailed() }
        }
        VoiceDebugLog.info("Recorder", "PiP keep-alive armed (hidden presentation)")
    }

    private func recoverIfFailed() {
        guard let layer = displayLayer else { return }
        let failed: Bool
        if #available(iOS 17.0, *) {
            failed = layer.sampleBufferRenderer.status == .failed
        } else {
            failed = layer.status == .failed
        }
        if failed {
            enqueueBlankFrame()
        }
    }

    private static func objectIvar(named name: String, on object: AnyObject) -> AnyObject? {
        var cls: AnyClass? = type(of: object)
        while let current = cls, current != NSObject.self {
            if let ivar = class_getInstanceVariable(current, name) {
                let enc = ivar_getTypeEncoding(ivar).map { String(cString: $0) } ?? ""
                if enc.hasPrefix("@") {
                    return object_getIvar(object, ivar) as AnyObject?
                }
                return nil
            }
            cls = class_getSuperclass(current)
        }
        return nil
    }

    private static func installAdapterClassHooksIfNeeded() {
        guard !adapterHooksInstalled else { return }
        adapterHooksInstalled = true

        let adapterClsName = ["AVPictureInPicture", "PlatformAdapter"].joined()
        guard let adapterCls = NSClassFromString(adapterClsName) else { return }

        // 1. pictureInPictureProxyContentType: -> 6 for marked adapter
        let contentTypeSel = NSSelectorFromString(["pictureInPictureProxy", "ContentType:"].joined())
        if let method = class_getInstanceMethod(adapterCls, contentTypeSel) {
            typealias OrigIMP = @convention(c) (AnyObject, Selector, AnyObject?) -> Int64
            let orig = unsafeBitCast(method_getImplementation(method), to: OrigIMP.self)
            let block: @convention(block) (AnyObject, AnyObject?) -> Int64 = { obj, proxy in
                if Self.markedAdapters.contains(obj) { return 6 }
                return orig(obj, contentTypeSel, proxy)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        } else {
            let block: @convention(block) (AnyObject, AnyObject?) -> Int64 = { obj, _ in
                Self.markedAdapters.contains(obj) ? 6 : 4
            }
            class_addMethod(adapterCls, contentTypeSel, imp_implementationWithBlock(block), "q@:@")
        }

        // 2. _proxyControlsStyle -> 5 for marked adapter
        let controlsSel = NSSelectorFromString(["_proxy", "ControlsStyle"].joined())
        if let method = class_getInstanceMethod(adapterCls, controlsSel) {
            typealias OrigIMP = @convention(c) (AnyObject, Selector) -> Int64
            let orig = unsafeBitCast(method_getImplementation(method), to: OrigIMP.self)
            let block: @convention(block) (AnyObject) -> Int64 = { obj in
                if Self.markedAdapters.contains(obj) { return 5 }
                return orig(obj, controlsSel)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }

    private static func configureHiddenPresentation(for controller: AVPictureInPictureController) {
        let adapterKey = ["_platform", "Adapter"].joined()
        guard let adapter = objectIvar(named: adapterKey, on: controller) else {
            // Fallback: controlsStyle = 1
            let controlsSel = NSSelectorFromString(["setControls", "Style:"].joined())
            if controller.responds(to: controlsSel),
               let method = class_getInstanceMethod(type(of: controller), controlsSel) {
                typealias SetControlsIMP = @convention(c) (AnyObject, Selector, Int) -> Void
                unsafeBitCast(method_getImplementation(method), to: SetControlsIMP.self)(controller, controlsSel, 1)
            }
            return
        }

        markedAdapters.add(adapter)

        // Hook _updateProxyPlaybackState on adapter's runtime class
        let adapterClassName = NSStringFromClass(type(of: adapter))
        if !updateStateHookedClasses.contains(adapterClassName) {
            updateStateHookedClasses.insert(adapterClassName)
            let updateSel = NSSelectorFromString(["_updateProxy", "PlaybackState"].joined())
            if let method = class_getInstanceMethod(type(of: adapter), updateSel) {
                typealias OrigIMP = @convention(c) (AnyObject, Selector) -> Void
                let orig = unsafeBitCast(method_getImplementation(method), to: OrigIMP.self)
                let refreshSel = NSSelectorFromString(["_updatePlaybackState", "ContentTypeIfNeeded"].joined())
                let proxyKey = ["_pegasus", "Proxy"].joined()
                let block: @convention(block) (AnyObject) -> Void = { obj in
                    orig(obj, updateSel)
                    guard Self.markedAdapters.contains(obj),
                          let proxy = Self.objectIvar(named: proxyKey, on: obj) as? NSObject,
                          proxy.responds(to: refreshSel),
                          let m = class_getInstanceMethod(type(of: proxy), refreshSel) else { return }
                    typealias VoidIMP = @convention(c) (AnyObject, Selector) -> Void
                    unsafeBitCast(method_getImplementation(m), to: VoidIMP.self)(proxy, refreshSel)
                }
                method_setImplementation(method, imp_implementationWithBlock(block))
            }
        }

        // Resolve _pegasusProxy -> playbackState and force contentType = 6
        let proxyKey = ["_pegasus", "Proxy"].joined()
        if let proxy = objectIvar(named: proxyKey, on: adapter) as? NSObject {
            let stateObj: AnyObject? = objectIvar(named: ["_playback", "State"].joined(), on: proxy)
                ?? (proxy.responds(to: NSSelectorFromString("playbackState"))
                    ? proxy.perform(NSSelectorFromString("playbackState"))?.takeUnretainedValue()
                    : nil)
            if let state = stateObj {
                markedPlaybackStates.add(state)
                let stateClassName = NSStringFromClass(type(of: state))
                let setContentTypeSel = NSSelectorFromString(["setContent", "Type:"].joined())
                if !contentTypeHookedClasses.contains(stateClassName),
                   let method = class_getInstanceMethod(type(of: state), setContentTypeSel) {
                    contentTypeHookedClasses.insert(stateClassName)
                    typealias OrigIMP = @convention(c) (AnyObject, Selector, Int64) -> Void
                    let orig = unsafeBitCast(method_getImplementation(method), to: OrigIMP.self)
                    let block: @convention(block) (AnyObject, Int64) -> Void = { obj, value in
                        let effective: Int64 = Self.markedPlaybackStates.contains(obj) ? 6 : value
                        orig(obj, setContentTypeSel, effective)
                    }
                    method_setImplementation(method, imp_implementationWithBlock(block))
                }
                if let method = class_getInstanceMethod(type(of: state), setContentTypeSel) {
                    typealias SetIMP = @convention(c) (AnyObject, Selector, Int64) -> Void
                    unsafeBitCast(method_getImplementation(method), to: SetIMP.self)(state, setContentTypeSel, 6)
                }
            }
        }
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        frameTimer?.invalidate()
        frameTimer = nil
        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        pipController?.delegate = nil
        pipController = nil
        if #available(iOS 17.0, *) {
            displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            displayLayer?.flushAndRemoveImage()
        }
        displayLayer?.removeFromSuperlayer()
        displayLayer = nil
        hostView?.removeFromSuperview()
        hostView = nil
        VoiceDebugLog.info("Recorder", "PiP keep-alive stopped")
    }

    private func enqueueBlankFrame() {
        guard let layer = displayLayer else { return }
        guard let sample = Self.makeBlankSampleBuffer() else { return }
        if #available(iOS 17.0, *) {
            if layer.sampleBufferRenderer.status == .failed {
                layer.sampleBufferRenderer.flush()
            }
            layer.sampleBufferRenderer.enqueue(sample)
        } else {
            if layer.status == .failed {
                layer.flush()
            }
            layer.enqueue(sample)
        }
    }

    private static func makeBlankSampleBuffer() -> CMSampleBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let width = max(4 * Int(UIScreen.main.nativeBounds.width), 2432)
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, 1, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let buffer = pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, 0, CVPixelBufferGetDataSize(buffer))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        var formatDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &formatDesc) == noErr,
              let desc = formatDesc else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let readyBuffer = sampleBuffer else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(readyBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return readyBuffer
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            VoiceDebugLog.info("Recorder", "PiP didStart")
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            VoiceDebugLog.info("Recorder", "PiP didStop")
            if self.isActive {
                self.onStopped?()
            }
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            VoiceDebugLog.warning("Recorder", "PiP failedToStart: \(error.localizedDescription)")
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
