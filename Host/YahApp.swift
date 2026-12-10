import UserNotifications
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Combine
import AVFAudio
import AppIntents
import ActivityKit

extension View {
    func rawCodeInput() -> some View {
        textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    func onBecomeActive(perform action: @escaping () -> Void) -> some View {
        modifier(ActiveObserverModifier(action: action))
    }
}

private struct ActiveObserverModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let action: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear(perform: action)
            .onChange(of: scenePhase) { if $0 == .active { action() } }
    }
}

@main
struct YahApp: App {
    @UIApplicationDelegateAdaptor(VoiceNotifications.self) private var notifications

    init() {
        VoiceHistoryStore.reportError = { VoiceDebugLog.warning("history", $0) }
        CrashDiagnostics.install(process: .host)
        CrashDiagnostics.startMetricKit()
        VoiceDebugLog.info("Host", "app launched")
        HostAppObserver.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            YahRootView().tint(YahTheme.accent)
        }
    }
}

@MainActor
private struct YahRootView: View {
    private enum Destination: Hashable, CaseIterable {
        case typing, dictation, keyboard

        var title: String {
            switch self {
            case .typing: L10n.text("输入", "Typing")
            case .dictation: L10n.text("听写", "Dictation")
            case .keyboard: L10n.text("键盘", "Keyboard")
            }
        }

        var symbol: String {
            switch self {
            case .typing: "chart.bar"
            case .dictation: "mic"
            case .keyboard: "keyboard"
            }
        }
    }

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("yahKeyboardOnboardingCompleted") private var onboardingCompleted = false
    @AppStorage(L10n.preferenceKey, store: L10n.sharedDefaults)
    private var interfaceLanguage = L10n.Language.system
    @AppStorage("pinyinTypoCorrection", store: L10n.sharedDefaults)
    private var pinyinTypoCorrection = false
    @AppStorage("flickSymbols", store: L10n.sharedDefaults)
    private var flickSymbols = true
    @ObservedObject private var voiceLaunch = VoiceLaunch.shared
    @State private var keyboardActivated = false
    @State private var selectedTab = Destination.typing
    @State private var dictationPath: [VoiceDestination] = []
    @State private var incomingVoiceURL: URL?

    var body: some View {
        Group {
            if onboardingCompleted {
                tabs.transition(.opacity)
            } else {
                YahKeyboardOnboarding(keyboardActivated: keyboardActivated) {
                    onboardingCompleted = true
                    ensureKeyboardTicket()
                    selectedTab = .keyboard
                }
                .transition(.opacity)
            }
        }
        .environment(\.locale, L10n.locale(for: interfaceLanguage))
        .animation(.easeInOut(duration: 0.25), value: onboardingCompleted)
        .onAppear {
            refreshKeyboardActivation()
            if onboardingCompleted { ensureKeyboardTicket() }
            Task { await HostedDeviceAuth.refreshForStoredConfiguration() }
        }
        .onOpenURL { url in
            guard url.scheme == VoiceHandoff.urlScheme else { return }
            switch url.host {
            case "settings":
                if onboardingCompleted { ensureKeyboardTicket(); selectedTab = .keyboard }
            case "start", "standby", "resume":
                incomingVoiceURL = url
                openDictation()
            default: break
            }
        }
        .onReceive(voiceLaunch.$request.compactMap { $0 }) { _ in openDictation() }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                CrashDiagnostics.markActive()
                refreshKeyboardActivation()
                Task { await HostedDeviceAuth.refreshForStoredConfiguration() }
            } else if phase == .background {
                CrashDiagnostics.markInactive()
            }
        }
        .onChange(of: onboardingCompleted) { if $0 { ensureKeyboardTicket() } }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in refreshKeyboardActivation() }
    }

    @ViewBuilder
    private var tabs: some View {
        if #available(iOS 18, *) {
            TabView(selection: $selectedTab) {
                ForEach(Destination.allCases, id: \.self) { dest in
                    Tab(dest.title, systemImage: dest.symbol, value: dest) { tabContent(for: dest) }
                }
            }
        } else {
            TabView(selection: $selectedTab) {
                ForEach(Destination.allCases, id: \.self) { dest in
                    tabContent(for: dest).tabItem { Label(dest.title, systemImage: dest.symbol) }.tag(dest)
                }
            }
        }
    }

    @ViewBuilder
    private func tabContent(for destination: Destination) -> some View {
        switch destination {
        case .typing: InputDashboardView(keyboardActivated: keyboardActivated)
        case .dictation: VoiceSetupView(path: $dictationPath, incomingURL: $incomingVoiceURL, isSelected: selectedTab == .dictation)
        case .keyboard: keyboardSettings
        }
    }

    private var keyboardSettings: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(L10n.text("界面语言", "Interface language"), selection: $interfaceLanguage) {
                        Text(L10n.text("跟随系统", "System")).tag(L10n.Language.system)
                        Text("简体中文").tag(L10n.Language.simplifiedChinese)
                        Text("English").tag(L10n.Language.english)
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("interface-language-picker")
                }
                Section {
                    Toggle(L10n.text("全拼邻近键纠错", "Full Pinyin Typo Correction"), isOn: $pinyinTypoCorrection)
                        .accessibilityIdentifier("pinyin-typo-correction-toggle")
                } footer: {
                    Text(L10n.text("开启后，全拼盲打误触相邻键位时自动尝试纠错（实验性）。", "Automatically corrects adjacent-key typos in Full Pinyin (experimental)."))
                }
                Section {
                    Toggle(L10n.text("上滑输入数字符号", "Swipe-Up Number & Symbol Input"), isOn: $flickSymbols)
                        .accessibilityIdentifier("flick-symbols-toggle")
                } footer: {
                    Text(L10n.text("在字母键上显示提示字符，并支持上滑输入。关闭后上滑不再输入符号。", "Shows hint characters on keys and lets you swipe up to type them. When off, swiping up no longer types symbols."))
                }
                Section {
                    NavigationLink(L10n.text("查看键盘启用引导", "View keyboard setup guide")) {
                        KeyboardSetupGuide(keyboardActivated: keyboardActivated)
                    }
                    NavigationLink(L10n.text("社区输入方案", "Community input schemes")) {
                        CommunitySchemeSettings()
                    }
                } footer: {
                    Text(L10n.text("可在系统设置 → 通用 → 键盘 → 键盘中添加 YaH。使用连续听写时，请在该列表点 YaH，打开「允许完全访问」。", "Add YaH in Settings → General → Keyboard → Keyboards. To use continuous dictation, tap YaH in the list and turn on Allow Full Access."))
                }
                Section(L10n.text("诊断", "Diagnostics")) {
                    NavigationLink(L10n.text("诊断与日志", "Diagnostics & logs")) { VoiceDebugLogView() }
                }
            }
            .navigationTitle(Destination.keyboard.title)
        }
    }

    private func openDictation() {
        dictationPath.removeAll()
        onboardingCompleted = true
        ensureKeyboardTicket()
        selectedTab = .dictation
    }

    private func refreshKeyboardActivation() {
        keyboardActivated = L10n.sharedDefaults?.bool(forKey: "yahKeyboardWasActivated") ?? false
    }

    private func ensureKeyboardTicket() {
        if VoiceHandoff.keyboardTicket() == nil { try? VoiceHandoff.issueKeyboardTicket() }
    }
}

private struct KeyboardSetupGuide: View {
    @Environment(\.dismiss) private var dismiss
    let keyboardActivated: Bool

