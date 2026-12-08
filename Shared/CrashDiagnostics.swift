import Darwin
import Foundation
#if os(iOS) && canImport(MetricKit)
import MetricKit
#endif

/// Represents a persisted crash, unexpected termination, or MetricKit diagnostic report.
struct CrashReport: Identifiable, Hashable {
    enum Kind: String, CaseIterable, Hashable {
        case exception
        case signal
        case dirtyExit = "dirty-exit"
        case metricKit = "metrickit"
        case unknown
    }

    let id: String
    let fileName: String
    let date: Date
    let process: String
    let kind: Kind
    let summary: String
    let content: String
}

/// Cross-process crash detection, jetsam/dirty-exit tracking, MetricKit persistence,
/// and diagnostic bundle export shared across Host, Keyboard, and Mac targets.
enum CrashDiagnostics {
    enum ProcessRole: String, CaseIterable, Codable {
        case host
        case keyboard
        case mac
    }

    private struct MarkerPayload: Codable {
        let process: String
        let timestamp: String
        let appVersion: String
        let appBuild: String
        let osVersion: String
        let pid: Int32
    }

    private final class SignalContext {
        var signalFilePath: UnsafeMutablePointer<CChar>?
        var markerFilePath: UnsafeMutablePointer<CChar>?
        var headerBytes: UnsafeMutablePointer<UInt8>?
        var headerLength: Int = 0
        var backtraceBuffer: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
        var epochBuffer: UnsafeMutablePointer<UInt8>?
        let backtraceCapacity: Int32 = 128
        let epochCapacity: Int = 32

        func reset(signalPath: String, markerPath: String, header: String) {
            releaseBuffers()
            signalFilePath = strdup(signalPath)
            markerFilePath = strdup(markerPath)
            let utf8 = Array(header.utf8)
            if !utf8.isEmpty {
                let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: utf8.count)
                ptr.initialize(from: utf8, count: utf8.count)
                headerBytes = ptr
                headerLength = utf8.count
            }
            let bt = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: Int(backtraceCapacity))
            bt.initialize(repeating: nil, count: Int(backtraceCapacity))
            backtraceBuffer = bt

