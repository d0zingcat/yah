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
    case engineInputMute
    case recorderPause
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
        case .engineInputMute:
            "A: 引擎常开 + setInputMuted"
        case .recorderPause:
            "B: AVAudioRecorder.pause 复用"
        }
    }

    var displayName: String { title }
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

    private final class Segment {
        let id = UUID()
        let openedAt = mach_absolute_time()
        let limit: TimeInterval
        let url: URL
        let converter: AVAudioConverter
        let output: AVAudioFormat
        var file: AVAudioFile?
        var stopped = false
        var failed = false
        var frames: AVAudioFramePosition = 0
        var meter: StandbyLevelMeter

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

        func append(_ buffer: AVAudioPCMBuffer) throws {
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
                    meter.append(UnsafeBufferPointer(start: samples, count: Int(converted.frameLength)))
                }
            }
        }

        func finish() throws {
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
        }
    }

    private let lock = NSLock()
    private let input: AVAudioFormat
    private var limit: TimeInterval
    private var notifiedExpiry = false
    private var current: Segment?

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
        lock.lock()
        defer { lock.unlock() }
        guard current == nil, ProcessInfo.processInfo.systemUptime < limit else { throw VoiceRecorderError.recordingUnavailable }
        let segment = try Segment(input: input, maximum: maximum, url: url, settings: settings)
        current = segment
        return segment.id
    }

    func install(on node: AVAudioInputNode, report: @escaping @Sendable (Boundary) -> Void) {
        node.installTap(onBus: 0, bufferSize: 1024, format: nil) { [self] buffer, time in
            if let boundary = receive(buffer, at: time) { report(boundary) }
        }
    }

    func receive(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) -> Boundary? {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= limit {
            guard !notifiedExpiry else { return nil }
            notifiedExpiry = true
            return .expired
        }
        guard let current, !current.stopped else { return nil }
        if now >= current.limit {
            current.stopped = true
            return .segmentLimit(current.id)
        }
        // A hardware buffer delivered after the button tap can begin before it.
        guard time.isHostTimeValid, time.hostTime >= current.openedAt else { return nil }
        do { try current.append(buffer) }
        catch {
            current.stopped = true
            current.failed = true
            return .failed(current.id)
        }
        return nil
    }

    func takeLevels() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return current?.meter.takeLevels() ?? []
    }

    func matches(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return current?.id == id
    }

    func end(keeping: Bool) -> Result<URL, Error>? {
        lock.lock()
        defer { lock.unlock() }
        guard let segment = current else { return nil }
        current = nil
        do {
            guard keeping else { throw VoiceRecorderError.standbyEnded }
            guard !segment.failed else { throw VoiceRecorderError.recordingUnavailable }
            try segment.finish()
            return .success(segment.url)
        } catch {
            segment.file = nil
            try? FileManager.default.removeItem(at: segment.url)
            return .failure(error)
        }
    }
}

@MainActor
final class VoiceRecorder: NSObject {
    static let maximumDuration: TimeInterval = 5 * 60

    var didFinish: ((Result<URL, Error>) -> Void)?
    var didCancelFromKeyboard: (() -> Void)?