    var body: some View {
        YahKeyboardOnboarding(keyboardActivated: keyboardActivated) { dismiss() }
            .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct YahKeyboardOnboarding: View {
    let keyboardActivated: Bool
    let onEnterSettings: () -> Void
    @State private var step = 1
    @State private var selectedScheme = L10n.sharedDefaults?.string(forKey: "scheme") ?? "rime_ice"
    @FocusState private var inputFocused: Bool

    private let schemes: [(id: String, chinese: String, english: String)] = [
        ("rime_ice", "全拼", "Full Pinyin"),
        ("yah_t9", "九宫格", "9-Key Pinyin"),
        ("yah_xiaohe", "小鹤双拼", "Xiaohe Double Pinyin"),
        ("yah_ziranma", "自然码双拼", "Ziranma Double Pinyin")
    ]

    init(keyboardActivated: Bool, onEnterSettings: @escaping () -> Void) {
        self.keyboardActivated = keyboardActivated
        self.onEnterSettings = onEnterSettings
        _step = State(initialValue: keyboardActivated ? 3 : 1)
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 24) {
                    if step == 3 { completion }
                    else if step == 1 { enableKeyboard }
                    else { switchKeyboard }
                }
                .frame(maxWidth: 520).padding(.horizontal, 22).padding(.vertical, 36).frame(maxWidth: .infinity)
            }
        }
        .onChange(of: keyboardActivated) { active in
            if active { inputFocused = false; if step == 2 { step = 3 } }
        }
    }

    private var skipButton: some View {
        Button(L10n.text("稍后进入 YaH 设置", "Skip to YaH settings"), action: onEnterSettings)
            .font(.footnote).foregroundStyle(.secondary)
    }

    private var enableKeyboard: some View {
        VStack(spacing: 20) {
            Text(L10n.text("第一步 · 启用 YaH 输入法", "Step 1 · Enable the YaH keyboard"))
                .font(.title2.bold()).multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: 14) {
                Label(L10n.text("打开「设置」→「YaH」→「键盘」", "Open Settings → YaH → Keyboards"), systemImage: "1.circle.fill")
                Label(L10n.text("开启「YaH」与「允许完全访问」", "Turn on YaH and Allow Full Access"), systemImage: "2.circle.fill")
                Text(L10n.text("如果没有看到「键盘」选项，请退出并重新打开系统设置。允许完全访问用于键盘内语音识别及方案同步。", "If Keyboards is missing, close and reopen Settings. Full Access enables dictation from the keyboard and syncs input schemes."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))

            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            } label: {
                Label(L10n.text("去设置中开启  ›", "Open Settings  ›"), systemImage: "gearshape").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)

            Button(L10n.text("我已启用，下一步", "YaH is enabled. Next")) { step = 2 }.buttonStyle(.bordered)
            skipButton
        }
    }

    private var switchKeyboard: some View {
        VStack(spacing: 20) {
            Text(L10n.text("第二步 · 切换到 YaH 输入法", "Step 2 · Switch to the YaH keyboard"))
                .font(.title2.bold()).multilineTextAlignment(.center)
            Text(L10n.text("点按下方输入框调出键盘，再长按 🌐 地球键并选择 YaH。", "Tap the field below to open the keyboard, then touch and hold the 🌐 globe key and select YaH."))
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            VStack(spacing: 8) {
                Text(L10n.text("长按 🌐 切换到 YaH 输入法", "Touch and hold 🌐 to switch to YaH"))
                    .font(.subheadline.weight(.semibold)).foregroundStyle(YahTheme.accent)
                TextField(L10n.text("点此调出键盘", "Tap to open the keyboard"), text: .constant(""))
                    .textFieldStyle(.roundedBorder).focused($inputFocused)
                    .accessibilityLabel(L10n.text("键盘切换演示输入框", "Practice field for switching keyboards"))
            }
            .padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            .onAppear { inputFocused = true }

            if keyboardActivated {
                Button { step = 3; inputFocused = false } label: {
                    Label(L10n.text("继续", "Continue"), systemImage: "checkmark.circle.fill")
                }
                .buttonStyle(.borderedProminent)
            } else {
                ProgressView(L10n.text("等待切换到 YaH 输入法…", "Waiting for the YaH keyboard…")).tint(YahTheme.accent)
            }
            Button(L10n.text("返回第一步", "Back to step 1")) { step = 1 }.buttonStyle(.bordered)
            skipButton
        }
    }

    private var completion: some View {
        VStack(spacing: 20) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 64)).foregroundStyle(.green)
            Text(L10n.text("已开启 YaH 输入法", "The YaH keyboard is enabled")).font(.title2.bold())
            Text(L10n.text("选择常用输入方案，之后也可在键盘工具栏中随时更改。", "Choose an input scheme. You can switch schemes anytime from the keyboard toolbar."))
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            VStack(spacing: 8) {
                ForEach(schemes, id: \.id) { scheme in
                    Button {
                        selectedScheme = scheme.id
                        let defaults = L10n.sharedDefaults
                        defaults?.set(scheme.id, forKey: "scheme")
                        defaults?.set((defaults?.integer(forKey: "schemeSelectionRevision") ?? 0) + 1, forKey: "schemeSelectionRevision")
                    } label: {
                        HStack {
                            Text(L10n.text(scheme.chinese, scheme.english))
                            Spacer()
                            if selectedScheme == scheme.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            Button(L10n.text("进入 YaH 主设置页", "Open YaH settings"), action: onEnterSettings)
                .buttonStyle(.borderedProminent).controlSize(.large)
            Button(L10n.text("重新查看启用步骤", "Review setup steps")) { step = 1 }
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

private final class VoiceNotifications: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard VoicePrompt.recognizes(response) else { return }
        await MainActor.run { VoiceLaunch.shared.request = UUID() }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}

private struct SaveToastView: View {
    let text: String
    let succeeded: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(succeeded ? .green : .red)
            Text(text).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .accessibilityElement(children: .combine)
    }
}

private enum VoiceDestination: Hashable { case history, historyEntry(UUID) }

@MainActor
private struct VoiceSetupView: View {
    private enum Phase { case idle, requestingPermission, recording, transcribing }
    private struct StatusMessage {
        let render: () -> String
        init(_ render: @escaping () -> String) { self.render = render }
        init(_ chinese: String, _ english: String) { self.init { L10n.text(chinese, english) } }
        init(_ error: Error) { self.init { error.localizedDescription } }
    }

    private struct PendingSpeech: Codable {
        let name: String
        let recording: UUID?
        let expires: Date
        var file: URL { FileManager.default.temporaryDirectory.appendingPathComponent(name) }
        static let key = "pendingOfflineRecording"

        init(file: URL, recording: UUID?) {
            name = file.lastPathComponent
            self.recording = recording
            expires = Date().addingTimeInterval(300)
        }

        func save() {
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
            if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
            if let recording { try? VoiceHandoff.publishRecovery(recording, expires: expires) }
        }

        static func restore() -> Self? {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let job = try? JSONDecoder().decode(Self.self, from: data),
                  job.name == (job.name as NSString).lastPathComponent, job.name.hasSuffix(".wav") else { return nil }
            guard job.expires > Date(), FileManager.default.fileExists(atPath: job.file.path) else { job.remove(); return nil }
            return job
        }

        func remove() {
            try? FileManager.default.removeItem(at: file)
            UserDefaults.standard.removeObject(forKey: Self.key)
            if let recording { VoiceHandoff.clearRecovery(recording) }
        }
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var voiceLaunch = VoiceLaunch.shared
    @AppStorage("voiceStandbyMinutes") private var standbyMinutes = 10
    @AppStorage(StandbyAudioStrategy.defaultsKey) private var standbyStrategyRaw = StandbyAudioStrategy.engineAlwaysOn.rawValue
    @AppStorage("deliverRecognizedSpeech") private var deliverRecognizedSpeech = false
    @AppStorage("autoReturnToHostApp") private var autoReturnToHostApp = true
    @State private var configuration = VoiceConfiguration.defaults
    @State private var recorder = VoiceRecorder()
    @StateObject private var standby = StandbyControl()
    @State private var enablingStandby = false
    @State private var enableTask: Task<Void, Never>?
    @State private var transcript = ""
    @State private var draft = ""
    @State private var message: StatusMessage?
    @State private var phase = Phase.idle
    @State private var transcriptionTask: Task<Void, Never>?
    @State private var handoffOverlay: StandbyHandoffOverlay.State?
    @State private var returnHints: [UUID: String] = [:]
    @State private var returnTask: Task<Void, Never>?
    @State private var requestedRecovery: UUID?
    @State private var pendingSpeech: PendingSpeech?
    @State private var startTask: Task<Void, Never>?
    @State private var startingKeyboardRecordingID: UUID?
    @State private var enablingStandbyLaunchID: UUID?
    @State private var saveSucceeded = false
    private enum SaveState { case idle, saving, saved }
    private struct SaveToast { let message: StatusMessage; let succeeded: Bool }
    @State private var saveState = SaveState.idle
    @State private var saveResetTask: Task<Void, Never>?
    @State private var toast: SaveToast?
    @State private var toastTask: Task<Void, Never>?
    @State private var validationError: StatusMessage?
    @State private var validationSnapshot: VoiceConfiguration?
    @State private var hostedConsentAction: HostedConsentAction?
    @State private var hostedQuota: HostedQuota?
    private enum HostedConsentAction { case select, save }
    @Binding var path: [VoiceDestination]
    @Binding var incomingURL: URL?
    let isSelected: Bool
    @State private var initialized = false

    private var standbyStartTitle: StatusMessage {
        standbyMinutes == 0 ? .init("准备单次听写", "Prepare one recording") : .init("开启语音待机", "Start dictation standby")
    }

    init(path: Binding<[VoiceDestination]>, incomingURL: Binding<URL?>, isSelected: Bool) {
        _path = path
        _incomingURL = incomingURL
        self.isSelected = isSelected
    }

    var body: some View {
        NavigationStack(path: $path) {
            form
                .navigationDestination(for: VoiceDestination.self) { destination in
                    switch destination {
                    case .history: VoiceHistoryView()
                    case .historyEntry(let id): VoiceHistoryEntryDetailView(entryID: id)
                    }
                }
                .accessibilityHidden(handoffOverlay != nil)
                .overlay(alignment: .top) {
                    if let toast {
                        SaveToastView(text: toast.message.render(), succeeded: toast.succeeded)
                            .padding(.top, 8).padding(.horizontal, 16)
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                            .onTapGesture { dismissToast() }
                    }
                }
                .overlay {
                    if let handoffOverlay {
                        StandbyHandoffOverlay(
                            state: handoffOverlay,
                            standbyMinutes: standbyMinutes,
                            onStayInApp: {
                                dismissStandbyReturn()
                                VoiceHandoff.clearArmedStart(sessionID: standby.session?.id)
                            },
                            onEndStandby: endStandby
                        )
                    }
                }
                .toolbar(handoffOverlay == nil ? .automatic : .hidden, for: .tabBar)
        }
        .onAppear(perform: handleSelectedTab)
        .onChange(of: isSelected) { _ in handleSelectedTab() }
        .onChange(of: incomingURL) { _ in handleSelectedTab() }
        .onChange(of: voiceLaunch.standbyLaunch) { _ in if isSelected { consumeStandbyLaunch() } }
        .onChange(of: voiceLaunch.request) { _ in if isSelected { consumeVoiceLaunch() } }
        .task(id: pendingSpeech?.name) {
            guard let pending = pendingSpeech else { return }
            let remaining = max(0, min(300, pending.expires.timeIntervalSinceNow))
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            guard !Task.isCancelled, phase == .idle, pendingSpeech?.name == pending.name else { return }
            pending.remove()
            pendingSpeech = nil
        }
        .onChange(of: standbyMinutes) { minutes in
            if minutes == 0 {
                if phase != .recording && phase != .requestingPermission { endStandby() }
            } else if standby.session != nil {
                refreshStandbyDeadline()
            }
        }
        .onChange(of: scenePhase) { value in
            VoiceDebugLog.debug("Host", "scenePhase -> \(value)")
            if value == .background {
                dismissStandbyReturn()
                if enablingStandby { endStandby() }
                if recorder.keyboardSessionID == nil && standby.session == nil { cancelRecording() }
            } else if value == .active {
                handleSelectedTab()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            VoiceDebugLog.warning("Host", "protectedDataWillBecomeUnavailable -> endStandby")
            endStandby()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification).receive(on: DispatchQueue.main)) { notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            VoiceDebugLog.warning("Host", "AVAudioSession.interruption type=\(String(describing: typeRaw))")
            if typeRaw == AVAudioSession.InterruptionType.began.rawValue { handleAudioInterruption() }
        }
        .task {
            // Dismiss standby activities left by earlier versions.
            if #available(iOS 16.2, *) {
                for activity in Activity<VoiceStandbyAttributes>.activities {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
    }

    private func handleSelectedTab() {
        guard isSelected else { return }
        if !initialized {
            initialized = true
            Task.detached(priority: .utility) { VoiceHistoryStore.shared.prune() }
            if VoiceHandoff.keyboardTicket() == nil { try? VoiceHandoff.issueKeyboardTicket() }
            if phase == .idle { pendingSpeech = PendingSpeech.restore() }
            loadConfiguration()
        }
        VoiceHandoff.clearExpired()
        if let url = incomingURL { incomingURL = nil; handleVoiceURL(url) }
        consumeStandbyLaunch()
        consumeVoiceLaunch()
    }

    @ViewBuilder
    private var saveButtonLabel: some View {
        switch saveState {
        case .idle:
            Text(L10n.text("保存配置", "Save configuration"))
        case .saving:
            HStack(spacing: 8) { ProgressView(); Text(L10n.text("保存配置", "Save configuration")) }
        case .saved:
            let label = Label(L10n.text("已保存", "Saved"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            if #available(iOS 17, *) { label.symbolEffect(.bounce, value: saveState) } else { label }
        }
    }

    private var form: some View {
        Form {
            Section {
                Picker(L10n.text("语音待机时间", "Dictation standby"), selection: $standbyMinutes) {
                    Text(L10n.text("仅单次（录完即停）", "One recording")).tag(0)
                    ForEach([3, 10], id: \.self) { minutes in
                        let duration = minutes.formatted(.number.locale(locale))
                        Text(L10n.text("\(duration) 分钟（免跳转）", "\(duration) minutes")).tag(minutes)
                    }
                }
                Picker(L10n.text("后台保活模式", "Standby mode"), selection: $standbyStrategyRaw) {
                    ForEach(StandbyAudioStrategy.userSelectable) { Text($0.title).tag($0.rawValue) }
                }
                Toggle(L10n.text("开始后自动返回原应用", "Auto-return to the previous app"), isOn: $autoReturnToHostApp)
                Text(L10n.text("支持微信、信息、备忘录等常用应用；其他应用请点左上角返回。", "Works with common apps such as WeChat, Messages, and Notes. For other apps, tap the return link in the top left."))
                    .font(.footnote).foregroundStyle(.secondary)
                if let active = standby.session {
                    HStack {
                        Label(standbyMinutes == 0
                              ? L10n.text("单次听写已就绪", "Ready for one recording")
                              : L10n.text("连续听写已开启", "Continuous dictation is on"), systemImage: "mic.fill")
                            .foregroundStyle(YahTheme.accent)
                        Spacer()
                        Text(timerInterval: min(Date(), active.expires)...active.expires, countsDown: true)
                            .monospacedDigit().fixedSize()
                    }
                    Text(L10n.text("回到原输入框，点 YaH 键盘上的麦克风开始说话，再点停止即可输入。", "Return to the text field, tap the microphone on the YaH keyboard to start speaking, then tap Stop to insert the text."))
                        .font(.footnote)
                    Button(standbyMinutes == 0
                           ? L10n.text("结束单次听写", "End one recording")
                           : L10n.text("结束连续听写", "End continuous dictation")) { endStandby() }
                } else {
                    Button { enableStandby() } label: {
                        Label(enablingStandby ? L10n.text("正在准备麦克风…", "Preparing the microphone…") : standbyStartTitle.render(), systemImage: "mic")
                    }
                    .disabled(phase != .idle || enablingStandby)
                    Text(L10n.text("先在系统设置 → 通用 → 键盘 → 键盘 → YaH 中开启「允许完全访问」。待机时仅在后台保活且不占用麦克风；只有在键盘上点开始后才会亮起橙点录音，录完即熄灭。", "Turn on Allow Full Access in Settings → General → Keyboard → Keyboards → YaH. Standby keeps YaH available in the background. The microphone and orange indicator are active only while recording."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if phase == .requestingPermission { ProgressView(L10n.text("正在准备麦克风…", "Preparing the microphone…")) }
                if phase == .transcribing { ProgressView(L10n.text("正在转写…", "Transcribing…")) }
                if phase == .idle, let pending = pendingSpeech {
                    Button(L10n.text("重试上次转写", "Retry last transcription")) { resumeSpeech(pending) }
                    Button(L10n.text("丢弃上次录音", "Discard last recording"), role: .destructive) { pending.remove(); pendingSpeech = nil }
                }
                if let message { Text(message.render()).foregroundStyle(saveSucceeded ? .green : .red) }
            }

            Section {
                Picker(L10n.text("服务商", "Provider"), selection: Binding(
                    get: { configuration.provider }, set: { selectProvider($0) }
                )) {
                    ForEach(VoiceConfiguration.Provider.allCases) { Text($0.displayName).tag($0) }
                }
                if configuration.isHosted {
                    hostedInfo
                } else {
                    SecureField(configuration.provider.apiKeyPlaceholder, text: $configuration.apiKey).rawCodeInput()
                    TextField(L10n.text("转写接口地址", "Transcription endpoint"), text: $configuration.endpoint).rawCodeInput().keyboardType(.URL)
                    TextField(L10n.text("模型", "Model"), text: $configuration.model).rawCodeInput()
                }
                TextField(L10n.text("语言代码（可选，如 zh / en）", "Language code (optional, e.g. zh or en)"), text: $configuration.language).rawCodeInput()
                if configuration.supportsTranscriptCleanup {
                    Toggle(isOn: $configuration.polishTranscript) {
                        Text(L10n.text("润色转写", "Polish transcript"))
                        Text(L10n.text("整理标点、断句和重复表达。ElevenLabs 会加收润色费用。", "Fixes punctuation, sentence breaks, and repetition. ElevenLabs charges extra for this option."))
                    }
                }
            } header: {
                Text(L10n.text("语音服务", "Dictation service"))
            } footer: {
                if let validationError { Text(validationError.render()).foregroundStyle(.red) }
            }
            .disabled(phase != .idle)

            Section {
                Button { saveConfiguration() } label: { saveButtonLabel }
                Button(L10n.text("清除配置", "Clear configuration"), role: .destructive) { clearConfiguration() }
            } footer: {
                if configuration.isHosted {
                    Text(L10n.text("使用托管转写时，录音会上传到 YaH 服务器并转发给 ElevenLabs，你的设备上不需要 API Key。", "With hosted transcription, recordings are uploaded to YaH’s server and forwarded to ElevenLabs. No API key is needed on this device."))
                } else {
                    Text(L10n.text("API Key 保存在此设备的 Keychain。转写时，录音和密钥都会发送到已保存的接口地址。", "Your API key is stored in this device’s Keychain. During transcription, YaH sends your recording and API key to the saved endpoint."))
                }
            }
            .disabled(phase != .idle)

            Section {
                NavigationLink(L10n.text("转写历史", "Transcript history"), value: VoiceDestination.history)
            } footer: {
                Text(L10n.text("转写结果只保存在本机，可在历史页调整保留天数。", "Transcripts are stored on this device. You can change how long they’re kept in Transcript history."))
            }
        }
        .navigationTitle(L10n.text("听写", "Dictation"))
        .navigationBarTitleDisplayMode(.large)
        .toolbar(.visible, for: .navigationBar)
        .onChange(of: configuration) { value in
            if let snapshot = validationSnapshot, value != snapshot {
                validationError = nil
                validationSnapshot = nil
            }
        }
        .alert(
                L10n.text("使用 YaH 托管转写", "Use YaH Hosted Transcription"),
                isPresented: Binding(
                    get: { hostedConsentAction != nil },
                    set: { if !$0 { hostedConsentAction = nil } }
                )
            ) {
                Button(L10n.text("同意并使用", "Agree and Use")) { acceptHostedConsent() }
                Button(L10n.text("取消", "Cancel"), role: .cancel) { hostedConsentAction = nil }
            } message: {
                Text(L10n.text(
                    "你的录音会上传到 YaH 的服务器，并转发给 ElevenLabs 进行转写。YaH 不会保存录音，转写同时受 ElevenLabs 隐私政策约束。每台设备每天约有 10 分钟免费额度。",
                    "Your recordings are uploaded to YaH’s server and forwarded to ElevenLabs for transcription. YaH does not store them, and ElevenLabs’ policies also apply. Each device gets about 10 minutes of free transcription per day."
                ))
            }
        .task(id: configuration.isHosted) { await refreshHostedStatus() }
    }

    private func showSetupHint(includeReturnNote: Bool) {
        let title = standbyStartTitle
        show(.init {
            let buttonTitle = title.render()
            return includeReturnNote
                ? L10n.text("首次使用，请点「\(buttonTitle)」。下次可直接点键盘麦克风。",
                            "Tap “\(buttonTitle)” to get set up. Next time, you can tap the keyboard microphone directly.")
                : L10n.text("首次使用，请点「\(buttonTitle)」。", "Tap “\(buttonTitle)” to get set up.")
        }, succeeded: true)
    }

    private func handleVoiceURL(_ url: URL) {
        guard url.scheme == VoiceHandoff.urlScheme else { return }
        switch url.host {
        case "resume":
            guard url.pathComponents.count == 3, let id = UUID(uuidString: url.pathComponents[1]),
                  VoiceHandoff.acceptKeyboardLink(url) else {
                show(.init("请点「重试上次转写」。", "Tap Retry last transcription."), succeeded: false)
                return
            }
            if phase == .idle { pendingSpeech = PendingSpeech.restore() }
            guard pendingSpeech?.recording == id else {
                show(.init("这段待转写的录音已结束或过期。", "The recording is no longer available for transcription."), succeeded: false)
                return
            }
            requestedRecovery = id
            resumeIfRequested()
        case "standby":
            let parsed = url.pathComponents.count == 3 ? UUID(uuidString: url.pathComponents[1]) : nil
            let launchID = parsed ?? UUID()
            if let hint = HostReturn.hostHint(from: url) { returnHints[launchID] = hint }
            if VoiceHandoff.acceptKeyboardLink(url) {
                _ = VoiceHandoff.takeStandbyLaunch()
                voiceLaunch.standbyLaunch = launchID
                consumeStandbyLaunch()
            } else if let parsed, VoiceHandoff.takeStandbyLaunch() == parsed {
                if VoiceHandoff.keyboardTicket() == nil { try? VoiceHandoff.issueKeyboardTicket() }
                voiceLaunch.standbyLaunch = parsed
                consumeStandbyLaunch()
            } else if phase == .idle {
                if VoiceHandoff.keyboardTicket() == nil { try? VoiceHandoff.issueKeyboardTicket() }
                showSetupHint(includeReturnNote: false)
            }
        case "start":
            if VoiceHandoff.acceptKeyboardLink(url) {
                voiceLaunch.request = UUID()
                consumeVoiceLaunch()
            } else if phase == .idle {
                showSetupHint(includeReturnNote: true)
            }
        default: break
        }
    }

    private func enableStandby(forKeyboardLaunch launchID: UUID? = nil) {
        if let active = standby.session {
            if let launchID, phase == .idle {
                refreshStandbyDeadline()
                if let current = standby.session, current.id == active.id {
                    armStandbyReturn(launchID: launchID, sessionID: current.id, expires: current.expires)
                }
            }
            return
        }
        guard phase == .idle, !enablingStandby else { return }
        enablingStandby = true
        enablingStandbyLaunchID = launchID
        if let launchID { handoffOverlay = .arming(launchID) }
        enableTask = Task {
            defer { enablingStandby = false; enablingStandbyLaunchID = nil; enableTask = nil }
            do {
                // Single-use mode allows time to return to the keyboard, then ends after the first segment.
                let preparationMinutes = standbyMinutes == 0 ? 10 : standbyMinutes
                try await recorder.enableStandby(duration: TimeInterval(preparationMinutes * 60))
                try Task.checkCancellation()
                guard let expires = recorder.standbyDeadline, scenePhase != .background,
                      UIApplication.shared.isProtectedDataAvailable else { throw CancellationError() }
                recorder.standbyDidEnd = {
                    dismissStandbyReturn()
                    VoiceHandoff.clearArmedStart()
                    standby.finish()
                }
                try standby.begin(until: expires, onStart: { id in
                    VoiceDebugLog.info("Host", "standby onStart id=\(id.uuidString.prefix(8)) phase=\(phase)")
                    guard phase == .idle else {
                        VoiceDebugLog.warning("Host", "standby onStart rejected: phase=\(phase)")
                        VoiceHandoff.publishFailure(L10n.text("请等上一段听写结束后再试。", "Wait for the previous dictation to finish, then try again."), for: id)
                        VoiceHandoff.clearStart(id)
                        return
                    }
                    startRecording(forKeyboard: true, requestedID: id)
                }, onRetry: { id in
                    guard phase == .idle, let job = pendingSpeech ?? PendingSpeech.restore(), job.recording == id else { return }
                    resumeSpeech(job)
                }, onEnd: endStandby)
                if let launchID, let active = standby.session {
                    armStandbyReturn(launchID: launchID, sessionID: active.id, expires: active.expires)
                } else {
                    show(standbyMinutes == 0
                         ? .init("单次听写已就绪。现在可以回到原输入框。", "Ready for one recording. You can return to the text field.")
                         : .init("连续听写已开启。现在可以回到原输入框。", "Continuous dictation is on. You can return to the text field."),
                         succeeded: true)
                }
            } catch {
                handoffOverlay = nil
                VoiceHandoff.clearArmedStart()
                recorder.disableStandby()
                standby.finish()
                if !Task.isCancelled { show(.init(error), succeeded: false) }
            }
        }
    }

    private func armStandbyReturn(launchID: UUID, sessionID: UUID, expires: Date) {
        dismissStandbyReturn()
        let hint = returnHints.removeValue(forKey: launchID)
        do {
            try VoiceHandoff.publishArmedStart(launchID: launchID, sessionID: sessionID)
        } catch {
            VoiceHandoff.clearArmedStart(sessionID: sessionID)
            VoiceDebugLog.warning("Host", "could not arm first recording: \(error.localizedDescription)")
            handoffOverlay = .ready(launchID: launchID, expires: expires, autoStarts: false)
            show(.init("语音待机已开启。返回原输入框后请点麦克风。", "Dictation standby is on. Tap the microphone when you return to the text field."), succeeded: true)
            return
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        let canAttempt = HostReturn.shared.canAttemptReturn(hint: hint)
        handoffOverlay = (autoReturnToHostApp && canAttempt)
            ? .returning(launchID: launchID, expires: expires)
            : .ready(launchID: launchID, expires: expires, autoStarts: true)
        if autoReturnToHostApp {
            returnTask = Task { @MainActor in
                if canAttempt { try? await Task.sleep(nanoseconds: 120_000_000) }
                guard !Task.isCancelled else { return }
                let outcome = await HostReturn.shared.returnToHost(hint: hint, waitForHost: !canAttempt)
                VoiceDebugLog.info("Host", "returnToHost hint=\(hint ?? "nil") outcome=\(outcome)")
                guard canAttempt, !Task.isCancelled, outcome != .opened else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    handoffOverlay = .ready(launchID: launchID, expires: expires, autoStarts: true)
                }
            }
        }
        show(.init("语音待机已开启。返回原输入框后将自动开始识别。", "Dictation standby is on. Dictation will start when you return to the text field."), succeeded: true)
    }

    private func dismissStandbyReturn() {
        returnTask?.cancel()
        returnTask = nil
        handoffOverlay = nil
    }

    private func endStandby() {
        enableTask?.cancel()
        dismissStandbyReturn()
        VoiceHandoff.clearArmedStart()
        recorder.disableStandby()
        standby.finish()
    }

    private func handleAudioInterruption() {
        let wasIdle = phase == .idle
        let interruptedRecording = phase == .requestingPermission || phase == .recording
        let interruptedPreparation = enablingStandby && enableTask?.isCancelled == false
        let message = StatusMessage(
            "录音被系统中断，本段未保存。中断结束后，点麦克风重新开始。",
            "Recording was interrupted and wasn’t saved. Tap the microphone to start again after the interruption ends."
        )
        enableTask?.cancel()
        dismissStandbyReturn()
        if interruptedRecording, let id = recorder.keyboardSessionID ?? startingKeyboardRecordingID {
            VoiceHandoff.publishFailure(message.render(), for: id)
        } else if !interruptedRecording && interruptedPreparation, let id = enablingStandbyLaunchID {
            VoiceHandoff.publishFailure(message.render(), for: id)
        }
        // Withdraw the standby and any unclaimed start before releasing the audio session.
        standby.finish(startFailure: wasIdle ? message.render() : nil)
        VoiceHandoff.clearArmedStart()
        recorder.discardInterruptedCapture()
        if interruptedRecording { resetRecordingSession(clearDraft: true, stopCapture: false) }
        if interruptedRecording || interruptedPreparation { show(message, succeeded: false) }
    }

    private func refreshStandbyDeadline() {
        guard standbyMinutes > 0, let next = recorder.extendStandby(duration: TimeInterval(standbyMinutes * 60)) else { return }
        do { try standby.extend(until: next) }
        catch {
            endStandby()
            show(.init("无法更新语音待机，请重试。", "Couldn’t update dictation standby. Try again."), succeeded: false)
        }
    }

    private func finishStandbyAfterRecording() {
        if standbyMinutes > 0 { refreshStandbyDeadline() } else { endStandby() }
    }

    private func consumeStandbyLaunch(isActive: Bool? = nil) {
        guard scenePhase != .background else { return }
        let launchID = voiceLaunch.standbyLaunch ?? ((isActive ?? (scenePhase == .active)) ? VoiceHandoff.takeStandbyLaunch() : nil)
        guard let launchID else { return }
        voiceLaunch.standbyLaunch = nil
        enableStandby(forKeyboardLaunch: launchID)
    }

    private func consumeVoiceLaunch(isActive: Bool? = nil) {
        guard isActive ?? (scenePhase == .active) else { return }
        let keyboardRequest = VoiceHandoff.takeForegroundStart()
        guard voiceLaunch.request != nil || keyboardRequest != nil else { return }
        voiceLaunch.request = nil
        if phase == .idle && !enablingStandby { startRecording(forKeyboard: true) }
    }

    private func resumeIfRequested() {
        guard phase == .idle, let id = requestedRecovery else { return }
        requestedRecovery = nil
        if let pendingSpeech, pendingSpeech.recording == id { resumeSpeech(pendingSpeech) }
    }

    private func resumeSpeech(_ pending: PendingSpeech) {
        guard phase == .idle else { return }
        guard pending.expires > Date() else {
            pending.remove()
            pendingSpeech = nil
            show(.init("这段待转写的录音已过期。", "This recording has expired."), succeeded: false)
            return
        }
        if let id = pending.recording {
            do { try recorder.connectKeyboard(id: id); recorder.markTranscribing() }
            catch { show(.init("暂时无法连接键盘，请稍后重试。", "Couldn’t connect to the keyboard. Try again later."), succeeded: false); return }
        }
        pendingSpeech = pending
        phase = .transcribing
        finishSpeech(pending.file)
    }

    private func startRecording(forKeyboard: Bool = false, requestedID: UUID? = nil) {
        func reportFailure(_ message: StatusMessage) {
            if let requestedID { VoiceHandoff.publishFailure(message.render(), for: requestedID); VoiceHandoff.clearStart(requestedID) }
            if standby.session != nil { endStandby() }
            show(message, succeeded: false)
        }
        do {
            guard let stored = try VoiceConfigurationStore.load() else {
                throw VoiceTranscriptionError.missingAPIKey
            }
            if let readiness = stored.readinessError() {
                if readiness == .hostedTokenMissing { Task { await HostedDeviceAuth.refreshForStoredConfiguration() } }
                throw readiness
            }
            if stored != configuration {
                if forKeyboard || requestedID != nil {
                    show(.init("使用已保存的语音配置；设置页有未保存的修改。", "Using the saved dictation configuration. There are unsaved changes in YaH settings."), succeeded: true)
                } else {
                    reportFailure(.init("请先保存修改后的语音配置。", "Save your dictation configuration changes first."))
                    return
                }
            }
            draft = ""
            recorder.configurePreview { text, _ in
                if phase == .recording, scenePhase == .active, draft != text { draft = text }
            }
            phase = .requestingPermission
            recorder.didCancelFromKeyboard = { cancelRecordingFromKeyboard() }
            recorder.didFinish = { result in
                recorder.didFinish = nil
                recorder.didCancelFromKeyboard = nil
                switch result {
                case .success(let url):
                    phase = .transcribing
                    recorder.markTranscribing()
                    draft = ""
                    let job = PendingSpeech(file: url, recording: recorder.keyboardSessionID)
                    job.save()
                    pendingSpeech = job
                    finishSpeech(url)
                case .failure(let error):
                    if let id = recorder.keyboardSessionID { VoiceHandoff.publishFailure(error.localizedDescription, for: id) }
                    recorder.disconnectKeyboard()
                    phase = .idle
                    finishStandbyAfterRecording()
                    reportFailure(.init(error))
                }
            }
            startingKeyboardRecordingID = requestedID
            startTask = Task {
                defer { if !Task.isCancelled { startingKeyboardRecordingID = nil; startTask = nil } }
                do {
                    if requestedID != nil, recorder.standbyDeadline == nil { throw CancellationError() }
                    try await recorder.start()
                    try Task.checkCancellation()
                    if forKeyboard { try recorder.connectKeyboard(id: requestedID ?? UUID()) }
                    pendingSpeech?.remove()
                    pendingSpeech = nil
                    if requestedID != nil { handoffOverlay = nil; refreshStandbyDeadline() }
                    phase = .recording
                    show(forKeyboard
                         ? .init("正在录音，切回目标输入框后点键盘上的停止。", "Recording. Return to the text field and tap Stop on the keyboard.")
                         : .init("正在录音…", "Recording…"), succeeded: true)
                } catch {
                    guard !Task.isCancelled else { return }
                    resetRecordingSession(cancelStartTask: false)
                    endStandby()
                    reportFailure(.init(error))
                }
            }
        } catch {
            reportFailure(.init(error))
        }
    }

    private func finishSpeech(_ file: URL) {
        let recording = recorder.keyboardSessionID
        var background = UIBackgroundTaskIdentifier.invalid
        if recording != nil {
            background = UIApplication.shared.beginBackgroundTask(withName: "YaH transcription") {
                transcriptionTask?.cancel()
                if background != .invalid { UIApplication.shared.endBackgroundTask(background); background = .invalid }
            }
        }
        finishStandbyAfterRecording()
        transcriptionTask = Task {
            await transcribe(audioURL: file, recording: recording)
            if let recording { VoiceHandoff.clearStart(recording) }
            recorder.didCancelFromKeyboard = nil
            recorder.disconnectKeyboard()
            if background != .invalid { UIApplication.shared.endBackgroundTask(background); background = .invalid }
            phase = .idle
            resumeIfRequested()
        }
    }

    private func resetRecordingSession(
        cancelStartTask: Bool = true, clearDraft: Bool = false, stopCapture: Bool = true, beforeDisconnect: (() -> Void)? = nil
    ) {
        if cancelStartTask { startTask?.cancel(); startTask = nil; startingKeyboardRecordingID = nil }
        recorder.didFinish = nil
        recorder.didCancelFromKeyboard = nil
        beforeDisconnect?()
        if stopCapture { recorder.cancel() }
        recorder.disconnectKeyboard()
        if clearDraft { draft = "" }
        phase = .idle
    }

    private func cancelRecordingFromKeyboard() {
        guard phase == .requestingPermission || phase == .recording else { return }
        resetRecordingSession(clearDraft: true) {
            if let id = recorder.keyboardSessionID { VoiceHandoff.clearStart(id) }
        }
        finishStandbyAfterRecording()
    }

    private func cancelRecording() {
        guard phase == .requestingPermission || phase == .recording else { return }
        resetRecordingSession {
            if let id = recorder.keyboardSessionID {
                VoiceHandoff.publishFailure(L10n.text("本段录音已取消。", "This recording was canceled."), for: id)
                VoiceHandoff.clearStart(id)
            }
        }
        endStandby()
        show(.init("录音已取消。", "Recording canceled."), succeeded: false)
    }

    @MainActor
    private func transcribe(audioURL: URL, recording: UUID?) async {
        var keepForRetry = false
        defer {
            if !keepForRetry {
                if let job = pendingSpeech, job.file.lastPathComponent == audioURL.lastPathComponent {
                    job.remove(); pendingSpeech = nil
                } else { try? FileManager.default.removeItem(at: audioURL) }
            }
        }
        do {
            guard let stored = try VoiceConfigurationStore.load() else { throw VoiceTranscriptionError.missingAPIKey }
            if stored.isHosted { try? await HostedDeviceAuth.refreshIfNeeded() }
            if let readiness = stored.readinessError() { throw readiness }
            let provider = VoiceTranscriptionProviderFactory.make(for: stored)
            let result = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    let deadline = Date().addingTimeInterval(VoiceTranscriptionTimeout.totalTimeout)
                    var attempt = 0
                    while true {
                        do { return try await provider.transcribe(audioURL: audioURL, configuration: stored) }
                        catch {
                            attempt += 1
                            guard attempt <= 2,
                                  VoiceTranscriptionError.isTransient(error),
                                  !Task.isCancelled,
                                  deadline.timeIntervalSinceNow > 2 else { throw error }
                            try await Task.sleep(nanoseconds: UInt64(attempt) * 1_500_000_000)
                        }
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(VoiceTranscriptionTimeout.totalTimeout))
                    throw VoiceTranscriptionError.timedOut
                }
                defer { group.cancelAll() }
                guard let value = try await group.next() else { throw CancellationError() }
                return value
            }
            try Task.checkCancellation()
            transcript = result
            let historyDate = Date()
            DispatchQueue.global(qos: .utility).async { VoiceHistoryStore.shared.append(result, at: historyDate) }
            if recording != nil || deliverRecognizedSpeech {
                do {
                    try VoiceHandoff.publish(transcript, recordingID: recording)
                    show(.init("转写完成，已送到键盘。", "Transcription complete and sent to the keyboard."), succeeded: true)
                } catch {
                    show(.init("转写已保留。键盘共享不可用，请复制文本。", "The transcript was saved. Keyboard sharing is unavailable. Copy the text to use it."), succeeded: false)
                }
            } else {
                show(.init("转写完成。", "Transcription complete."), succeeded: true)
            }
        } catch {
            if let pending = pendingSpeech, pending.file == audioURL, pending.expires > Date() {
                keepForRetry = true
                let wasPaused = Task.isCancelled
                let message = StatusMessage {
                    if wasPaused {
                        return L10n.text("系统已暂停转写。五分钟内可重试同一段录音。",
                                         "The system paused transcription. You can retry this recording within five minutes.")
                    }
                    let reason = VoiceTranscriptionError.reason(for: error)
                    return L10n.text("本次服务未完成转写（\(reason)）。五分钟内可重试同一段录音。",
                                     "Transcription did not finish (\(reason)). You can retry this recording within five minutes.")
                }
                if let recording { VoiceHandoff.publishFailure(message.render(), for: recording) }
                show(message, succeeded: false)
            } else {
                if let recording { VoiceHandoff.publishFailure(error.localizedDescription, for: recording) }
                show(.init(error), succeeded: false)
            }
        }
    }

    private func loadConfiguration() {
        do { if let stored = try VoiceConfigurationStore.load() { configuration = stored } }
        catch { show(.init(error), succeeded: false) }
    }

    @ViewBuilder
    private var hostedInfo: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let quota = hostedQuota {
                let minutes = Int((Double(quota.deviceRemainingSeconds) / 60).rounded(.up))
                Text(L10n.text("今日剩余额度：约 \(minutes) 分钟", "Remaining today: about \(minutes) min"))
                    .font(.subheadline.weight(.medium))
            } else {
                Text(L10n.text("今日剩余额度：每天约 10 分钟", "Daily quota: about 10 minutes"))
                    .font(.subheadline.weight(.medium))
            }
            Text(L10n.text("隐私说明：录音会上传到 YaH 服务器并转发给 ElevenLabs 转写，YaH 不保存录音；同时受 ElevenLabs 政策约束。", "Privacy: recordings are uploaded to YaH’s server and forwarded to ElevenLabs. YaH does not store them, and ElevenLabs’ policies apply."))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func selectProvider(_ provider: VoiceConfiguration.Provider) {
        if provider == .yahHosted, !HostedConsent.isGranted() {
            hostedConsentAction = .select
            return
        }
        configuration.switchProvider(to: provider)
    }

    private func acceptHostedConsent() {
        let action = hostedConsentAction
        hostedConsentAction = nil
        HostedConsent.setGranted(true)
        switch action {
        case .select:
            configuration.switchProvider(to: .yahHosted)
        case .save:
            saveConfiguration()
        case nil:
            break
        }
    }

    private func refreshHostedStatus() async {
        guard configuration.isHosted, HostedConsent.isGranted() else {
            hostedQuota = nil
            return
        }
        try? await HostedDeviceAuth.refreshIfNeeded()
        hostedQuota = await HostedDeviceAuth.fetchQuota()
    }

    private func saveConfiguration() {
        guard saveState == .idle else { return }
        configuration.language = configuration.language.trimmingCharacters(in: .whitespacesAndNewlines)
        if configuration.isHosted {
            guard HostedConsent.isGranted() else {
                hostedConsentAction = .save
                return
            }
        } else {
            configuration.endpoint = configuration.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            configuration.apiKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            configuration.model = configuration.model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard configuration.hasValidEndpoint else {
                failSave(.init("请输入有效的 HTTPS 接口地址。", "Enter a valid HTTPS endpoint."))
                return
            }
            guard !configuration.apiKey.isEmpty else {
                let name = configuration.provider.displayName
                failSave(.init("请输入 \(name) API Key。", "Enter your \(name) API key."))
                return
            }
            guard !configuration.model.isEmpty else {
                failSave(.init("请输入转写模型。", "Enter a transcription model."))
                return
            }
        }
        validationError = nil
        saveResetTask?.cancel()
        withAnimation(.easeInOut(duration: 0.15)) { saveState = .saving }
        do {
            try VoiceConfigurationStore.save(configuration)
            if configuration.isHosted { Task { await refreshHostedStatus() } }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            withAnimation(.spring()) { saveState = .saved }
            presentToast(.init("配置已保存。", "Configuration saved."), succeeded: true)
            saveResetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.spring()) { saveState = .idle }
            }
        } catch {
            withAnimation(.easeInOut(duration: 0.15)) { saveState = .idle }
            failSave(.init(error))
        }
    }

    private func failSave(_ message: StatusMessage) {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        validationSnapshot = configuration
        validationError = message
        presentToast(message, succeeded: false)
    }

    private func clearConfiguration() {
        do {
            try VoiceConfigurationStore.remove()
            HostedConsent.setGranted(false)
            hostedQuota = nil
            configuration = .defaults
            validationError = nil
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            presentToast(.init("语音配置已清除。", "Dictation configuration cleared."), succeeded: true)
        } catch { failSave(.init(error)) }
    }

    private func presentToast(_ message: StatusMessage, succeeded: Bool) {
        toastTask?.cancel()
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.4, dampingFraction: 0.85)) {
            toast = SaveToast(message: message, succeeded: succeeded)
        }
        UIAccessibility.post(notification: .announcement, argument: message.render())
        toastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { dismissToast() }
        }
    }

    private func dismissToast() {
        toastTask?.cancel()
        withAnimation(.easeInOut(duration: 0.25)) { toast = nil }
    }

    private func show(_ message: StatusMessage, succeeded: Bool) {
        self.message = message
        saveSucceeded = succeeded
    }
}

@MainActor
private final class StandbyControl: ObservableObject {
    @Published private(set) var session: VoiceHandoff.Standby?
    private var expires: Date?
    private var heartbeat: Timer?
    private var token: Int32?
    private var lastStart: UUID?

    func begin(until expires: Date, onStart: @escaping (UUID) -> Void,
               onRetry: @escaping (UUID) -> Void, onEnd: @escaping () -> Void) throws {
        self.expires = expires
        let value = VoiceHandoff.Standby(id: UUID(), expires: expires)
        var registration: Int32 = 0
        let check = { [weak self] in
            guard let self, self.session?.id == value.id, let currentExpiry = self.expires, Date() < currentExpiry else { return }
            if VoiceHandoff.hasRequestedEnd(value) { onEnd(); return }
            if let retry = VoiceHandoff.pendingRetry(in: value) {
                VoiceHandoff.acknowledgeRetry(retry)
                onRetry(retry.recording)
                return
            }
            if let id = VoiceHandoff.pendingStart(in: value), self.lastStart != id {
                self.lastStart = id
                onStart(id)
            }
        }
        guard notify_register_dispatch(value.signal, &registration, .main, { _ in check() }) == NOTIFY_STATUS_OK
        else { throw VoiceRecorderError.recordingUnavailable }
        token = registration
        do { try VoiceHandoff.publishStandby(value, notify: true) }
        catch { finish(); throw error }
        session = value
        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, var tick = self.session, tick.id == value.id,
                      let currentExpiry = self.expires, Date() < currentExpiry else { return }
                tick.expires = currentExpiry
                tick.updated = Date()
                do { try VoiceHandoff.publishStandby(tick) } catch { onEnd(); return }
                check()
            }
        }
    }

    func extend(until newExpiry: Date) throws {
        guard var current = session else { return }
        expires = newExpiry
        current.expires = newExpiry
        current.updated = Date()
        session = current
        try VoiceHandoff.publishStandby(current, notify: true)
    }

    func finish(startFailure: String? = nil) {
        heartbeat?.invalidate()
        heartbeat = nil
        if let token { notify_cancel(token); self.token = nil }
        if let session { VoiceHandoff.finishStandby(session, startFailure: startFailure) }
        session = nil
        expires = nil
        lastStart = nil
    }
}

private struct StandbyHandoffOverlay: View {
    @Environment(\.locale) private var locale
    let state: State
    let standbyMinutes: Int
    let onStayInApp: () -> Void
    let onEndStandby: () -> Void
    @SwiftUI.State private var nudge = false
    @SwiftUI.State private var pulse = false
    @SwiftUI.State private var swipeOffset: CGFloat = -28

    enum State: Equatable {
        case arming(UUID), returning(launchID: UUID, expires: Date), ready(launchID: UUID, expires: Date, autoStarts: Bool)
    }

    var body: some View {
        ZStack {
            Color(.systemBackground).opacity(0.98).ignoresSafeArea()
            VStack(spacing: 20) {
                if case .ready = state {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.up.left").font(.title3.weight(.bold)).foregroundStyle(YahTheme.accent)
                            .offset(x: nudge ? -3 : 2, y: nudge ? -3 : 2)
                        Text(L10n.text("点左上角返回，或从底部切回原输入框", "Tap the return link at the top left, or swipe along the bottom to go back"))
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(.top, 8).padding(.horizontal, 20)
                    .accessibilityIdentifier("standby-return-guide")
                }

                Spacer()

                switch state {
                case .arming:
                    VStack(spacing: 16) {
                        ProgressView().controlSize(.large)
                        Text(L10n.text("正在开启语音待机…", "Starting dictation standby…")).font(.title3.weight(.semibold))
                    }
                case .returning:
                    VStack(spacing: 16) {
                        micBadge
                        Text(L10n.text("麦克风已就绪", "Microphone ready"))
                            .font(.title2.weight(.bold)).accessibilityIdentifier("standby-ready-title")
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L10n.text("正在返回原应用…", "Returning to the previous app…")).font(.body).foregroundStyle(.secondary)
                        }
                    }
                case .ready(_, let expires, let autoStarts):
                    let duration = standbyMinutes.formatted(.number.locale(locale))
                    VStack(spacing: 16) {
                        micBadge
                        Text(standbyMinutes == 0
                             ? L10n.text("单次语音已准备", "Ready for one recording")
                             : L10n.text("\(duration) 分钟语音待机已开启", "Dictation standby is on for \(duration) minutes"))
                            .font(.title2.weight(.bold)).multilineTextAlignment(.center).padding(.horizontal, 20)
                            .accessibilityIdentifier("standby-ready-title")
                        Text(autoStarts
                             ? L10n.text("回到原输入框后自动开始录音。若未开始，请点麦克风。", "Recording starts when you return to the text field. If it doesn’t start, tap the microphone.")
                             : L10n.text("回到原输入框后，请点麦克风开始录音。", "Return to the text field and tap the microphone to start recording."))
                            .font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 24)
                        HStack(spacing: 6) {
                            Image(systemName: "timer").foregroundStyle(YahTheme.accent)
                            Text(L10n.text("待机剩余", "Time left"))
                            Text(timerInterval: min(Date(), expires)...expires, countsDown: true).monospacedDigit()
                            if standbyMinutes > 0 { Text(L10n.text("· 期间点键盘麦克风免跳转", "· Dictate from the keyboard")) }
                        }
                        .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().fill(Color.secondary.opacity(0.12)))

                        swipeReturnGuideCard.padding(.top, 6)
                    }
                }

                Spacer()

                HStack(spacing: 16) {
                    Button(L10n.text("留在 YaH 设置", "Stay in YaH"), action: onStayInApp).buttonStyle(.bordered)
                    Button(L10n.text("结束待机", "End standby"), role: .destructive, action: onEndStandby).buttonStyle(.bordered)
                }
                .padding(.bottom, 28)
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { nudge = true }
            withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) { pulse = true }
            withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: false)) { swipeOffset = 34 }
        }
    }

    private var micBadge: some View {
        ZStack {
            Circle().fill(YahTheme.accentBackground).frame(width: 96, height: 96)
                .scaleEffect(pulse ? 1.08 : 0.96).opacity(pulse ? 0.55 : 0.9)
            Circle().fill(YahTheme.accentBackground).frame(width: 84, height: 84)
            Image(systemName: "mic.fill").font(.system(size: 36, weight: .semibold)).foregroundStyle(YahTheme.accent)
        }
    }

    private var swipeReturnGuideCard: some View {
        VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Label(L10n.text("底部指示条向右滑，快速切回上一个应用", "Swipe right along the bottom edge to switch back to the previous app."), systemImage: "hand.draw")
                Label(L10n.text("若来自桌面搜索（Spotlight），上滑回桌面再点搜索", "If you came from Spotlight, swipe up to the Home Screen, then tap Search."), systemImage: "magnifyingglass")
            }
            .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)

            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.secondary.opacity(0.08)).frame(height: 54)
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.secondary.opacity(0.16), lineWidth: 1))
                Capsule().fill(Color.primary.opacity(0.35)).frame(width: 92, height: 5).padding(.bottom, 10)
                Circle().fill(YahTheme.accent.opacity(0.28)).frame(width: 26, height: 26)
                    .overlay(Circle().strokeBorder(YahTheme.accent, lineWidth: 1.5))
                    .offset(x: swipeOffset, y: -6)
            }
        }
        .padding(14).frame(maxWidth: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 24)
    }
}

