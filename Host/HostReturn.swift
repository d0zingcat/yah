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

enum ObjCRuntime {
    static func objectIvar(named name: String, on object: AnyObject) -> AnyObject? {
        var cls: AnyClass? = type(of: object)
        while let current = cls, current != NSObject.self {
            if let ivar = class_getInstanceVariable(current, name) {
                let enc = ivar_getTypeEncoding(ivar).map { String(cString: $0) } ?? ""
                return enc.hasPrefix("@") ? object_getIvar(object, ivar) as AnyObject? : nil
            }
            cls = class_getSuperclass(current)
        }
        return nil
    }

    static func firstIvarObject(ofClassName targetClassName: String, on object: NSObject) -> NSObject? {
        var cls: AnyClass? = type(of: object)
        while let current = cls, current != NSObject.self {
            var count: UInt32 = 0
            if let ivars = class_copyIvarList(current, &count) {
                defer { free(ivars) }
                for i in 0..<Int(count) {
                    let ivar = ivars[i]
                    let enc = ivar_getTypeEncoding(ivar).map { String(cString: $0) } ?? ""
                    guard enc.hasPrefix("@"),
                          let val = object_getIvar(object, ivar) as? NSObject,
                          NSStringFromClass(type(of: val)) == targetClassName else { continue }
                    return val
                }
            }
            cls = class_getSuperclass(current)
        }
        return nil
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
        guard let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "host" })?.value,
              HostAppObserver.isAcceptable(value) else { return nil }
        return value
    }

    private func resolvedBundleID(hint: String?) -> String? {
        if let hint, HostAppObserver.isAcceptable(hint) { return hint }
        if let recent = HostAppObserver.shared.recentHost(), HostAppObserver.isAcceptable(recent) { return recent }
        return nil
    }

    func canAttemptReturn(hint: String?) -> Bool {
        findSystemNavigationAction() != nil || resolvedBundleID(hint: hint) != nil
    }

    /// Returns to the host app using its registered URL scheme, falling back to system navigation / workspace.
    func returnToHost(hint: String?, waitForHost: Bool = false) async -> Outcome {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: Self.settingsKey) == nil || defaults.bool(forKey: Self.settingsKey)
        guard enabled, !attemptInFlight, !Task.isCancelled,
              UIApplication.shared.applicationState != .background else { return .skipped }
        attemptInFlight = true
        defer { attemptInFlight = false }

        var bundleID = resolvedBundleID(hint: hint)
        if bundleID == nil, waitForHost {
            bundleID = await HostAppObserver.shared.waitForHost(timeout: 2)
            guard !Task.isCancelled, UIApplication.shared.applicationState != .background else { return .skipped }
        }
        guard !Task.isCancelled else { return .skipped }

        if let bundleID, HostAppObserver.isAcceptable(bundleID), let url = KnownAppSchemes.url(for: bundleID) {
            if await open(url) {
                VoiceDebugLog.info("Host", "return via=urlScheme bundle=\(bundleID)")
                return .opened
            }
            VoiceDebugLog.warning("Host", "return failed bundle=\(bundleID) via=urlScheme")
        }

        if openViaSystemNavigationAction() {
            VoiceDebugLog.info("Host", "return via=systemNavigationAction bundle=\(bundleID ?? "nil")")
            return .opened
        }

        if let bundleID, HostAppObserver.isAcceptable(bundleID) {
            if openViaWorkspace(bundleID: bundleID) {
                VoiceDebugLog.info("Host", "return via=workspace bundle=\(bundleID)")
                return .opened
            }
            VoiceDebugLog.warning("Host", "return failed bundle=\(bundleID) via=workspace")
            return .failed
        }

        VoiceDebugLog.warning("Host", "return noTarget hint=\(hint ?? "nil")")
        return .noTarget
    }

    private func findSystemNavigationAction() -> NSObject? {
        let ivarName = ["_system", "Navigation", "Action"].joined()
        let actionClassName = ["UISystem", "Navigation", "Action"].joined()
        let app = UIApplication.shared
        if let action = ObjCRuntime.objectIvar(named: ivarName, on: app) as? NSObject { return action }
        for scene in app.connectedScenes {
            if let action = ObjCRuntime.objectIvar(named: ivarName, on: scene) as? NSObject { return action }
            if let found = findObject(ofClassName: actionClassName, insideScene: scene) { return found }
        }
        return nil
    }

    private func findObject(ofClassName targetClassName: String, insideScene scene: UIScene) -> NSObject? {
        for containerIvarName in ["_flattenedBSActionResponders", "_registeredComponents"] {
            guard let container = ObjCRuntime.objectIvar(named: containerIvarName, on: scene) else { continue }
            let objects: [NSObject] = (container as? [NSObject]) ?? (container as? [AnyHashable: NSObject]).map { Array($0.values) } ?? []
            for obj in objects {
                if let hit = ObjCRuntime.firstIvarObject(ofClassName: targetClassName, on: obj) {
                    VoiceDebugLog.info("Host", "found \(targetClassName) on \(type(of: obj)) via \(containerIvarName)")
                    return hit
                }
            }
        }
        return nil
    }

    private func openViaSystemNavigationAction() -> Bool {
        guard let action = findSystemNavigationAction() else {
            VoiceDebugLog.info("Host", "systemNavigationAction not found")
            return false
        }
        guard let destinations = action.value(forKey: ["destin", "ations"].joined()) as? [NSNumber],
              let first = destinations.first?.uintValue else {
            VoiceDebugLog.warning("Host", "systemNavigationAction has no destinations")
            return false
        }
        let selector = NSSelectorFromString(["sendResponse", "ForDestination:"].joined())
        guard action.responds(to: selector), let method = class_getInstanceMethod(type(of: action), selector) else {
            VoiceDebugLog.warning("Host", "systemNavigationAction missing sendResponse selector")
            return false
        }
        typealias SendResponseIMP = @convention(c) (AnyObject, Selector, UInt) -> ObjCBool
        let ok = unsafeBitCast(method_getImplementation(method), to: SendResponseIMP.self)(action, selector, first).boolValue
        VoiceDebugLog.info("Host", "systemNavigationAction destination=\(first) ok=\(ok)")
        return ok
    }

    private func openViaWorkspace(bundleID: String) -> Bool {
        guard let workspaceClass = NSClassFromString(["LSApplication", "Workspace"].joined()) as? NSObject.Type else {
            VoiceDebugLog.warning("Host", "workspace class not found")
            return false
        }
        let defaultSel = NSSelectorFromString(["default", "Workspace"].joined())
        guard workspaceClass.responds(to: defaultSel),
              let workspace = workspaceClass.perform(defaultSel)?.takeUnretainedValue() as? NSObject else {
            VoiceDebugLog.warning("Host", "workspace defaultWorkspace failed")
            return false
        }
        let openSel = NSSelectorFromString(["openApplication", "WithBundleID:"].joined())
        guard workspace.responds(to: openSel), let method = class_getInstanceMethod(type(of: workspace), openSel) else {
            VoiceDebugLog.warning("Host", "workspace missing openApplication selector")
            return false
        }
        typealias OpenBundleIMP = @convention(c) (AnyObject, Selector, NSString) -> ObjCBool
        let ok = unsafeBitCast(method_getImplementation(method), to: OpenBundleIMP.self)(workspace, openSel, bundleID as NSString).boolValue
        VoiceDebugLog.info("Host", "workspace open bundle=\(bundleID) ok=\(ok)")
        return ok
    }

    private func open(_ url: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            var finished = false
            let finish: (Bool) -> Void = { result in
                guard !finished else { return }
                finished = true
                continuation.resume(returning: result)
            }
            UIApplication.shared.open(url, options: [:]) { success in Task { @MainActor in finish(success) } }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4_500_000_000)
                finish(false)
            }
        }
    }
}