            let ep = UnsafeMutablePointer<UInt8>.allocate(capacity: epochCapacity)
            ep.initialize(repeating: 0, count: epochCapacity)
            epochBuffer = ep
        }

        func releaseBuffers() {
            if let p = signalFilePath { free(p); signalFilePath = nil }
            if let p = markerFilePath { free(p); markerFilePath = nil }
            if let p = headerBytes { p.deallocate(); headerBytes = nil; headerLength = 0 }
            if let p = backtraceBuffer { p.deallocate(); backtraceBuffer = nil }
            if let p = epochBuffer { p.deallocate(); epochBuffer = nil }
        }
    }

    private static let appGroupIdentifier = "group.local.yah.voice"
    private static let maxReportFiles = 20
    private static let fatalSignals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP]
    private static let queue = DispatchQueue(label: "dev.d0zingcat.yah.crash-diagnostics")

    private static var customDirectory: URL?
    private static var installedProcess: ProcessRole?
    private static var handlersRegistered = false
    private static var previousExceptionHandler: (@convention(c) (NSException) -> Void)?
    private static let signalContext = SignalContext()

    #if os(iOS) && canImport(MetricKit)
    private static var metricKitStarted = false
    #endif

    // MARK: - Lifecycle & Installation

    /// Installs uncaught exception, async-signal-safe POSIX signal, and dirty-exit detection
    /// for the given process role. Idempotent within the same process.
    static func install(process: ProcessRole) {
        queue.sync {
            guard installedProcess == nil else {
                markActiveLocked(for: process)
                return
            }
            installedProcess = process

            let directory = ensureDiagnosticsDirectoryLocked()
            if let directory {
                detectDirtyExitLocked(in: directory, for: process)
                markActiveLocked(for: process)
                pruneReportsLocked(in: directory)
            }

            if !handlersRegistered {
                handlersRegistered = true
                previousExceptionHandler = NSGetUncaughtExceptionHandler()
                NSSetUncaughtExceptionHandler(uncaughtExceptionHandler)
            }

            if let directory {
                prepareSignalContextLocked(in: directory, for: process)
                installSignalHandlersLocked()
            }
        }
    }

    /// Marks the current process as actively running (updates `active-<process>.marker`).
    static func markActive() {
        queue.sync {
            guard let process = installedProcess else { return }
            markActiveLocked(for: process)
        }
    }

    /// Marks the current process as cleanly inactive/suspended by removing its active marker.
    static func markInactive() {
        queue.sync {
            guard let process = installedProcess,
                  let markerURL = markerURL(for: process) else { return }
            try? FileManager.default.removeItem(at: markerURL)
        }
    }

    /// Alias for `markInactive()` when terminating cleanly.
    static func markCleanExit() {
        markInactive()
    }

    /// Subscribes to MetricKit diagnostic payloads on iOS. Safe to call multiple times.
    static func startMetricKit() {
        #if os(iOS) && canImport(MetricKit)
        queue.sync {
            guard !metricKitStarted else { return }
            metricKitStarted = true
            MXMetricManager.shared.add(MetricKitReceiver.shared)
        }
        #endif
    }

    // MARK: - Reading, Clearing & Exporting Reports

    /// Returns stored crash and diagnostic reports sorted newest first.
    static func listReports() -> [CrashReport] {
        queue.sync {
            listReportsLocked()
        }
    }

    /// Deletes all persisted crash and MetricKit diagnostic report files while preserving active markers.
    static func clearReports() {
        queue.sync {
            guard let directory = diagnosticsDirectoryURL() else { return }
            let urls = reportFileURLsLocked(in: directory)
            for url in urls {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Produces a single human-readable diagnostic bundle containing metadata, stored crash reports,
    /// and recent `VoiceDebugLog` lines.
    static func exportDiagnosticBundle() -> String {
        let reports = listReports()
        let meta = currentMetadata()
        let nowString = iso8601String(Date())

        var sections: [String] = []
        sections.append("""
        === YaH Diagnostic Bundle ===
        GeneratedAt: \(nowString)
        ActiveProcess: \(queue.sync { installedProcess?.rawValue } ?? "unknown")
        BundleID: \(meta.bundleID)
        AppVersion: \(meta.appVersion) (\(meta.appBuild))
        OSVersion: \(meta.osVersion)
        Architecture: \(currentArchitecture())
        ReportCount: \(reports.count)
        """)

        if reports.isEmpty {
            sections.append("=== Crash & Diagnostic Reports ===\n(none)")
        } else {
            let summaryLines = reports.enumerated().map { index, report in
                "[\(index + 1)] \(iso8601String(report.date)) | \(report.process) | \(report.kind.rawValue) | \(report.fileName)\n    \(report.summary)"
            }.joined(separator: "\n")
            sections.append("=== Crash & Diagnostic Reports Summary ===\n\(summaryLines)")

            let fullReports = reports.map { report in
                let maxChars = 65_536
                let body: String
                if report.content.count > maxChars {
                    body = String(report.content.prefix(maxChars)) + "\n... [truncated]"
                } else {
                    body = report.content
                }
                return "--- Report: \(report.fileName) (\(report.kind.rawValue), \(report.process)) ---\n\(body)"
            }.joined(separator: "\n\n")
            sections.append("=== Full Report Contents ===\n\(fullReports)")
        }

        #if os(iOS)
        let logText = VoiceDebugLog.read().trimmingCharacters(in: .whitespacesAndNewlines)
        sections.append("=== VoiceDebugLog ===\n\(logText.isEmpty ? "(empty)" : logText)")
        #else
        sections.append("=== VoiceDebugLog ===\n(available on iOS Host & Keyboard targets)")
        #endif

        return sections.joined(separator: "\n\n")
    }

    // MARK: - Testing Helpers

    static func configureForTesting(directory: URL?) {
        queue.sync {
            customDirectory = directory
        }
    }

    static func resetForTesting() {
        queue.sync {
            installedProcess = nil
            signalContext.releaseBuffers()
        }
    }

    // MARK: - Directory & Marker Management

    private static func diagnosticsDirectoryURL() -> URL? {
        if let customDirectory {
            return customDirectory
        }
        #if os(iOS)
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            return groupURL.appendingPathComponent("Diagnostics", isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("YaH", isDirectory: true)
            .appendingPathComponent("Diagnostics", isDirectory: true)
    }

    private static func ensureDiagnosticsDirectoryLocked() -> URL? {
        guard let directory = diagnosticsDirectoryURL() else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        } catch {
            return nil
        }
    }

    private static func markerURL(for process: ProcessRole) -> URL? {
        diagnosticsDirectoryURL()?.appendingPathComponent("active-\(process.rawValue).marker")
    }

    private static func markActiveLocked(for process: ProcessRole) {
        guard let directory = ensureDiagnosticsDirectoryLocked() else { return }
        let markerURL = directory.appendingPathComponent("active-\(process.rawValue).marker")
        let meta = currentMetadata()
        let payload = MarkerPayload(
            process: process.rawValue,
            timestamp: iso8601String(Date()),
            appVersion: meta.appVersion,
            appBuild: meta.appBuild,
            osVersion: meta.osVersion,
            pid: getpid()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(payload) {
            try? data.write(to: markerURL, options: .atomic)
        }
    }

    private static func detectDirtyExitLocked(in directory: URL, for process: ProcessRole) {
        let markerURL = directory.appendingPathComponent("active-\(process.rawValue).marker")
        guard FileManager.default.fileExists(atPath: markerURL.path) else { return }

        let now = Date()
        let rawData = try? Data(contentsOf: markerURL)
        let previous = rawData.flatMap { try? JSONDecoder().decode(MarkerPayload.self, from: $0) }
        let modDate = (try? markerURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try? FileManager.default.removeItem(at: markerURL)

        let meta = currentMetadata()
        let startedAt = previous?.timestamp ?? modDate.map(iso8601String) ?? "unknown"
        let prevVersion = previous.map { "\($0.appVersion) (\($0.appBuild))" } ?? "unknown"
        let prevOS = previous?.osVersion ?? "unknown"
        let prevPID = previous.map { String($0.pid) } ?? "unknown"

        let hint: String
        switch process {
        case .keyboard:
            hint = "Possible unexpected termination (iOS jetsam/OOM, watchdog kill, or uncaught crash)."
        case .host:
            hint = "Possible unexpected termination (crash, watchdog kill, or iOS background termination while active)."
        case .mac:
            hint = "Possible unexpected termination (crash or forced kill without clean shutdown)."
        }

        var lines: [String] = [
            "Kind: dirty-exit",
            "Process: \(process.rawValue)",
            "DetectedAt: \(iso8601String(now))",
            "PreviousSessionStartedAt: \(startedAt)",
            "PreviousPID: \(prevPID)",
            "PreviousVersion: \(prevVersion)",
            "PreviousOSVersion: \(prevOS)",
            "CurrentVersion: \(meta.appVersion) (\(meta.appBuild))",
            "CurrentOSVersion: \(meta.osVersion)",
            "Summary: \(hint)"
        ]

        if let tail = readRecentLogTail(limitBytes: 4096) {
            lines.append("")
            lines.append("RecentLogTail:")
            lines.append(tail)
        }

        let fileName = "crash-\(fileTimestampString(now))-\(process.rawValue)-dirty-exit.txt"
        let reportURL = directory.appendingPathComponent(fileName)
        let content = lines.joined(separator: "\n") + "\n"
        try? Data(content.utf8).write(to: reportURL, options: .atomic)

        #if os(iOS)
        VoiceDebugLog.warning("CrashDiag", "Dirty exit detected for \(process.rawValue) (prevPID=\(prevPID), started=\(startedAt)); \(hint)")
        #endif
    }

    // MARK: - Uncaught Exception Handler

    private static let uncaughtExceptionHandler: @convention(c) (NSException) -> Void = { exception in
        recordException(exception)
        previousExceptionHandler?(exception)
    }

    private static func recordException(_ exception: NSException) {
        guard let process = installedProcess,
              let directory = diagnosticsDirectoryURL() else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let now = Date()
        let meta = currentMetadata()
        let reason = exception.reason ?? "(none)"
        let stack = exception.callStackSymbols.joined(separator: "\n")

        var lines: [String] = [
            "Kind: exception",
            "Process: \(process.rawValue)",
            "PID: \(getpid())",
            "Timestamp: \(iso8601String(now))",
            "BundleID: \(meta.bundleID)",
            "AppVersion: \(meta.appVersion) (\(meta.appBuild))",
            "OSVersion: \(meta.osVersion)",
            "ExceptionName: \(exception.name.rawValue)",
            "ExceptionReason: \(reason)",
            "",
            "CallStack:",
            stack
        ]

        if let tail = readRecentLogTail(limitBytes: 4096) {
            lines.append("")
            lines.append("RecentLogTail:")
            lines.append(tail)
        }

        let fileName = "crash-\(fileTimestampString(now))-\(process.rawValue)-exception.txt"
        let reportURL = directory.appendingPathComponent(fileName)
        let content = lines.joined(separator: "\n") + "\n"
        try? Data(content.utf8).write(to: reportURL, options: .atomic)

        // Remove active marker so the next launch does not emit a duplicate dirty-exit report.
        let markerURL = directory.appendingPathComponent("active-\(process.rawValue).marker")
        try? FileManager.default.removeItem(at: markerURL)

        // Uncaught Objective-C exceptions subsequently call abort() (SIGABRT).
        // Restore default signal handlers so we do not emit a redundant signal report.
        restoreDefaultSignalHandlers()
    }

    // MARK: - Async-Signal-Safe POSIX Signal Handler

    private static func prepareSignalContextLocked(in directory: URL, for process: ProcessRole) {
        let now = Date()
        let meta = currentMetadata()
        let pid = getpid()
        let signalFileName = "crash-\(fileTimestampString(now))-\(process.rawValue)-\(pid)-signal.txt"
        let signalPath = directory.appendingPathComponent(signalFileName).path
        let markerPath = directory.appendingPathComponent("active-\(process.rawValue).marker").path

        let header = """
        Kind: signal
        Process: \(process.rawValue)
        PID: \(pid)
        InstalledAt: \(iso8601String(now))
        BundleID: \(meta.bundleID)
        AppVersion: \(meta.appVersion) (\(meta.appBuild))
        OSVersion: \(meta.osVersion)

        """
        signalContext.reset(signalPath: signalPath, markerPath: markerPath, header: header)
    }

    private static func installSignalHandlersLocked() {
        var action = sigaction()
        action.__sigaction_u.__sa_handler = posixSignalHandler
        sigemptyset(&action.sa_mask)
        action.sa_flags = 0

        for sig in fatalSignals {
            sigaction(sig, &action, nil)
        }
    }

    private static func restoreDefaultSignalHandlers() {
        var defaultAction = sigaction()
        defaultAction.__sigaction_u.__sa_handler = SIG_DFL
        sigemptyset(&defaultAction.sa_mask)
        defaultAction.sa_flags = 0
        sigaction(SIGABRT, &defaultAction, nil)
        sigaction(SIGSEGV, &defaultAction, nil)
        sigaction(SIGBUS, &defaultAction, nil)
        sigaction(SIGILL, &defaultAction, nil)
        sigaction(SIGFPE, &defaultAction, nil)
        sigaction(SIGTRAP, &defaultAction, nil)
    }

    private static let posixSignalHandler: @convention(c) (Int32) -> Void = { sig in
        // Restore default handlers immediately so re-entrant faults go straight to the OS.
        restoreDefaultSignalHandlers()

        if let path = signalContext.signalFilePath {
            let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
            if fd >= 0 {
                if let header = signalContext.headerBytes, signalContext.headerLength > 0 {
                    _ = Darwin.write(fd, header, signalContext.headerLength)
                }
                writeLiteral(fd, "Signal: ")
                writeLiteral(fd, signalName(sig))
                writeLiteral(fd, "\nCrashEpochUTC: ")
                writeEpoch(fd, Darwin.time(nil), buffer: signalContext.epochBuffer, capacity: signalContext.epochCapacity)
                writeLiteral(fd, "\n\nBacktrace:\n")

                if let bt = signalContext.backtraceBuffer {
                    let count = Darwin.backtrace(bt, signalContext.backtraceCapacity)
                    if count > 0 {
                        Darwin.backtrace_symbols_fd(bt, count, fd)
                    }
                }
                _ = Darwin.close(fd)

                if let marker = signalContext.markerFilePath {
                    _ = Darwin.unlink(marker)
                }
            }
        }

        Darwin.raise(sig)
    }

    private static func writeLiteral(_ fd: Int32, _ text: StaticString) {
        text.withUTF8Buffer { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return }
            _ = Darwin.write(fd, base, buffer.count)
        }
    }

    private static func writeEpoch(_ fd: Int32, _ value: time_t, buffer: UnsafeMutablePointer<UInt8>?, capacity: Int) {
        guard let buffer, capacity >= 2 else { return }
        if value <= 0 {
            buffer[0] = 0x30 // '0'
            _ = Darwin.write(fd, buffer, 1)
            return
        }
        var remaining = Int(value)
        var index = capacity
        while remaining > 0 && index > 0 {
            index -= 1
            buffer[index] = UInt8(0x30 + (remaining % 10))
            remaining /= 10
        }
        _ = Darwin.write(fd, buffer.advanced(by: index), capacity - index)
    }

    private static func signalName(_ sig: Int32) -> StaticString {
        switch sig {
        case SIGABRT: return "SIGABRT (6)"
        case SIGSEGV: return "SIGSEGV (11)"
        case SIGBUS: return "SIGBUS (10)"
        case SIGILL: return "SIGILL (4)"
        case SIGFPE: return "SIGFPE (8)"
        case SIGTRAP: return "SIGTRAP (5)"
        default: return "SIGNAL"
        }
    }

    // MARK: - MetricKit Receiver

    #if os(iOS) && canImport(MetricKit)
    private final class MetricKitReceiver: NSObject, MXMetricManagerSubscriber {
        static let shared = MetricKitReceiver()

        func didReceive(_ payloads: [MXDiagnosticPayload]) {
            CrashDiagnostics.handleMetricKitPayloads(payloads)
        }
    }

    private static func handleMetricKitPayloads(_ payloads: [MXDiagnosticPayload]) {
        guard !payloads.isEmpty else { return }
        queue.sync {
            guard let directory = ensureDiagnosticsDirectoryLocked() else { return }
            for payload in payloads {
                let data = payload.jsonRepresentation()
                let stamp = fileTimestampString(payload.timeStampEnd)
                let shortID = UUID().uuidString.prefix(6)
                let fileName = "metrickit-\(stamp)-\(shortID).json"
                let url = directory.appendingPathComponent(fileName)
                try? data.write(to: url, options: .atomic)

                let summary = summarizeMetricKitJSON(data)
                VoiceDebugLog.warning("MetricKit", "\(fileName): \(summary)")
            }
            pruneReportsLocked(in: directory)
        }
    }
    #endif

    // MARK: - Report Listing & Pruning

    private static func reportFileURLsLocked(in directory: URL) -> [URL] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls.filter { url in
            let name = url.lastPathComponent
            guard !name.hasPrefix("active-"), !name.hasSuffix(".marker") else { return false }
            let ext = url.pathExtension.lowercased()
            return ext == "txt" || ext == "json"
        }
    }

    private static func pruneReportsLocked(in directory: URL) {
        let urls = reportFileURLsLocked(in: directory)
        guard urls.count > maxReportFiles else { return }
        let sorted = urls.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.lastPathComponent > rhs.lastPathComponent
        }
        for url in sorted.dropFirst(maxReportFiles) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func listReportsLocked() -> [CrashReport] {
        guard let directory = diagnosticsDirectoryURL() else { return [] }
        let urls = reportFileURLsLocked(in: directory)
        let reports: [CrashReport] = urls.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let content = String(data: data, encoding: .utf8) else {
                return nil
            }
            let fileName = url.lastPathComponent
            let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            return parseReport(fileName: fileName, content: content, data: data, fallbackDate: modDate)
        }
        return reports.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.fileName > rhs.fileName
        }
    }

    private static func parseReport(fileName: String, content: String, data: Data, fallbackDate: Date) -> CrashReport {
        let kind: CrashReport.Kind
        if fileName.hasPrefix("metrickit-") && fileName.hasSuffix(".json") {
            kind = .metricKit
        } else if fileName.hasSuffix("-exception.txt") {
            kind = .exception
        } else if fileName.hasSuffix("-signal.txt") {
            kind = .signal
        } else if fileName.hasSuffix("-dirty-exit.txt") {
            kind = .dirtyExit
        } else {
            kind = .unknown
        }

        if kind == .metricKit {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let date = object.flatMap(metricKitDate(from:)) ?? parseFilenameDate(fileName) ?? fallbackDate
            let summary = object.map(summarizeMetricKitObject) ?? "MetricKit diagnostic payload"
            let process = object.map(metricKitProcess(from:)) ?? ProcessRole.host.rawValue
            return CrashReport(
                id: fileName,
                fileName: fileName,
                date: date,
                process: process,
                kind: .metricKit,
                summary: summary,
                content: content
            )
        }

        let fields = parseHeaderFields(content)
        let process = fields["Process"] ?? inferProcessFromFilename(fileName)
        let date = parseReportDate(fields: fields, fileName: fileName, fallback: fallbackDate)
        let summary = buildTextSummary(kind: kind, fields: fields, process: process)

        return CrashReport(
            id: fileName,
            fileName: fileName,
            date: date,
            process: process,
            kind: kind,
            summary: summary,
            content: content
        )
    }

    private static func parseHeaderFields(_ content: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in content.split(separator: "\n", maxSplits: 30, omittingEmptySubsequences: false) {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty && result[key] == nil {
                result[key] = value
            }
        }
        return result
    }

    private static func inferProcessFromFilename(_ fileName: String) -> String {
        for role in ProcessRole.allCases where fileName.contains("-\(role.rawValue)-") {
            return role.rawValue
        }
        return "unknown"
    }

    private static func parseReportDate(fields: [String: String], fileName: String, fallback: Date) -> Date {
        if let epochStr = fields["CrashEpochUTC"], let epoch = TimeInterval(epochStr), epoch > 0 {
            return Date(timeIntervalSince1970: epoch)
        }
        for key in ["Timestamp", "DetectedAt", "InstalledAt"] {
            if let str = fields[key], let date = parseISO8601(str) {
                return date
            }
        }
        return parseFilenameDate(fileName) ?? fallback
    }

    private static func buildTextSummary(kind: CrashReport.Kind, fields: [String: String], process: String) -> String {
        switch kind {
        case .exception:
            let name = fields["ExceptionName"] ?? "NSException"
            let reason = fields["ExceptionReason"] ?? ""
            return reason.isEmpty ? name : "\(name): \(reason)"
        case .signal:
            let sig = fields["Signal"] ?? "Fatal signal"
            return "Signal \(sig) in \(process)"
        case .dirtyExit:
            return fields["Summary"] ?? "Unexpected termination (possible crash, watchdog, or jetsam/OOM)"
        case .metricKit:
            return "MetricKit diagnostic payload"
        case .unknown:
            return fields["Summary"] ?? "Diagnostic report"
        }
    }

    private static func summarizeMetricKitJSON(_ data: Data) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return "MetricKit diagnostic payload"
        }
        return summarizeMetricKitObject(object)
    }

    private static func summarizeMetricKitObject(_ object: [String: Any]) -> String {
        let buckets: [(key: String, label: String)] = [
            ("crashDiagnostics", "crash"),
            ("hangDiagnostics", "hang"),
            ("cpuExceptionDiagnostics", "cpu"),
            ("diskWriteExceptionDiagnostics", "diskWrite"),
            ("appLaunchDiagnostics", "launch")
        ]
        var parts: [String] = []
        for bucket in buckets {
            if let items = object[bucket.key] as? [Any], !items.isEmpty {
                parts.append("\(items.count) \(bucket.label)")
            }
        }
        return parts.isEmpty ? "MetricKit diagnostic payload" : "MetricKit: " + parts.joined(separator: ", ")
    }

    private static func metricKitDate(from object: [String: Any]) -> Date? {
        for key in ["timeStampEnd", "timeStampBegin"] {
            if let str = object[key] as? String, let date = parseISO8601(str) {
                return date
            }
        }
        return nil
    }

    private static func metricKitProcess(from object: [String: Any]) -> String {
        let meta = object["metaData"] as? [String: Any]
        if let bundle = meta?["bundleIdentifier"] as? String {
            if bundle.contains(".keyboard") { return ProcessRole.keyboard.rawValue }
            if bundle.contains(".inputmethod.") { return ProcessRole.mac.rawValue }
        }
        return ProcessRole.host.rawValue
    }

    // MARK: - Metadata & Formatting Helpers

    private struct AppMetadata {
        let bundleID: String
        let appVersion: String
        let appBuild: String
        let osVersion: String
    }

    private static func currentMetadata() -> AppMetadata {
        let info = Bundle.main.infoDictionary
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        let appVersion = (info?["CFBundleShortVersionString"] as? String) ?? "0"
        let appBuild = (info?["CFBundleVersion"] as? String) ?? "0"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        return AppMetadata(bundleID: bundleID, appVersion: appVersion, appBuild: appBuild, osVersion: osVersion)
    }

    private static func currentArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    private static let formatterLock = NSLock()
    private static let iso8601FractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let iso8601PlainFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    private static let fileTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter
    }()

    private static func readRecentLogTail(limitBytes: Int) -> String? {
        #if os(iOS)
        guard limitBytes > 0,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) else {
            return nil
        }
        let logURL = container.appendingPathComponent("voice-debug.log")
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return nil }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize > 0 else { return nil }
        let limit = UInt64(limitBytes)
        let truncated = fileSize > limit
        let offset = truncated ? fileSize - limit : 0
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.readToEnd(), !data.isEmpty else { return nil }
            var text = String(decoding: data, as: UTF8.self)
            if truncated, let newline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: newline)...])
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }

    private static func iso8601String(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return iso8601FractionalFormatter.string(from: date)
    }

    private static func parseISO8601(_ value: String) -> Date? {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return iso8601FractionalFormatter.date(from: value) ?? iso8601PlainFormatter.date(from: value)
    }

    private static func fileTimestampString(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return fileTimestampFormatter.string(from: date)
    }

    private static func parseFilenameDate(_ fileName: String) -> Date? {
        let parts = fileName.split(separator: "-")
        guard parts.count >= 4 else { return nil }
        let candidate = "\(parts[1])-\(parts[2])-\(parts[3])"
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return fileTimestampFormatter.date(from: candidate)
    }
}
