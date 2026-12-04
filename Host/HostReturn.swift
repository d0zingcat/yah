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
        if findSystemNavigationAction() != nil { return true }
        let bundleID: String?
        if let hint, HostAppObserver.isAcceptable(hint) {
            bundleID = hint
        } else {
            bundleID = HostAppObserver.shared.recentHost()
        }
        guard let bundleID, HostAppObserver.isAcceptable(bundleID) else { return false }
        return true
    }

    /// Returns to the host app using its registered URL scheme, falling back to system navigation / workspace.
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

        if let bundleID, HostAppObserver.isAcceptable(bundleID), let url = KnownAppSchemes.url(for: bundleID) {
            let opened = await open(url)
            if opened {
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
        if let ivar = class_getInstanceVariable(type(of: app), ivarName),
           let action = object_getIvar(app, ivar) as? NSObject {
            return action
        }
        for scene in app.connectedScenes {
            if let ivar = class_getInstanceVariable(type(of: scene), ivarName),
               let action = object_getIvar(scene, ivar) as? NSObject {
                return action
            }
            if let found = findObject(ofClassName: actionClassName, insideScene: scene) {
                return found
            }
        }
        return nil
    }

    private func findObject(ofClassName targetClassName: String, insideScene scene: UIScene) -> NSObject? {
        for containerIvarName in ["_flattenedBSActionResponders", "_registeredComponents"] {
            guard let ivar = class_getInstanceVariable(type(of: scene), containerIvarName),
                  let container = object_getIvar(scene, ivar) else { continue }
            let objects: [NSObject]
            if let arr = container as? [NSObject] {
                objects = arr
            } else if let dict = container as? [AnyHashable: NSObject] {
                objects = Array(dict.values)
            } else {
                continue
            }
            for obj in objects {
                if let hit = findIvarValue(ofClassName: targetClassName, on: obj) {
                    VoiceDebugLog.info("Host", "found \(targetClassName) on \(type(of: obj)) via \(containerIvarName)")
                    return hit
                }
            }
        }
        return nil
    }

    private func findIvarValue(ofClassName targetClassName: String, on object: NSObject) -> NSObject? {
        var cls: AnyClass? = type(of: object)
        while let current = cls, current != NSObject.self {
            var count: UInt32 = 0
            if let ivars = class_copyIvarList(current, &count) {
                defer { free(ivars) }
                for i in 0..<Int(count) {
                    let ivar = ivars[i]
                    let typeEnc = ivar_getTypeEncoding(ivar).map { String(cString: $0) } ?? ""
                    guard typeEnc.hasPrefix("@"),
                          let val = object_getIvar(object, ivar) as? NSObject else { continue }
                    if NSStringFromClass(type(of: val)) == targetClassName {
                        return val
                    }
                }
            }
            cls = class_getSuperclass(current)
        }
        return nil
    }

    private func openViaSystemNavigationAction() -> Bool {
        guard let action = findSystemNavigationAction() else {
            VoiceDebugLog.info("Host", "systemNavigationAction not found")
            return false
        }
        let destinationsKey = ["destin", "ations"].joined()
        guard let destinations = action.value(forKey: destinationsKey) as? [NSNumber],
              let first = destinations.first?.uintValue else {
            VoiceDebugLog.warning("Host", "systemNavigationAction has no destinations")
            return false
        }
        let selName = ["sendResponse", "ForDestination:"].joined()
        let selector = NSSelectorFromString(selName)
        guard action.responds(to: selector),
              let method = class_getInstanceMethod(type(of: action), selector) else {
            VoiceDebugLog.warning("Host", "systemNavigationAction missing sendResponse selector")
            return false
        }
        typealias SendResponseIMP = @convention(c) (AnyObject, Selector, UInt) -> ObjCBool
        let imp = unsafeBitCast(method_getImplementation(method), to: SendResponseIMP.self)
        let ok = imp(action, selector, first).boolValue
        VoiceDebugLog.info("Host", "systemNavigationAction destination=\(first) ok=\(ok)")
        return ok
    }

    private func openViaWorkspace(bundleID: String) -> Bool {
        let clsName = ["LSApplication", "Workspace"].joined()
        guard let workspaceClass = NSClassFromString(clsName) as? NSObject.Type else {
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
        guard workspace.responds(to: openSel),
              let method = class_getInstanceMethod(type(of: workspace), openSel) else {
            VoiceDebugLog.warning("Host", "workspace missing openApplication selector")
            return false
        }
        typealias OpenBundleIMP = @convention(c) (AnyObject, Selector, NSString) -> ObjCBool
        let imp = unsafeBitCast(method_getImplementation(method), to: OpenBundleIMP.self)
        let ok = imp(workspace, openSel, bundleID as NSString).boolValue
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
