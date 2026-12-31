import Foundation

@MainActor
final class KeyboardVoiceRefresh {
    private static let activeInterval: TimeInterval = 0.1
    private static let lowPowerActiveInterval: TimeInterval = 0.2
    private static let idleInterval: TimeInterval = 1
    private static let lowPowerIdleInterval: TimeInterval = 2

    private let refresh: () -> Void
    private var stateToken: Int32?
    private var timer: Timer?
    private var running = false

    init(refresh: @escaping () -> Void) {
        self.refresh = refresh
    }

    deinit {
        timer?.invalidate()
        if let stateToken { notify_cancel(stateToken) }
    }

    func start() {
        guard !running else { return }
        running = true
        var token: Int32 = 0
        if notify_register_dispatch(VoiceHandoff.stateNotification, &token, .main, { [weak self] token in
            guard let self, self.stateToken == token else { return }
            self.refresh()
        }) == NOTIFY_STATUS_OK {
            stateToken = token
        }
    }

    func stop() {
        running = false
        timer?.invalidate()
        timer = nil
        if let stateToken { notify_cancel(stateToken) }
        stateToken = nil
    }

    func schedule(active: Bool, messageExpires: Date? = nil) {
        guard running else { return }
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let baseActive = lowPower ? Self.lowPowerActiveInterval : Self.activeInterval
        let interval = active ? baseActive : (lowPower ? Self.lowPowerIdleInterval : Self.idleInterval)
        let remaining = messageExpires?.timeIntervalSinceNow ?? interval
        let delay = min(interval, max(baseActive, remaining))
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] timer in
            Task { @MainActor in
                guard let self, self.timer === timer else { return }
                self.timer = nil
                self.refresh()
            }
        }
    }
}