@MainActor
private final class VoiceLaunch: ObservableObject {
    static let shared = VoiceLaunch()
    @Published var request: UUID?
    @Published var standbyLaunch: UUID?
}

struct StartYahVoice: AppIntent {
    static var title: LocalizedStringResource = "开始语音输入"
    static var description = IntentDescription("打开 YaH 并开始录音，结束后转写为文字。")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        VoiceLaunch.shared.request = UUID()
        return .result()
    }
}

struct YahVoiceShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartYahVoice(), phrases: ["Start voice input with \(.applicationName)"],
                    shortTitle: "开始语音输入", systemImageName: "mic.fill")
    }
}

@MainActor
private final class CopyFeedback: ObservableObject {
    @Published private(set) var activeTag: String?
    private var resetTask: Task<Void, Never>?

    func isCopied(_ tag: String = "") -> Bool { activeTag == tag }

    func copy(_ text: String, tag: String = "") {
        UIPasteboard.general.string = text
        activeTag = tag
        resetTask?.cancel()
        resetTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { activeTag = nil }
        }
    }

    func reset() { resetTask?.cancel(); resetTask = nil; activeTag = nil }
}

private struct DiagnosticBundleItem: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { _ in
            await Task.detached(priority: .userInitiated) { Data(CrashDiagnostics.exportDiagnosticBundle().utf8) }.value
        }
    }
}

