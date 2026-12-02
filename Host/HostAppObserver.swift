import Foundation
import os

/// Learns which app owns the keyboard by observing an undocumented UIKit object in the host process.
/// Every private access is guarded; if any step is unavailable the observer silently does nothing.
@MainActor
final class HostAppObserver: NSObject {
    static let shared = HostAppObserver()

    private static let logger = Logger(subsystem: "dev.d0zingcat.yah", category: "HostAppObserver")
    private static let ignoredBundleIDs: Set<String> = [
        "com.apple.springboard", "com.apple.ScreenshotServicesService", "com.apple.InputUI"
    ]
    private static let capacity = 8
    private static let observedKeyPath = "currentState"

    private var started = false
    private var observed: NSObject?
    private var entries: [(bundleID: String, date: Date)] = []
    private var waiters: [UUID: CheckedContinuation<String?, Never>] = [:]

    /// Pure filter for bundle IDs that can never be the app the user came from.
    nonisolated static func isAcceptable(_ bundleID: String) -> Bool {
        !bundleID.isEmpty
            && !VoiceHandoff.ownsBundleIdentifier(bundleID)
            && !ignoredBundleIDs.contains(bundleID)
            && !bundleID.contains(".keyboard")
    }

    func start() {
        guard !started else { return }
        started = true
        guard let cls = NSClassFromString("_UIRemoteKeyboards") as? NSObject.Type else {
            Self.logger.info("remote keyboards class unavailable")
            return
        }
        let selector = NSSelectorFromString("sharedRemoteKeyboards")
        guard cls.responds(to: selector),
              let object = cls.perform(selector)?.takeUnretainedValue() as? NSObject else {
            Self.logger.info("remote keyboards instance unavailable")
            return
        }
        observed = object
        object.addObserver(self, forKeyPath: Self.observedKeyPath, options: [.initial, .new], context: nil)
    }

    func recentHost(within seconds: TimeInterval = 5) -> String? {
        guard let last = entries.last, Date().timeIntervalSince(last.date) <= seconds else { return nil }
        return last.bundleID
    }

    func waitForHost(timeout: TimeInterval = 2) async -> String? {
        if let host = recentHost() { return host }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiters[id] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.resolveWaiter(id, with: nil)
            }
        }
    }

    private func resolveWaiter(_ id: UUID, with host: String?) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        continuation.resume(returning: host)
    }

    func recordExternal(_ bundleID: String) {
        record(bundleID)
    }

    private func record(_ bundleID: String) {
        guard Self.isAcceptable(bundleID) else { return }
        entries.append((bundleID, Date()))
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        for id in Array(waiters.keys) { resolveWaiter(id, with: bundleID) }
    }

    nonisolated override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                           change: [NSKeyValueChangeKey: Any]?,
                                           context: UnsafeMutableRawPointer?) {
        guard keyPath == Self.observedKeyPath else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
            return
        }
        guard let state = change?[.newKey] as? NSObject else { return }
        let selector = NSSelectorFromString("sourceBundleIdentifier")
        guard state.responds(to: selector),
              let id = state.value(forKey: "sourceBundleIdentifier") as? String, !id.isEmpty else { return }
        Task { @MainActor [weak self] in self?.record(id) }
    }

    deinit {
        MainActor.assumeIsolated {
            observed?.removeObserver(self, forKeyPath: Self.observedKeyPath)
        }
    }
}
