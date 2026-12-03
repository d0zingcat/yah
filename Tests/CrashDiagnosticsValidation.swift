import Foundation

@main
enum CrashDiagnosticsValidation {
    static func main() throws {
        let args = CommandLine.arguments
        if let dirIndex = args.firstIndex(of: "--dir"), dirIndex + 1 < args.count {
            let dir = URL(fileURLWithPath: args[dirIndex + 1], isDirectory: true)
            CrashDiagnostics.configureForTesting(directory: dir)
            if args.contains("--trigger-exception") {
                CrashDiagnostics.install(process: .host)
                NSException(name: NSExceptionName("TestCrashException"), reason: "intentional exception", userInfo: nil).raise()
                return
            }
            if args.contains("--trigger-signal") {
                CrashDiagnostics.install(process: .keyboard)
                raise(SIGABRT)
                return
            }
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yah-crash-diagnostics-validation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            CrashDiagnostics.resetForTesting()
            CrashDiagnostics.configureForTesting(directory: nil)
            try? FileManager.default.removeItem(at: dir)
        }

        CrashDiagnostics.configureForTesting(directory: dir)

        // 1. Clean initial install creates active marker and zero reports.
        CrashDiagnostics.install(process: .keyboard)
        let marker = dir.appendingPathComponent("active-keyboard.marker")
        expect(FileManager.default.fileExists(atPath: marker.path))
        expect(CrashDiagnostics.listReports().isEmpty)

        // 2. Idempotent re-install in same process does not emit false dirty-exit.
        CrashDiagnostics.install(process: .keyboard)
        expect(CrashDiagnostics.listReports().isEmpty)

        // 3. Clean exit removes marker; next launch sees no dirty exit.
        CrashDiagnostics.markCleanExit()
        expect(!FileManager.default.fileExists(atPath: marker.path))
        CrashDiagnostics.resetForTesting()
        CrashDiagnostics.install(process: .keyboard)
        expect(CrashDiagnostics.listReports().isEmpty)
        expect(FileManager.default.fileExists(atPath: marker.path))

        // 4. Simulated jetsam / unexpected termination (marker left behind).
        CrashDiagnostics.resetForTesting()
        CrashDiagnostics.install(process: .keyboard)
        let reportsAfterDirtyExit = CrashDiagnostics.listReports()
        expect(reportsAfterDirtyExit.count == 1)
        let dirty = reportsAfterDirtyExit[0]
        expect(dirty.kind == .dirtyExit)
        expect(dirty.process == "keyboard")
        expect(dirty.summary.contains("jetsam") || dirty.content.contains("jetsam"))
        expect(FileManager.default.fileExists(atPath: marker.path))

        // 5. Signal, exception, and MetricKit report parsing & newest-first ordering.
        let baseDate = Date()
        let exceptionURL = dir.appendingPathComponent("crash-20261203-100000-000-host-exception.txt")
        let exceptionBody = """
        Kind: exception
        Process: host
        PID: 42
        Timestamp: 2026-12-03T10:00:00.000Z
        BundleID: dev.d0zingcat.yah
        AppVersion: 1.0 (10)
        OSVersion: Version 18.0
        ExceptionName: NSInvalidArgumentException
        ExceptionReason: test boom

        CallStack:
        0   YaH   0x00000001 test + 0
        """
        try Data(exceptionBody.utf8).write(to: exceptionURL)

        let signalURL = dir.appendingPathComponent("crash-20261203-110000-000-mac-99-signal.txt")
        let signalBody = """
        Kind: signal
        Process: mac
        PID: 99
        InstalledAt: 2026-12-03T10:30:00.000Z
        Signal: SIGSEGV (11)
        CrashEpochUTC: \(Int(baseDate.addingTimeInterval(600).timeIntervalSince1970))

        Backtrace:
        0   YaHMac   0x00000001 crash + 0
        """
        try Data(signalBody.utf8).write(to: signalURL)

        let metricURL = dir.appendingPathComponent("metrickit-20261203-120000-000-ABC123.json")
        let metricJSON: [String: Any] = [
            "timeStampBegin": "2026-12-03T11:00:00Z",
            "timeStampEnd": "2026-12-03T12:00:00Z",
            "crashDiagnostics": [["version": "1.0"]],
            "hangDiagnostics": [["version": "1.0"], ["version": "1.0"]],
            "metaData": ["bundleIdentifier": "dev.d0zingcat.yah"]
        ]
        let metricData = try JSONSerialization.data(withJSONObject: metricJSON)
        try metricData.write(to: metricURL)

        let listed = CrashDiagnostics.listReports()
        expect(listed.count == 4)
        expect(listed.contains { $0.kind == .exception && $0.process == "host" && $0.summary.contains("NSInvalidArgumentException") })
        expect(listed.contains { $0.kind == .signal && $0.process == "mac" && $0.summary.contains("SIGSEGV") })
        expect(listed.contains { $0.kind == .metricKit && $0.summary.contains("1 crash") && $0.summary.contains("2 hang") })
        for index in 1..<listed.count {
            expect(listed[index - 1].date >= listed[index].date)
        }

        // 6. Export diagnostic bundle formatting.
        let bundle = CrashDiagnostics.exportDiagnosticBundle()
        expect(bundle.contains("=== YaH Diagnostic Bundle ==="))
        expect(bundle.contains("=== Crash & Diagnostic Reports Summary ==="))
        expect(bundle.contains("=== Full Report Contents ==="))
        expect(bundle.contains("NSInvalidArgumentException"))
        expect(bundle.contains("SIGSEGV (11)"))
        expect(bundle.contains("=== VoiceDebugLog ==="))

        // 7. Pruning caps report count at 20 while preserving active marker.
        for i in 0..<25 {
            let extraURL = dir.appendingPathComponent(String(format: "crash-20261201-%06d-000-host-exception.txt", i))
            let extra = "Kind: exception\nProcess: host\nTimestamp: 2026-12-01T00:00:\(String(format: "%02d", i % 60)).000Z\nExceptionName: Test\(i)\n"
            try Data(extra.utf8).write(to: extraURL)
            try FileManager.default.setAttributes(
                [.modificationDate: baseDate.addingTimeInterval(Double(-1000 + i))],
                ofItemAtPath: extraURL.path
            )
        }
        CrashDiagnostics.markCleanExit()
        CrashDiagnostics.resetForTesting()
        CrashDiagnostics.install(process: .host)
        expect(CrashDiagnostics.listReports().count == 20)
        expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("active-host.marker").path))

        // 8. Clear removes all reports while preserving active marker.
        CrashDiagnostics.clearReports()
        expect(CrashDiagnostics.listReports().isEmpty)
        expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("active-host.marker").path))

        // 9. End-to-end subprocess verification of NSException & POSIX signal handlers.
        let subDir = dir.appendingPathComponent("subprocess", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let executable = URL(fileURLWithPath: args[0])

        let excProcess = Process()
        excProcess.executableURL = executable
        excProcess.arguments = ["--dir", subDir.path, "--trigger-exception"]
        excProcess.standardError = Pipe()
        try excProcess.run()
        excProcess.waitUntilExit()
        expect(excProcess.terminationStatus != 0)
        expect(!FileManager.default.fileExists(atPath: subDir.appendingPathComponent("active-host.marker").path))

        let sigProcess = Process()
        sigProcess.executableURL = executable
        sigProcess.arguments = ["--dir", subDir.path, "--trigger-signal"]
        sigProcess.standardError = Pipe()
        try sigProcess.run()
        sigProcess.waitUntilExit()
        expect(sigProcess.terminationReason == .uncaughtSignal)
        expect(!FileManager.default.fileExists(atPath: subDir.appendingPathComponent("active-keyboard.marker").path))

        CrashDiagnostics.configureForTesting(directory: subDir)
        let subReports = CrashDiagnostics.listReports()
        expect(subReports.count == 2)
        expect(subReports.contains {
            $0.kind == .exception && $0.process == "host"
                && $0.summary.contains("TestCrashException")
                && $0.content.contains("CallStack:")
        })
        expect(subReports.contains {
            $0.kind == .signal && $0.process == "keyboard"
                && $0.summary.contains("SIGABRT (6)")
                && $0.content.contains("Backtrace:")
        })

        print("Crash diagnostics validation passed.")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, line: UInt = #line) {
        guard condition() else { fatalError("Crash diagnostics validation failed at line \(line).") }
    }
}