private struct VoiceHistoryView: View {
    @Environment(\.locale) private var locale
    @State private var entries: [VoiceHistoryEntry] = []
    @State private var retentionDays = VoiceHistoryRetention.defaultDays
    @State private var pendingRetention: Int?
    @State private var showingRetentionConfirmation = false
    @State private var showingClearConfirmation = false
    @StateObject private var copyFeedback = CopyFeedback()
    @State private var searchText = ""

    var body: some View {
        let groups = VoiceHistorySearch.filteredGroups(from: entries, query: searchText)
        List {
            Section {
                Picker(L10n.text("保留时间", "Keep transcripts"), selection: Binding(
                    get: { retentionDays }, set: { changeRetention($0) }
                )) {
                    ForEach(VoiceHistoryRetention.values, id: \.self) {
                        Text(VoiceHistoryRetention.displayName($0, locale: locale)).tag($0)
                    }
                }
                .pickerStyle(.menu)
            } footer: {
                Text(L10n.text("超过保留时间的记录会自动删除。选择「不保存」将清除全部历史并停止记录。", "Older transcripts are deleted automatically. “Don’t save” clears all existing transcripts and turns off history."))
            }
            .confirmationDialog(L10n.text("将删除超出保留时间的转写记录", "Delete transcripts older than the new retention period?"), isPresented: $showingRetentionConfirmation, titleVisibility: .visible) {
                Button(L10n.text("删除并更改", "Delete and change"), role: .destructive) {
                    if let pendingRetention { applyRetention(pendingRetention) }
                    pendingRetention = nil
                }
                Button(L10n.text("取消", "Cancel"), role: .cancel) { pendingRetention = nil }
            }

            if entries.isEmpty {
                emptyRow(retentionDays == 0
                         ? L10n.text("当前设置为不保存转写历史。", "Transcript history is turned off.")
                         : L10n.text("暂无转写记录。完成一次语音转写后会显示在这里。", "No transcripts yet. New transcripts will appear here."))
            } else if groups.isEmpty {
                emptyRow(L10n.text("未找到匹配的转写", "No matching transcripts"))
            } else {
                ForEach(groups) { group in
                    Section(dayTitle(group.day)) {
                        ForEach(group.entries) { entry in
                            NavigationLink(value: VoiceDestination.historyEntry(entry.id)) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.text).lineLimit(4).foregroundStyle(.primary)
                                    Text(entry.created.formatted(.dateTime.hour().minute().locale(locale)))
                                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                }
                            }
                            .contextMenu {
                                Button(L10n.text("复制", "Copy")) { copy(entry) }
                                Button(L10n.text("删除", "Delete"), role: .destructive) { delete(entry) }
                            }
                            .swipeActions {
                                Button(L10n.text("删除", "Delete"), role: .destructive) { delete(entry) }
                            }
                        }
                    }
                }
            }
        }
        .searchable(text: $searchText, prompt: Text(L10n.text("搜索转写", "Search transcripts")))
        .navigationTitle(L10n.text("转写历史", "Transcript history"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if copyFeedback.isCopied() { Text(L10n.text("已复制", "Copied")).font(.caption) }
                Button(L10n.text("清空", "Clear"), role: .destructive) { showingClearConfirmation = true }
                    .disabled(entries.isEmpty)
                    .confirmationDialog(L10n.text("清空全部转写记录？", "Clear all transcripts?"), isPresented: $showingClearConfirmation, titleVisibility: .visible) {
                        Button(L10n.text("清空", "Clear"), role: .destructive) {
                            entries = []
                            loadHistory { VoiceHistoryStore.shared.clear() }
                        }
                        Button(L10n.text("取消", "Cancel"), role: .cancel) {}
                    }
            }
        }
        .onBecomeActive { loadHistory() }
    }

    private func emptyRow(_ message: String) -> some View {
        Section { Text(message).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .center) }
    }

    private func dayTitle(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return L10n.text("今天", "Today") }
        if Calendar.current.isDateInYesterday(day) { return L10n.text("昨天", "Yesterday") }
        return day.formatted(.dateTime.month().day().weekday().locale(locale))
    }

    private func changeRetention(_ days: Int) {
        let currentRetention = retentionDays
        Task {
            let now = Date()
            let currentEntries = await Task.detached(priority: .userInitiated) { VoiceHistoryStore.shared.entries(now: now) }.value
            let cutoff = now.addingTimeInterval(-Double(days) * 86400)
            if days < currentRetention && currentEntries.contains(where: { days == 0 || $0.created < cutoff }) {
                pendingRetention = days
                showingRetentionConfirmation = true
            } else {
                applyRetention(days)
            }
        }
    }

    private func loadHistory(after work: (@Sendable () -> Void)? = nil, then onLoaded: (@MainActor ([VoiceHistoryEntry]) -> Void)? = nil) {
        Task {
            let (days, loadedEntries) = await Task.detached(priority: .userInitiated) {
                work?()
                return (VoiceHistoryStore.shared.retentionDays, VoiceHistoryStore.shared.entries())
            }.value
            retentionDays = days
            entries = loadedEntries
            onLoaded?(loadedEntries)
        }
    }

    private func applyRetention(_ days: Int) { loadHistory { VoiceHistoryStore.shared.retentionDays = days } }

    private func delete(_ entry: VoiceHistoryEntry) {
        entries.removeAll { $0.id == entry.id }
        loadHistory { VoiceHistoryStore.shared.delete(id: entry.id) }
    }

    private func copy(_ entry: VoiceHistoryEntry) {
        loadHistory(then: { loadedEntries in
            if let fresh = loadedEntries.first(where: { $0.id == entry.id }) { copyFeedback.copy(fresh.text) }
        })
    }
}

