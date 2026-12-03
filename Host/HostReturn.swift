import UIKit

/// Bundle ID to URL scheme catalog. Entries need on-device confirmation that they resume the previous screen.
enum KnownAppSchemes {
    private static let schemes: [String: String] = [
        "com.tencent.xin": "weixin://",
        "com.tencent.mqq": "mqq://",
        "com.ss.iphone.lark": "lark://",
        "com.laiwang.DingTalk": "dingtalk://",
        "com.apple.MobileSMS": "ichat://",
        "com.apple.mobilenotes": "mobilenotes://",
        "com.apple.reminders": "x-apple-reminderkit://",
        "com.apple.mobilemail": "message://",
        "net.whatsapp.WhatsApp": "whatsapp://",
        "ph.telegra.Telegraph": "tg://",
        "com.tinyspeck.chatlyio": "slack://",
        "notion.id": "notion://",
        "com.openai.chat": "chatgpt://",
        "com.anthropic.claude": "claude://",
        "com.atebits.Tweetie2": "twitter://",
        "com.xingin.discover": "xhsdiscover://",
        "com.sina.weibo": "sinaweibo://",
        "com.ss.iphone.ugc.Aweme": "snssdk1128://",
        "com.google.chrome.ios": "googlechrome://"
    ]

    static func url(for bundleID: String) -> URL? {
        schemes[bundleID].flatMap(URL.init(string:))
    }
}

@MainActor
final class HostReturn {
    enum Outcome { case opened, failed, noTarget, skipped }

    static let shared = HostReturn()
    static let settingsKey = "autoReturnToHostApp"

    private(set) var attemptInFlight = false

    /// Parses the optional `host` query item of a standby URL; empty or YaH-owned values are dropped.
    nonisolated static func hostHint(from url: URL) -> String? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let value = items.first(where: { $0.name == "host" })?.value,
              HostAppObserver.isAcceptable(value) else { return nil }
        return value
    }

    func canAttemptReturn(hint: String?) -> Bool {
        let bundleID: String?
        if let hint, HostAppObserver.isAcceptable(hint) {
            bundleID = hint
        } else {
            bundleID = HostAppObserver.shared.recentHost()
        }
        guard let bundleID, HostAppObserver.isAcceptable(bundleID) else { return false }
        return KnownAppSchemes.url(for: bundleID) != nil
    }

    /// Returns to a known host app using its registered URL scheme.
    func returnToHost(hint: String?, waitForHost: Bool = false) async -> Outcome {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: Self.settingsKey) == nil || defaults.bool(forKey: Self.settingsKey)
        guard enabled, !attemptInFlight else { return .skipped }
        attemptInFlight = true
        defer { attemptInFlight = false }

        guard !Task.isCancelled else { return .skipped }
        guard UIApplication.shared.applicationState != .background else { return .skipped }

        var bundleID: String?
        if let hint, HostAppObserver.isAcceptable(hint) {
            bundleID = hint
        } else {
            bundleID = HostAppObserver.shared.recentHost()
            if bundleID == nil, waitForHost {
                bundleID = await HostAppObserver.shared.waitForHost(timeout: 2)
                guard !Task.isCancelled else { return .skipped }
                guard UIApplication.shared.applicationState != .background else { return .skipped }
            }
        }
        guard !Task.isCancelled else { return .skipped }
        guard let bundleID, HostAppObserver.isAcceptable(bundleID) else {
            VoiceDebugLog.warning("Host", "return noTarget hint=\(hint ?? "nil")")
            return .noTarget
        }

        guard let url = KnownAppSchemes.url(for: bundleID) else {
            VoiceDebugLog.warning("Host", "return noTarget hint=\(hint ?? "nil")")
            return .noTarget
        }
        let opened = await open(url)
        guard !Task.isCancelled else { return .skipped }
        guard UIApplication.shared.applicationState != .background else { return .skipped }
        if opened {
            VoiceDebugLog.info("Host", "return via=urlScheme bundle=\(bundleID)")
            return .opened
        }
        VoiceDebugLog.warning("Host", "return urlScheme failed bundle=\(bundleID)")
        VoiceDebugLog.warning("Host", "return failed bundle=\(bundleID) schemeKnown=\(KnownAppSchemes.url(for: bundleID) != nil)")
        return .failed
    }

    private func open(_ url: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            var finished = false
            let finish: (Bool) -> Void = { result in
                guard !finished else { return }
                finished = true
                continuation.resume(returning: result)
            }
            UIApplication.shared.open(url, options: [:]) { success in
                Task { @MainActor in finish(success) }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4_500_000_000)
                finish(false)
            }
        }
    }
}