    private var keyboardSession: VoiceHandoff.Recording?
    private var stopToken: Int32?
    private var cancelToken: Int32?
    private var heartbeat: Timer?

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
        do { try VoiceHandoff.publishRecording(session) }
        catch { disconnectKeyboard(); throw error }
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, var current = self.keyboardSession else { return }
                current.updated = Date()
                try? VoiceHandoff.publishRecording(current)
            }
        }
    }

    var keyboardSessionID: UUID? { keyboardSession?.id }

    func markTranscribing() {
        keyboardSession?.transcribing = true
        if let session = keyboardSession { try? VoiceHandoff.publishRecording(session) }
    }

    func disconnectKeyboard() {
        if let token = stopToken { notify_cancel(token) }
        stopToken = nil
        if let token = cancelToken { notify_cancel(token) }
        cancelToken = nil
        heartbeat?.invalidate()
        heartbeat = nil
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
            try? VoiceHandoff.publishRecording(session)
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
    private var keepAlivePlayer: AVAudioPlayer?
    private var pipKeepAlive: PictureInPictureKeepAlive?
    private var standbyToken: UUID?
    private var activeStrategy: StandbyAudioStrategy = .engineInputMute
    private var standbyRecorderSegmentStart: UInt64 = 44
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

    /// 1-second 16kHz 16-bit mono silent WAV used solely to keep the background audio session alive
    /// without holding the hardware microphone input open while idle.
    private static let silentKeepAliveWAV: Data = {
        let sampleRate: UInt32 = 16_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let chunkSize = 36 + dataSize
        var data = Data(capacity: Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8))
        appendLE(channels * (bitsPerSample / 8))
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        // 1 LSB (-90 dBFS) alternating noise: completely inaudible, prevents iOS mediaserverd from optimizing away all-zero silence.
        var samples = Data(count: Int(dataSize))
        samples.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<ptr.count {
                ptr[i] = (i & 1) == 0 ? 1 : -1
            }
        }
        data.append(samples)
        return data
    }()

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

    private func ensureKeepAlivePlayer() throws {
        do {
            let player: AVAudioPlayer
            if let existing = keepAlivePlayer {
                player = existing
            } else {
                player = try AVAudioPlayer(data: Self.silentKeepAliveWAV)
                player.numberOfLoops = -1
                player.volume = 0.01
                player.prepareToPlay()
                keepAlivePlayer = player
            }
            if !player.isPlaying {
                guard player.play() else {
                    VoiceDebugLog.error("Recorder", "keepAlivePlayer.play() returned false")
                    throw VoiceRecorderError.recordingUnavailable
                }
            }
            VoiceDebugLog.debug("Recorder", "keepAlivePlayer playing=\(player.isPlaying) vol=\(player.volume)")
        } catch {
            VoiceDebugLog.error("Recorder", "ensureKeepAlivePlayer error: \(error)")
            throw VoiceRecorderError.recordingUnavailable
        }
    }

    private func pauseStandbyCaptureEngine() {
        if let engine, engine.isRunning {
            engine.pause()
        }
        let playing = keepAlivePlayer?.isPlaying ?? false
        if playing {
            VoiceDebugLog.info("Recorder", "pauseStandbyCaptureEngine done; keepAlive playing=true")
        } else {
            VoiceDebugLog.warning("Recorder", "pauseStandbyCaptureEngine done; keepAlive playing=false")
        }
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
        let playing = keepAlivePlayer?.isPlaying ?? false
        if playing {
            VoiceDebugLog.info("Recorder", "stopStandbyCaptureEngine done; keepAlive playing=true")
        } else {
            VoiceDebugLog.warning("Recorder", "stopStandbyCaptureEngine done; keepAlive playing=false")
        }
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
            if strategy != .engineAlwaysOn && strategy != .pictureInPicture {
                try ensureKeepAlivePlayer()
            }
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
            case .engineInputMute, .engineAlwaysOn:
                if #available(iOS 17.0, *) {
                    try? AVAudioApplication.shared.setInputMuted(false)
                }
                _ = try startStandbyEngine(remaining: duration)
                if strategy == .engineInputMute, #available(iOS 17.0, *) {
                    try? AVAudioApplication.shared.setInputMuted(true)
                }
                VoiceDebugLog.info("Recorder", "enableStandby ready (\(strategy.rawValue))")
            case .recorderPause:
                let backingURL = Self.newFile
                let audioRecorder = try AVAudioRecorder(url: backingURL, settings: Self.wavSettings)
                audioRecorder.delegate = self
                audioRecorder.isMeteringEnabled = true
                let prepared = audioRecorder.prepareToRecord()
                let started = audioRecorder.record()
                guard started else {
                    try? FileManager.default.removeItem(at: backingURL)
                    throw VoiceRecorderError.recordingUnavailable
                }
                recorder = audioRecorder
                standbyRecorderSegmentStart = 44
                VoiceDebugLog.info("Recorder", "enableStandby ready (recorderPause prepared=\(prepared) started=\(started))")
            }
        } catch {
            stopStandbyCaptureEngine()
            pipKeepAlive?.stop()
            pipKeepAlive = nil
            if let current = recorder {
                recorder = nil
                current.delegate = nil
                current.stop()
                try? FileManager.default.removeItem(at: current.url)
            }
            keepAlivePlayer?.stop()
            keepAlivePlayer = nil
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
        guard standbyToken != nil || capture != nil || engine != nil || keepAlivePlayer != nil || pipKeepAlive != nil || recorder != nil else { return }
        standbyToken = nil
        standbyDeadline = nil
        deadlineTimer?.invalidate()
        deadlineTimer = nil
        segmentTimer?.invalidate()
        segmentTimer = nil
        stopPreview()
        let result = capture?.end(keeping: keeping)
        var recorderResult: Result<URL, Error>?
        if let current = recorder {
            recorder = nil
            current.delegate = nil
            current.stop()
            if keeping {
                recorderResult = .success(current.url)
            } else {
                try? FileManager.default.removeItem(at: current.url)
                recorderResult = .failure(VoiceRecorderError.standbyEnded)
            }
        }
        if #available(iOS 17.0, *) {
            try? AVAudioApplication.shared.setInputMuted(false)
        }
        stopStandbyCaptureEngine()
        pipKeepAlive?.stop()
        pipKeepAlive = nil
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
        deactivateAudio()
        if let result { didFinish?(result) }
        else if let recorderResult { didFinish?(recorderResult) }
        standbyDidEnd?()
    }

    private func deactivateAudio() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private static func wrapPCMAsWAV(_ pcm: Data, to url: URL) throws {
        let sampleRate: UInt32 = 16_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize = UInt32(pcm.count)
        let chunkSize = 36 + dataSize
        var out = Data(capacity: 44 + pcm.count)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        out.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8))
        appendLE(channels * (bitsPerSample / 8))
        appendLE(bitsPerSample)
        out.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        out.append(pcm)
        try out.write(to: url, options: .atomic)
    }

    private func startStandbyCapture(url: URL) throws {
        guard let deadline = standbyDeadline, deadline > Date() else {
            endStandby(keeping: true)
            throw VoiceRecorderError.recordingUnavailable
        }
        switch activeStrategy {
        case .pictureInPicture:
            let remaining = max(1, deadline.timeIntervalSinceNow)
            let activeCapture = try startStandbyEngine(remaining: remaining)
            let id = try activeCapture.begin(url: url, settings: Self.wavSettings, maximum: Self.maximumDuration)
            startPreview()
            segmentTimer = Timer.scheduledTimer(withTimeInterval: Self.maximumDuration, repeats: false) { [weak self, weak activeCapture] _ in
                Task { @MainActor in
                    guard let self, let activeCapture, self.capture === activeCapture, activeCapture.matches(id) else { return }
                    self.stop()
                }
            }
        case .engineInputMute, .engineAlwaysOn:
            guard let capture, engine?.isRunning == true else {
                VoiceDebugLog.error("Recorder", "startStandbyCapture: engine not running")
                throw VoiceRecorderError.recordingUnavailable
            }
            if activeStrategy == .engineInputMute, #available(iOS 17.0, *) {
                do {
                    try AVAudioApplication.shared.setInputMuted(false)
                    VoiceDebugLog.info("Recorder", "setInputMuted(false) succeeded")
                } catch {
                    let ns = error as NSError
                    VoiceDebugLog.error("Recorder", "setInputMuted(false) failed: \(ns.domain) code=\(ns.code)")
                }
            }
            let id = try capture.begin(url: url, settings: Self.wavSettings, maximum: Self.maximumDuration)
            startPreview()
            segmentTimer = Timer.scheduledTimer(withTimeInterval: Self.maximumDuration, repeats: false) { [weak self, weak capture] _ in
                Task { @MainActor in
                    guard let self, let capture, self.capture === capture, capture.matches(id) else { return }
                    self.stop()
                }
            }
        case .recorderPause:
            guard let current = recorder else {
                VoiceDebugLog.error("Recorder", "startStandbyCapture(recorderPause): recorder is nil")
                throw VoiceRecorderError.recordingUnavailable
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: current.url.path)[.size] as? UInt64) ?? 44
            standbyRecorderSegmentStart = max(44, size)
            let resumed = current.isRecording || current.record()
            if resumed {
                VoiceDebugLog.info("Recorder", "recorderPause resumed=true offset=\(standbyRecorderSegmentStart)")
                startPreview()
            } else {
                VoiceDebugLog.error("Recorder", "recorderPause record() returned false")
                throw VoiceRecorderError.recordingUnavailable
            }
        }
    }

    func start() async throws {
        try Task.checkCancellation()
        let allowStandbyRecorder = standbyToken != nil && activeStrategy == .recorderPause
        guard (recorder == nil || allowStandbyRecorder), pendingStart == nil, pendingStandby == nil else {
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
        if standbyToken != nil, activeStrategy == .recorderPause, let current = recorder {
            current.pause()
            let handle = try? FileHandle(forReadingFrom: current.url)
            defer { try? handle?.close() }
            let size = (try? FileManager.default.attributesOfItem(atPath: current.url.path)[.size] as? UInt64) ?? 44
            let start = min(standbyRecorderSegmentStart, size)
            var pcm = Data()
            if size > start, let handle {
                try? handle.seek(toOffset: start)
                pcm = (try? handle.read(upToCount: Int(size - start))) ?? Data()
            }
            standbyRecorderSegmentStart = max(44, size)
            VoiceDebugLog.info("Recorder", "recorderPause paused; pcmBytes=\(pcm.count) keepAlive=\(keepAlivePlayer?.isPlaying ?? false)")
            guard !pcm.isEmpty else {
                didFinish?(.failure(VoiceRecorderError.noRecording))
                return
            }
            let outURL = Self.newFile
            do {
                try Self.wrapPCMAsWAV(pcm, to: outURL)
                didFinish?(.success(outURL))
            } catch {
                didFinish?(.failure(VoiceRecorderError.recordingUnavailable))
            }
            return
        }
        if let capture {
            let result = capture.end(keeping: true)
            if activeStrategy == .pictureInPicture {
                stopStandbyCaptureEngine()
            } else if activeStrategy == .engineInputMute, #available(iOS 17.0, *) {
                do {
                    try AVAudioApplication.shared.setInputMuted(true)
                    VoiceDebugLog.info("Recorder", "setInputMuted(true) succeeded; engineRunning=\(engine?.isRunning ?? false)")
                } catch {
                    let ns = error as NSError
                    VoiceDebugLog.error("Recorder", "setInputMuted(true) failed: \(ns.domain) code=\(ns.code)")
                }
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
        if standbyToken != nil, activeStrategy == .recorderPause, let current = recorder {
            current.pause()
            let size = (try? FileManager.default.attributesOfItem(atPath: current.url.path)[.size] as? UInt64) ?? 44
            standbyRecorderSegmentStart = max(44, size)
            VoiceDebugLog.info("Recorder", "recorderPause cancelled; keepAlive=\(keepAlivePlayer?.isPlaying ?? false)")
            return
        }
        if let capture {
            _ = capture.end(keeping: false)
            if activeStrategy == .pictureInPicture {
                stopStandbyCaptureEngine()
            } else if activeStrategy == .engineInputMute, #available(iOS 17.0, *) {
                try? AVAudioApplication.shared.setInputMuted(true)
                VoiceDebugLog.info("Recorder", "setInputMuted(true) on cancel")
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

        let container = UIView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        container.alpha = 0.01
        container.isOpaque = false
        container.backgroundColor = .clear
        container.isUserInteractionEnabled = false

        let layer = AVSampleBufferDisplayLayer()
        layer.frame = container.bounds
        layer.isOpaque = false
        layer.backgroundColor = UIColor.clear.cgColor
        layer.videoGravity = .resizeAspectFill
        container.layer.addSublayer(layer)
        window.addSubview(container)

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.requiresLinearPlayback = true
        let controlsSel = NSSelectorFromString(["setControls", "Style:"].joined())
        if controller.responds(to: controlsSel),
           let method = class_getInstanceMethod(type(of: controller), controlsSel) {
            typealias SetControlsIMP = @convention(c) (AnyObject, Selector, Int) -> Void
            let imp = unsafeBitCast(method_getImplementation(method), to: SetControlsIMP.self)
            imp(controller, controlsSel, 1)
        }

        hostView = container
        displayLayer = layer
        pipController = controller
        isActive = true

        enqueueBlankFrame()
        frameTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.enqueueBlankFrame() }
        }
        VoiceDebugLog.info("Recorder", "PiP keep-alive armed (autoStartFromInline=true)")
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
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }
        return sampleBuffer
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