private struct VoiceHistoryEntryDetailView: View {
    let entryID: UUID

    @Environment(\.locale) private var locale
    @State private var entry: VoiceHistoryEntry?
    @State private var hasLoaded = false
    @StateObject private var copyFeedback = CopyFeedback()

    var body: some View {
        Group {
            if let entry {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(entry.created.formatted(.dateTime.year().month().day().hour().minute().locale(locale)))
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        Text(entry.text).textSelection(.enabled).foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if hasLoaded {
                Text(L10n.text("这条转写已不可用", "This transcript is no longer available"))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity).padding(16)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(L10n.text("转写详情", "Transcript"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if entry != nil {
                    if copyFeedback.isCopied() { Text(L10n.text("已复制", "Copied")).font(.caption) }
                    Button(L10n.text("复制全文", "Copy full text")) { loadEntry(copyWhenFound: true) }
                }
            }
        }
        .onBecomeActive { loadEntry() }
    }

    private func loadEntry(copyWhenFound: Bool = false) {
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                VoiceHistoryStore.shared.entries().first { $0.id == entryID }
            }.value
            entry = found
            hasLoaded = true
            guard let found else { copyFeedback.reset(); return }
            if copyWhenFound { copyFeedback.copy(found.text) }
        }
    }
}

private struct VoiceDebugLogView: View {
    private enum SectionTab: String, CaseIterable, Identifiable {
        case crashes, logs
        var id: String { rawValue }
        var title: String {
            switch self {
            case .crashes: L10n.text("崩溃与诊断", "Crash & Diagnostics")
            case .logs: L10n.text("运行日志", "Debug Log")
            }
        }
    }

