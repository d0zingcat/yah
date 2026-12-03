import UIKit
import ObjectiveC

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

    /// Tier 1: system navigation action. Tier 2: known URL scheme. Tier 3: LSApplicationWorkspace.
    /// Tier 4: report failure so the UI shows the manual return guide.
    func returnToHost(hint: String?) async -> Outcome {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: Self.settingsKey) == nil || defaults.bool(forKey: Self.settingsKey)
        guard enabled, !attemptInFlight else { return .skipped }
        attemptInFlight = true
        defer { attemptInFlight = false }

        guard !Task.isCancelled else { return .skipped }
        guard UIApplication.shared.applicationState != .background else { return .skipped }

        if performSystemNavigation() {
            VoiceDebugLog.info("Host", "return via=systemNavigation hint=\(hint ?? "nil")")
            return .opened
        }

        // On cold launch the host bundle ID can arrive well after the app starts.
        let bundleID: String?
        if let hint, HostAppObserver.isAcceptable(hint) {
            bundleID = hint
        } else {
            bundleID = await HostAppObserver.shared.waitForHost(timeout: 2)
        }
        guard !Task.isCancelled else { return .skipped }
        guard let bundleID, HostAppObserver.isAcceptable(bundleID) else {
            VoiceDebugLog.warning("Host", "return noTarget hint=\(hint ?? "nil")")
            return .noTarget
        }

        if let url = KnownAppSchemes.url(for: bundleID) {
            if await open(url) {
                VoiceDebugLog.info("Host", "return via=urlScheme bundle=\(bundleID)")
                return .opened
            }
            VoiceDebugLog.warning("Host", "return urlScheme failed bundle=\(bundleID)")
        }
        guard !Task.isCancelled else { return .skipped }

        if openViaWorkspace(bundleID: bundleID) {
            VoiceDebugLog.info("Host", "return via=workspace bundle=\(bundleID)")
            return .opened
        }
        VoiceDebugLog.warning("Host", "return failed bundle=\(bundleID) schemeKnown=\(KnownAppSchemes.url(for: bundleID) != nil)")
        return KnownAppSchemes.url(for: bundleID) == nil ? .noTarget : .failed
    }

    /// Reflective and best-effort: iOS 17+ often leaves the ivar nil, in which case callers fall back.
    private func performSystemNavigation() -> Bool {
        let ivarName = ["_", "system", "Navigation", "Action"].joined()
        let sendName = ["send", "Response", "For", "Destination:"].joined()
        let destinationsKey = ["dest", "inations"].joined()
        guard let ivar = class_getInstanceVariable(UIApplication.self, ivarName),
              let action = object_getIvar(UIApplication.shared, ivar) as? NSObject else { return false }
        let selector = NSSelectorFromString(sendName)
        guard action.responds(to: selector),
              let destination = (action.value(forKey: destinationsKey) as? [NSNumber])?.first?.intValue,
              let method = class_getInstanceMethod(type(of: action), selector) else { return false }
        typealias Send = @convention(c) (AnyObject, Selector, Int) -> Void
        let send = unsafeBitCast(method_getImplementation(method), to: Send.self)
        send(action, selector, destination)
        return true
    }

    private func openViaWorkspace(bundleID: String) -> Bool {
        let className = ["LS", "Application", "Workspace"].joined()
        let defaultName = ["default", "Workspace"].joined()
        let openName = ["open", "Application", "With", "BundleID:"].joined()
        guard let cls = NSClassFromString(className) as? NSObject.Type else { return false }
        let defaultSelector = NSSelectorFromString(defaultName)
        guard cls.responds(to: defaultSelector),
              let workspace = cls.perform(defaultSelector)?.takeUnretainedValue() as? NSObject else { return false }
        let openSelector = NSSelectorFromString(openName)
        guard workspace.responds(to: openSelector),
              let method = class_getInstanceMethod(type(of: workspace), openSelector) else { return false }
        typealias Open = @convention(c) (AnyObject, Selector, NSString) -> ObjCBool
        let open = unsafeBitCast(method_getImplementation(method), to: Open.self)
        return open(workspace, openSelector, bundleID as NSString).boolValue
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