    @State private var selectedTab: SectionTab = .crashes
    @State private var reports: [CrashReport] = []
    @State private var logText = ""
    @StateObject private var copyFeedback = CopyFeedback()
    @State private var level = VoiceDebugLog.minimumLevel

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $selectedTab) {
                ForEach(SectionTab.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).padding(.horizontal, 16).padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground))

            Divider()
            if selectedTab == .crashes { crashesContent } else { logsContent }
        }
        .navigationTitle(L10n.text("诊断与日志", "Diagnostics & logs"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                ShareLink(item: DiagnosticBundleItem(), preview: SharePreview(L10n.text("YaH 诊断包", "YaH Diagnostic Bundle"))) {
                    Label(L10n.text("导出诊断包", "Export"), systemImage: "square.and.arrow.up")
                }
                Button { reload() } label: { Label(L10n.text("刷新", "Refresh"), systemImage: "arrow.clockwise") }
            }
        }
        .onAppear { level = VoiceDebugLog.minimumLevel; reload() }
    }

    @ViewBuilder
    private var crashesContent: some View {
        let copiedBundle = copyFeedback.isCopied("bundle")
        List {
            Section {
                Button { copyDiagnosticBundle() } label: {
                    Label(copiedBundle ? L10n.text("已复制诊断包", "Diagnostic Bundle Copied") : L10n.text("复制完整诊断包", "Copy Diagnostic Bundle"),
                          systemImage: copiedBundle ? "checkmark.circle.fill" : "doc.on.doc")
                }
                if !reports.isEmpty {
                    Button(role: .destructive) {
                        reports = []
                        clearAndReload { CrashDiagnostics.clearReports() }
                    } label: {
                        Label(L10n.text("清空诊断记录", "Clear Reports"), systemImage: "trash")
                    }
                }
            }

            if reports.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.shield").font(.system(size: 32)).foregroundStyle(.secondary)
                        Text(L10n.text("暂无崩溃或异常退出记录", "No crash or unexpected exit reports")).font(.headline)
                        Text(L10n.text("宿主应用、键盘扩展（含 Jetsam/OOM 异常终止）与 MetricKit 诊断会自动保存在此处。", "Host app, keyboard extension (including jetsam/OOM terminations), and MetricKit diagnostics are recorded here automatically."))
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
                }
            } else {
                Section(L10n.text("记录（\(reports.count)）", "Reports (\(reports.count))")) {
                    ForEach(reports) { report in
                        NavigationLink { CrashReportDetailView(report: report) } label: { CrashReportRow(report: report) }
                    }
                }
            }
        }
    }

    private var logsContent: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.text("采集级别", "Log level")).font(.subheadline)
                Spacer()
                Picker(L10n.text("采集级别", "Log level"), selection: $level) {
                    ForEach(VoiceDebugLog.Level.allCases) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                .onChange(of: level) { VoiceDebugLog.minimumLevel = $0 }
            }
            .padding(.horizontal, 16).padding(.vertical, 10).background(Color(.secondarySystemGroupedBackground))

            Divider()

            HStack(spacing: 16) {
                Button(copyFeedback.isCopied("log") ? L10n.text("已复制", "Copied") : L10n.text("复制日志", "Copy Log")) {
                    copyFeedback.copy(logText, tag: "log")
                }
                .disabled(logText.isEmpty)
                Spacer()
                Button(L10n.text("清空日志", "Clear Log"), role: .destructive) {
                    logText = ""
                    clearAndReload { VoiceDebugLog.clear() }
                }
                .disabled(logText.isEmpty)
            }
            .font(.subheadline).padding(.horizontal, 16).padding(.vertical, 8).background(Color(.secondarySystemGroupedBackground))

            Divider()

            ScrollView {
                Text(logText.isEmpty ? L10n.text("暂无日志。排查问题时可将采集级别临时切到 Debug，复现后点右上角刷新。", "No logs yet. To troubleshoot, switch to Debug, reproduce the issue, then tap Refresh.") : logText)
                    .font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        }
    }

    private func reload() {
        Task {
            let (loadedReports, loadedLog) = await Task.detached(priority: .userInitiated) {
                (CrashDiagnostics.listReports(), VoiceDebugLog.read())
            }.value
            reports = loadedReports
            logText = loadedLog
        }
    }

    private func clearAndReload(_ work: @escaping @Sendable () -> Void) {
        Task {
            await Task.detached(priority: .userInitiated) { work() }.value
            reload()
        }
    }

    private func copyDiagnosticBundle() {
        Task {
            let bundle = await Task.detached(priority: .userInitiated) { CrashDiagnostics.exportDiagnosticBundle() }.value
            copyFeedback.copy(bundle, tag: "bundle")
        }
    }
}

private struct CrashReportRow: View {
    let report: CrashReport

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                pill(kindTitle, color: kindColor, background: kindColor.opacity(0.15), weight: .semibold)
                pill(processTitle, color: .secondary, background: Color.secondary.opacity(0.14), weight: .medium)
                Spacer()
                Text(report.date.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
            }
            Text(report.summary).font(.subheadline).lineLimit(2).foregroundStyle(.primary)
        }
        .padding(.vertical, 3)
    }

    private func pill(_ text: String, color: Color, background: Color, weight: Font.Weight) -> some View {
        Text(text)
            .font(.caption2.weight(weight))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(background, in: Capsule())
            .foregroundStyle(color)
    }

    private var kindTitle: String {
        switch report.kind {
        case .exception: L10n.text("异常", "Exception")
        case .signal: L10n.text("信号崩溃", "Signal")
        case .dirtyExit: L10n.text("异常退出", "Dirty Exit")
        case .metricKit: "MetricKit"
        case .unknown: L10n.text("诊断", "Diagnostic")
        }
    }

    private var kindColor: Color {
        switch report.kind {
        case .exception, .signal: .red
        case .dirtyExit: .orange
        case .metricKit: .blue
        case .unknown: .secondary
        }
    }

    private var processTitle: String {
        switch report.process {
        case CrashDiagnostics.ProcessRole.host.rawValue: L10n.text("宿主", "Host")
        case CrashDiagnostics.ProcessRole.keyboard.rawValue: L10n.text("键盘", "Keyboard")
        case CrashDiagnostics.ProcessRole.mac.rawValue: "Mac"
        default: report.process
        }
    }
}

private struct CrashReportDetailView: View {
    let report: CrashReport
    @StateObject private var copyFeedback = CopyFeedback()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(report.fileName).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(report.date.formatted(date: .abbreviated, time: .standard)).font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Text(report.content).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
        }
        .navigationTitle(report.process.capitalized)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button(copyFeedback.isCopied() ? L10n.text("已复制", "Copied") : L10n.text("复制", "Copy")) {
                    copyFeedback.copy(report.content)
                }
                ShareLink(item: report.content, preview: SharePreview(report.fileName)) {
                    Label(L10n.text("分享", "Share"), systemImage: "square.and.arrow.up")
                }
            }
        }
    }
}
