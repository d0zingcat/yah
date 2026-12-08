import SwiftUI
import UIKit

@objc(KeyboardController)
final class KeyboardController: UIInputViewController {
    private var composition = Composition()
    private static let contextPreference = "contextualCandidateRanking"
    private var contextualRanking: ContextualRanking?
    private lazy var correctionSession = YahRimeSession()
    private struct EdgeTouch {
        let prefix: String
        let neighbour: Character
    }
    private var edgeTouches: [EdgeTouch] = []
    private var letterKeys: [LetterButton] = []
    private let keyPreview = KeyPressPreview()
    private var correctionSchemaID: String?
    private var correctionCache: [String: String] = [:]
    private var correctionForm: RimeOutputForm?

    private let phrases = PhraseBook()
    private var appearance = KeyboardAppearance.saved
    private var keyboardHeight: NSLayoutConstraint?
    private var feedback: UIImpactFeedbackGenerator?
    private let candidateScroll = CandidateScrollView()
    private let suggestions = UIStackView()
    private var cursorAnchor: CGFloat = 0
    private let spelling = UILabel()

    private let voicePanel = KeyboardVoicePanel()
    private lazy var voiceRefresh = KeyboardVoiceRefresh { [weak self] in self?.updateVoiceHandoff() }
    private var backspaceTimer: Timer?
    private var waitingForVoice: (recording: UUID, document: UUID)?
    private var startingVoice: (recording: UUID, document: UUID, expires: Date)?
    private var retryingVoice: (recording: UUID, document: UUID?, until: Date)?
    private var stoppingVoice: (recording: UUID, until: Date)?
    private var endingStandby: (id: UUID, document: UUID?, until: Date)?
    private var voiceMessage: (text: () -> String, document: UUID?, until: Date)?
    private var singleSource: (document: UUID, since: Date)?
    private var standbyLaunch: (id: UUID, expires: Date)?
    private var autoStartedVoice: (recording: UUID, startedAt: Date)?
    private var lastDeliveryLookup: (document: UUID, latest: UUID?)?
    private var resultWaitBegan: Date?
    private let voiceStatus = UILabel()
    private let voiceRetry = UIButton(type: .system)
    private let voiceStatusRow = UIStackView()
    private var voiceStatusHeightConstraint: NSLayoutConstraint?
    private weak var mainToolbar: UIView?
    private weak var candidateHeader: UIView?
    private let quickPunctuation = UIStackView()
    private var toolbarHeight: NSLayoutConstraint?
    private let insertVoice = UIButton(type: .system)
    private var canInsertVoice = false {
        didSet { updateVoiceVisibility() }
    }
    private var voiceLaunchCheck: Task<Void, Never>?
    private var isVoiceStandbyReady = false
    private weak var spaceMicKey: UIButton?
    private lazy var voiceLink = UIHostingController(rootView: makeVoiceLink())
    private var displayLocale: Locale?

    private func makeVoiceLink() -> KeyboardVoiceLink {
        KeyboardVoiceLink(title: L10n.text("语音输入", "Dictation"),
                          isStandbyReady: isVoiceStandbyReady,
                          onRequest: { [weak self] in self?.requestVoiceURL() },
                          onRejected: { [weak self] in self?.showLaunchFallback() })
    }

    private static let micImage = UIImage(systemName: "mic", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17))
    private static let micFillImage = UIImage(systemName: "mic.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17))

    private func voiceMicImage() -> UIImage? {
        isVoiceStandbyReady ? Self.micFillImage : Self.micImage
    }

    private func updateVoiceStandbyIndicator(ready: Bool) {
        guard isVoiceStandbyReady != ready else { return }
        isVoiceStandbyReady = ready
        voiceLink.rootView = makeVoiceLink()
        spaceMicKey?.configuration?.image = voiceMicImage()
        if !settingsPanel.isHidden {
            refreshSettingsPanel()
        }
    }

    @discardableResult
    private func refreshDisplayLanguage() -> Bool {
        let locale = L10n.locale
        guard displayLocale != locale else { return false }
        displayLocale = locale
        voiceLink.rootView = makeVoiceLink()
        let insertTitle = L10n.text("插入转写", "Insert Transcript")
        insertVoice.setTitle(insertTitle, for: .normal)
        insertVoice.accessibilityLabel = insertTitle
        voiceRetry.configuration?.title = L10n.text("重试", "Retry")
        voiceRetry.accessibilityLabel = L10n.text("重试同一段录音", "Retry This Recording")
        let speechLanguage = L10n.language.rawValue
        for control in [settingsButton, expandCandidates, insertVoice, voiceRetry, voiceStatus] as [UIView] {
            control.accessibilityLanguage = speechLanguage
        }
        voicePanel.refreshDisplayLanguage()
        candidatePanel.refreshDisplayLanguage()
        return true
    }

    private var isKeyboardVisible = false
    private var visibleSince: Date?
    private var isDiagnosticsActive = false

    deinit {
        backspaceTimer?.invalidate()
        if isDiagnosticsActive {
            CrashDiagnostics.markInactive()
            isDiagnosticsActive = false
        }
    }

    private func startStandbyDictation(in standby: VoiceHandoff.Standby, document source: UUID, refreshUI: Bool = true) -> Bool {
        guard endingStandby?.id != standby.id else { return false }
        let now = Date()
        do {
            // The shared command writer returns the same ID while one request is alive.
            let recording: UUID
            if let pending = VoiceHandoff.pendingStart(in: standby) {
                guard VoiceDelivery.origin(for: pending) == source else {
                    reportVoice(L10n.text("已有录音启动请求，请稍候。", "A recording has already been requested. Please wait."), in: source)
                    return false
                }
                recording = pending
            } else { recording = try VoiceHandoff.requestStart(in: standby) }
            guard VoiceDelivery.bind(recording, to: source) == source else {
                reportVoice(L10n.text("另一输入框正在请求录音。", "Another text field is requesting a recording."), in: source)
                return false
            }
            voiceLaunchCheck?.cancel()
            startingVoice = (recording, source, now.addingTimeInterval(VoiceHandoff.startRequestLifetime))
            waitingForVoice = (recording, source)
            resultWaitBegan = nil
            if refreshUI { updateVoiceHandoff() }
            return true
        } catch {
            reportVoice(L10n.text("未能请求录音，请再点麦克风。", "Couldn’t request recording. Tap the microphone again."), in: source)
            return false
        }
    }

    private func reportVoice(_ message: @autoclosure @escaping () -> String, in document: UUID?) {
        voiceMessage = (message, document, Date().addingTimeInterval(16))
        if document == nil || document == currentDocumentID {
            UIAccessibility.post(notification: .announcement, argument: message())
        }
        updateVoiceHandoff()
    }

    private func requestVoiceURL(retrying: Bool = false) -> URL? {
        guard hasFullAccess else {
            reportVoice(L10n.text("请在系统设置中为 YaH 键盘开启「允许完全访问」。", "Turn on Allow Full Access for the YaH keyboard in Settings."), in: currentDocumentID)
            return nil
        }
        guard let document = currentDocumentID, viewIfLoaded?.window != nil else {
            reportVoice(L10n.text("请先点按输入框，再开始语音输入。", "Tap a text field before starting dictation."), in: nil)
            return nil
        }
        guard textDocumentProxy.isSecureTextEntry != true else {
            reportVoice(L10n.text("密码输入框不支持语音输入。", "Dictation is unavailable in password fields."), in: document)
            return nil
        }
        let now = Date()
        guard VoiceHandoff.activeRecording() == nil else { updateVoiceHandoff(); return nil }
        if let startingVoice, startingVoice.expires > now { return nil }
        if let retryingVoice, retryingVoice.until > now { return nil }
        closeCandidates()
        voiceMessage = nil
        let standby = VoiceHandoff.standby()
        if retrying {
            guard let recording = VoiceHandoff.recovery()?.recording else {
                reportVoice(L10n.text("这段录音已过期，请重新录音。", "This recording has expired. Please record again."), in: document)
                return nil
            }
            if let standby {
                do {
                    try VoiceHandoff.requestRetry(in: standby, recording: recording)
                    if waitingForVoice?.recording == recording { waitingForVoice = nil; resultWaitBegan = nil }
                    retryingVoice = (recording, document, now.addingTimeInterval(VoiceHandoff.startRequestLifetime))
                    updateVoiceHandoff()
                } catch { reportVoice(L10n.text("未能请求本机重试，请再点一次。", "Couldn’t request an on-device retry. Tap again."), in: document) }
                return nil
            }
            scheduleVoiceLaunchCheck()
            return URL(string: "\(VoiceHandoff.urlScheme)://resume/")!
                .appendingPathComponent(recording.uuidString)
                .appendingPathComponent(VoiceHandoff.keyboardTicket()?.uuidString ?? "setup")
        }
        if let standby {
            let age = String(format: "%.2f", Date().timeIntervalSince(standby.updated))
            VoiceDebugLog.info("KB", "mic tap -> standby active (hbAge=\(age)s), requesting start")
            if startStandbyDictation(in: standby, document: document),
               let armed = VoiceHandoff.pendingArmedStart(for: standby),
               VoiceHandoff.consumeArmedStart(armed.launchID, in: standby) != nil {
                VoiceDelivery.clearArmedOrigin(armed.launchID)
            }
            return nil
        }
        VoiceDebugLog.info("KB", "mic tap -> no standby, launching host app (hint=\(hostBundleIDHint() ?? "nil"))")
        let launchID = UUID()
        do {
            try VoiceDelivery.saveArmedOrigin(launchID: launchID, document: document)
            try VoiceHandoff.rememberStandbyLaunch(id: launchID)
        } catch {
            VoiceDelivery.clearArmedOrigin(launchID)
            reportVoice(L10n.text("无法准备语音待机，请重试。", "Couldn’t prepare dictation standby. Try again."), in: document)
            return nil
        }
        standbyLaunch = (launchID, now.addingTimeInterval(30))
        singleSource = (document, now)
        scheduleVoiceLaunchCheck()
        let base = URL(string: "\(VoiceHandoff.urlScheme)://standby/")!
            .appendingPathComponent(launchID.uuidString)
            .appendingPathComponent(VoiceHandoff.keyboardTicket()?.uuidString ?? "setup")
        guard let host = hostBundleIDHint(), var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        components.queryItems = [URLQueryItem(name: "host", value: host)]
        return components.url ?? base
    }

    /// Best-effort read of the host app's bundle ID. Uses `_hostBundleID` on iOS <= 26.3 and
    /// the `+load` arbiter `PID -> Bundle ID` cache on iOS 26.4+. Absent, null, or YaH-owned values are nil.
    private func hostBundleIDHint() -> String? {
        let key = "_hostBundleID"
        if let parent, parent.responds(to: NSSelectorFromString(key)),
           let id = parent.value(forKey: key) as? String,
           !id.isEmpty, id != "<null>", !VoiceHandoff.ownsBundleIdentifier(id) {
            return id
        }
        if let parent, let pid = (parent.value(forKey: "_hostPID") as? NSNumber)?.int32Value, pid > 0 {
            if let cls = NSClassFromString("YahArbiterHostCache") as? NSObject.Type {
                let lookupSel = NSSelectorFromString("bundleIDForPID:")
                let summarySel = NSSelectorFromString("debugSummary")
                let summary = cls.responds(to: summarySel)
                    ? (cls.perform(summarySel)?.takeUnretainedValue() as? String ?? "nil")
                    : "no_summary"
                if cls.responds(to: lookupSel),
                   let cached = cls.perform(lookupSel, with: NSNumber(value: pid))?.takeUnretainedValue() as? String,
                   !cached.isEmpty, !VoiceHandoff.ownsBundleIdentifier(cached) {
                    VoiceDebugLog.info("KB", "arbiter hit hostPID=\(pid) bundle=\(cached) (\(summary))")
                    return cached
                }
                VoiceDebugLog.info("KB", "arbiter miss hostPID=\(pid) (\(summary))")
            }
        }
        return nil
    }

    private func scheduleVoiceLaunchCheck() {
        voiceRefresh.schedule(active: true)
        voiceLaunchCheck?.cancel()
        voiceLaunchCheck = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.showLaunchFallback()
        }
    }

    private func showLaunchFallback() {
        guard viewIfLoaded?.window != nil, VoiceHandoff.activeRecording() == nil,
              VoiceHandoff.standby() == nil, startingVoice == nil else { return }
        voiceLaunchCheck?.cancel()
        if let launch = standbyLaunch {
            if VoiceHandoff.failure(for: launch.id) != nil {
                updateVoiceHandoff()
                return
            }
            VoiceHandoff.cancelStandbyLaunch(launch.id)
            VoiceDelivery.clearArmedOrigin(launch.id)
            standbyLaunch = nil
            singleSource = nil
        }
        reportVoice(L10n.text("无法打开 YaH，请先打开 YaH 开启语音待机。", "Couldn’t open YaH. Open YaH to turn on dictation standby."), in: currentDocumentID)
    }

    private func openVoice(retrying: Bool = false) {
        guard let url = requestVoiceURL(retrying: retrying) else { return }
        guard let context = extensionContext else { showLaunchFallback(); return }
        context.open(url) { [weak self] accepted in
            if !accepted { DispatchQueue.main.async { self?.showLaunchFallback() } }
        }
    }

    private func endStandby() {
        guard hasFullAccess, let standby = VoiceHandoff.standby(), endingStandby?.id != standby.id else { return }
        do {
            try VoiceHandoff.requestStandbyEnd(standby)
            endingStandby = (standby.id, currentDocumentID, Date().addingTimeInterval(VoiceHandoff.startRequestLifetime))
            updateVoiceHandoff()
        } catch { reportVoice(L10n.text("未能结束连续听写，请重试。", "Couldn’t end continuous dictation. Try again."), in: currentDocumentID) }
    }

    private let settingsButton = UIButton(type: .system)
    private let settingsPanel = KeyboardSettingsPanel()
    private let expandCandidates = UIButton(type: .system)
    private lazy var candidatePanel = CandidatePanel(fetch: { [weak self] start, limit in
        self?.composition.expandedChoices(startingAt: start, limit: limit) ?? []
    }, pick: { [weak self] index in
        guard let self else { return }
        closeCandidates()
        if let text = composition.selectExpanded(at: index) { commitTypedText(text) }
        refresh()
    })

    private let rows = UIStackView()

    private static let background = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : .systemGray5 }
    private static let keyColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.29, alpha: 1) : .white }
    private static let controlColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.29, alpha: 1) : .systemGray3 }
    private static let accentKey = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.96, alpha: 1) : .label }
    private static let accentInk = UIColor { $0.userInterfaceStyle == .dark ? .black : .white }
    private static let preferredCandidateFill = UIColor { traits in
        YahTheme.accentUIColor.resolvedColor(with: traits)
            .withAlphaComponent(traits.userInterfaceStyle == .dark ? 0.20 : 0.12)
    }

    private func closeCandidates() {
        guard !candidatePanel.isHidden else { return }
        candidatePanel.dismiss()
        rows.isHidden = !voicePanel.isHidden || !settingsPanel.isHidden
        updateCandidateToggle()
    }

    private func closeSettings() {
        guard !settingsPanel.isHidden else { return }
        settingsPanel.isHidden = true
        settingsPanel.resetToRoot()
        rows.isHidden = !voicePanel.isHidden || !candidatePanel.isHidden
        updateSettingsToggle()
    }

    private static let settingsOpenImage = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
    private static let settingsClosedImage = UIImage(systemName: "square.grid.2x2", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
    private static let candidatesClosedImage = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
    private static let candidatesOpenImage = UIImage(systemName: "chevron.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))

    private func updateSettingsToggle() {
        settingsButton.isHidden = !composition.spelling.isEmpty
        let open = !settingsPanel.isHidden
        settingsButton.accessibilityLabel = open ? L10n.text("收起设置", "Close Settings") : L10n.text("键盘设置", "Keyboard Settings")
        settingsButton.setImage(open ? Self.settingsOpenImage : Self.settingsClosedImage, for: .normal)
        settingsButton.tintColor = open ? YahTheme.accentUIColor : .label
        updateQuickPunctuationVisibility()
    }

    private func updateCandidateToggle() {
        expandCandidates.isHidden = composition.spelling.isEmpty
        let closed = candidatePanel.isHidden
        expandCandidates.accessibilityLabel = closed ? L10n.text("展开候选", "Expand Candidates") : L10n.text("收起候选", "Collapse Candidates")
        expandCandidates.setImage(closed ? Self.candidatesClosedImage : Self.candidatesOpenImage, for: .normal)
        expandCandidates.tintColor = .secondaryLabel
    }

    private func updateVoiceVisibility() {
        let isComposing = !composition.spelling.isEmpty
        voiceLink.view.isHidden = isComposing
        insertVoice.isHidden = isComposing || !canInsertVoice
        voiceStatusRow.isHidden = isComposing || voiceStatus.isHidden
        updateQuickPunctuationVisibility()
        updateKeyboardHeight()
    }

    private enum Scheme: String, CaseIterable {
        case full = "rime_ice", nine = "yah_t9", xiaohe = "yah_xiaohe", ziranma = "yah_ziranma"
        var title: String {
            switch self {
            case .full: return L10n.text("全拼", "Full Pinyin")
            case .nine: return L10n.text("九宫格", "9-Key Pinyin")
            case .xiaohe: return L10n.text("小鹤双拼", "Xiaohe Double Pinyin")
            case .ziranma: return L10n.text("自然码双拼", "Ziranma Double Pinyin")
            }
        }
    }
    private static let appGroupSuite = "group.local.yah.voice"
    private static let sharedDefaults = L10n.sharedDefaults
    private static let pinyinTypoCorrectionKey = "pinyinTypoCorrection"
    private var activeRimeSchemaID: String?
    private var communityLibrary: CommunitySchemes?
    private var communityID: String?
    private var scheme = Scheme.full

    private var isPinyinTypoCorrectionEnabled: Bool {
        Self.sharedDefaults?.bool(forKey: Self.pinyinTypoCorrectionKey) ?? false
    }

    private func effectiveRimeSchemaID(for scheme: Scheme) -> String {
        if scheme == .full, isPinyinTypoCorrectionEnabled {
            return "yah_pinyin_correction"
        }
        return scheme.rawValue
    }
    private var schemeTitle: String {
        communityLibrary?.schemes.first(where: { $0.id == communityID })?.name ?? scheme.title
    }
    private var outputForm = RimeOutputForm.preferred()
    private var effectiveOutputForm: RimeOutputForm {
        communityID == nil || outputForm == .simplified ? outputForm : .traditional
    }
    private enum KeyPage {
        case letters, numbers, symbols

        var keyTitle: String {
            switch self {
            case .letters: return "ABC"
            case .numbers: return "123"
            case .symbols: return L10n.text("符号", "Symbols")
            }
        }
    }

    private var secureEntry: Bool { textDocumentProxy.isSecureTextEntry ?? false }
    private var nineKeys: Bool { communityID == nil && scheme == .nine && !english && page == .letters && !secureEntry }
    private let groups = ["ABC", "DEF", "GHI", "JKL", "MNO", "PQRS", "TUV", "WXYZ"]
    private var english = false {
        didSet {
            englishShiftOverride = nil
            englishTyping.clear()
        }
    }
    private let englishTyping = EnglishTyping()
    private var englishShiftOverride: Bool?
    private var englishShifted = false
    private weak var englishShiftKey: UIButton?
    private var englishLetterKeys: [(letter: Character, key: UIButton)] = []
    private weak var chineseShiftKey: UIButton?
    private var chineseLetterKeys: [(letter: Character, key: UIButton)] = []
    private var candidateButtonPool: [CandidateStripButton] = []
    private struct FontCacheKey: Hashable {
        let style: KeyStyle
        let fontLevel: KeyboardAppearance.Level
        let sizeCategory: UIContentSizeCategory
    }
    private var cachedKeyFonts: [FontCacheKey: UIFont] = [:]
    private var page: KeyPage = .letters
    private var shifted = false
    private var field: UIKeyboardType?
    private var fieldIsSecure = false
    private var document: UUID?
    private var enterKey: UIButton?

    override func viewDidLoad() {
        super.viewDidLoad()
        CrashDiagnostics.install(process: .keyboard)
        isDiagnosticsActive = true
        VoiceDelivery.prune()
        if UserDefaults.standard.bool(forKey: Self.contextPreference) { enableContextualRanking() }
        let sharedScheme = Self.sharedDefaults?.string(forKey: "scheme")
        let initialScheme = (sharedScheme ?? UserDefaults.standard.string(forKey: "scheme"))
            .flatMap(Scheme.init(rawValue:)) ?? .full
        let initialSchemaID = effectiveRimeSchemaID(for: initialScheme)
        if composition.useSchema(initialSchemaID) {
            scheme = initialScheme
            activeRimeSchemaID = initialSchemaID
        } else {
            activeRimeSchemaID = Scheme.full.rawValue
        }
        VoiceDebugLog.info("KB", "viewDidLoad scheme=\(scheme.rawValue) activeSchema=\(activeRimeSchemaID ?? "nil") fullAccess=\(hasFullAccess)")
        composition.setOutputForm(outputForm)
        view.backgroundColor = Self.background
        let stack = UIStackView()
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let guide = view.safeAreaLayoutGuide
        let preferredHeight = view.heightAnchor.constraint(equalToConstant: preferredKeyboardHeight)
        keyboardHeight = preferredHeight
        candidatePanel.wordFont = keyFont(.candidate)
        preferredHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([preferredHeight,
            stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -2),
            stack.topAnchor.constraint(equalTo: guide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -2)])

        spelling.font = .preferredFont(forTextStyle: .caption1)
        spelling.adjustsFontForContentSizeCategory = true
        spelling.textColor = .secondaryLabel
        spelling.lineBreakMode = .byTruncatingHead
        spelling.setContentHuggingPriority(.required, for: .vertical)
        let header = UIStackView(arrangedSubviews: [spelling])
        candidateHeader = header
        header.axis = .vertical
        header.isLayoutMarginsRelativeArrangement = true
        header.layoutMargins = UIEdgeInsets(top: 0, left: 4, bottom: 0, right: 2)
        header.setContentHuggingPriority(UILayoutPriority(1), for: .horizontal)
        header.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let scroll = candidateScroll
        // The toolbar is a single opaque keyboard row. System scroll-edge glass can obscure
        // the candidate glyphs on iOS 26 even when the content fits on one line.
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.backgroundColor = Self.background
        scroll.clipsToBounds = true
        scroll.setContentHuggingPriority(UILayoutPriority(1), for: .horizontal)
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if #available(iOS 26.0, *) {
            scroll.topEdgeEffect.isHidden = true
            scroll.bottomEdgeEffect.isHidden = true
            scroll.leftEdgeEffect.isHidden = true
            scroll.rightEdgeEffect.isHidden = true
        }
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        let candidateRow = UIStackView(arrangedSubviews: [scroll, expandCandidates])
        candidateRow.spacing = 4
        header.addArrangedSubview(candidateRow)
        suggestions.spacing = 4
        suggestions.axis = .horizontal
        suggestions.alignment = .fill
        suggestions.distribution = .fill
        // The strip must size to its buttons and scroll, never stretch or compress to the frame.
        suggestions.setContentHuggingPriority(.required, for: .horizontal)
        suggestions.setContentCompressionResistancePriority(.required, for: .horizontal)
        scroll.addSubview(suggestions)
        suggestions.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            suggestions.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            suggestions.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            suggestions.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            suggestions.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            suggestions.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor)])
        addChild(voiceLink)
        voiceLink.view.backgroundColor = .clear
        voiceLink.view.setContentHuggingPriority(.required, for: .horizontal)
        voiceLink.view.setContentCompressionResistancePriority(.required, for: .horizontal)
        voiceLink.sizingOptions = .intrinsicContentSize
        insertVoice.setContentHuggingPriority(.required, for: .horizontal)
        insertVoice.setContentCompressionResistancePriority(.required, for: .horizontal)
        insertVoice.addAction(UIAction { [weak self] _ in
            if let item = VoiceHandoff.pending() { self?.insertPendingVoice(item) }
        }, for: .touchUpInside)
        settingsButton.widthAnchor.constraint(equalToConstant: 36).isActive = true
        settingsButton.setContentHuggingPriority(.required, for: .horizontal)
        settingsButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        settingsButton.accessibilityIdentifier = "keyboard-settings-toggle"
        settingsButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if settingsPanel.isHidden {
                closeCandidates()
                rows.isHidden = true
                settingsPanel.isHidden = false
                settingsPanel.resetToRoot()
                refreshSettingsPanel()
                updateSettingsToggle()
            } else {
                closeSettings()
            }
        }, for: .touchUpInside)
        let expandWidth = expandCandidates.widthAnchor.constraint(equalToConstant: 34)
        expandWidth.priority = UILayoutPriority(999)
        expandWidth.isActive = true
        expandCandidates.setContentHuggingPriority(.required, for: .horizontal)
        expandCandidates.setContentCompressionResistancePriority(.required, for: .horizontal)
        expandCandidates.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if candidatePanel.isHidden {
                closeSettings()
                rows.isHidden = true
                candidatePanel.show()
                updateCandidateToggle()
            } else { closeCandidates() }
        }, for: .touchUpInside)
        quickPunctuation.distribution = .fillEqually
        quickPunctuation.isHidden = true
        let toolbar = UIStackView(arrangedSubviews: [settingsButton, header, quickPunctuation, insertVoice, voiceLink.view])
        toolbar.spacing = 4
        toolbar.isLayoutMarginsRelativeArrangement = true
        toolbar.layoutMargins = UIEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        voiceLink.didMove(toParent: self)
        mainToolbar = toolbar
        let toolbarHeight = toolbar.heightAnchor.constraint(equalToConstant: preferredToolbarHeight)
        toolbarHeight.priority = UILayoutPriority(999)
        self.toolbarHeight = toolbarHeight
        toolbarHeight.isActive = true
        stack.addArrangedSubview(toolbar)
        voiceStatus.font = .preferredFont(forTextStyle: .caption1)
        voiceStatus.adjustsFontForContentSizeCategory = true
        voiceStatus.textColor = .secondaryLabel
        voiceStatus.numberOfLines = 2
        voiceStatus.isHidden = true
        voiceStatus.accessibilityIdentifier = "voice-request-status"
        var retryConfig = UIButton.Configuration.tinted()
        retryConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var title = attributes
            title.font = .systemFont(ofSize: 13, weight: .semibold)
            return title
        }
        retryConfig.cornerStyle = .small
        retryConfig.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
        voiceRetry.configuration = retryConfig
        voiceRetry.accessibilityIdentifier = "voice-retry"
        voiceRetry.isHidden = true
        voiceRetry.setContentHuggingPriority(.required, for: .horizontal)
        voiceRetry.setContentCompressionResistancePriority(.required, for: .horizontal)
        voiceRetry.addAction(UIAction { [weak self] _ in self?.openVoice(retrying: true) }, for: .touchUpInside)
        voiceStatusRow.axis = .horizontal
        voiceStatusRow.spacing = 8
        voiceStatusRow.alignment = .center
        voiceStatusRow.isLayoutMarginsRelativeArrangement = true
        voiceStatusRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
        voiceStatusRow.isHidden = true
        voiceStatusRow.addArrangedSubview(voiceStatus)
        voiceStatusRow.addArrangedSubview(voiceRetry)
        stack.addArrangedSubview(voiceStatusRow)
        let statusHeight = voiceStatusRow.heightAnchor.constraint(equalToConstant: 36)
        statusHeight.priority = UILayoutPriority(999)
        statusHeight.isActive = true
        voiceStatusHeightConstraint = statusHeight

        voicePanel.hide()
        voicePanel.onCancel = { [weak self] in self?.cancelActiveVoice() }
        voicePanel.onStop = { [weak self] in self?.stopActiveVoice() }
        voicePanel.onEndStandby = { [weak self] in self?.endStandby() }
        voicePanel.onPanelTap = { [weak self] in self?.stopActiveVoice() }
        voicePanel.onPrimaryAction = { [weak self] in self?.stopActiveVoice() }
        stack.addArrangedSubview(voicePanel)

        settingsPanel.isHidden = true
        settingsPanel.onAction = { [weak self] action in self?.handleSettingsAction(action) }
        stack.addArrangedSubview(settingsPanel)

        rows.axis = .vertical
        rows.distribution = .fillEqually
        stack.addArrangedSubview(rows)
        stack.addArrangedSubview(candidatePanel)
        refreshDisplayLanguage()
        updateField()
    }

    override func paste(itemProviders: [NSItemProvider]) {
        guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
        guard let destination = currentDocumentID else { return }
        _ = provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
            guard let text = object as? String, !text.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self, self.viewIfLoaded?.window != nil,
                      self.currentDocumentID == destination else { return }
                self.finishComposition()
                self.textDocumentProxy.insertText(text)
                self.refresh()
            }
        }
    }

    private func stopActiveVoice() {
        guard textDocumentProxy.isSecureTextEntry != true, let session = VoiceHandoff.activeRecording(), !session.transcribing else {
            updateVoiceHandoff()
            return
        }
        if stoppingVoice?.recording == session.id, let until = stoppingVoice?.until, until > Date() { return }
        if notify_post(session.stopSignal) == NOTIFY_STATUS_OK {
            stoppingVoice = (session.id, Date().addingTimeInterval(2))
            if let document = currentDocumentID {
                let origin = VoiceDelivery.rebind(session.id, to: document) ?? document
                waitingForVoice = (session.id, origin)
                resultWaitBegan = nil
            } else if let origin = VoiceDelivery.origin(for: session.id) {
                waitingForVoice = (session.id, origin)
                resultWaitBegan = nil
            }
        } else { reportVoice(L10n.text("未能请求停止录音，请重试。", "Couldn’t request to stop recording. Try again."), in: currentDocumentID) }
        updateVoiceHandoff()
    }

    private func cancelActiveVoice() {
        if let session = VoiceHandoff.activeRecording(), !session.transcribing {
            VoiceDelivery.markCancelled(session.id)
            _ = notify_post(session.cancelSignal)
        } else if let starting = startingVoice {
            VoiceDelivery.markCancelled(starting.recording)
            VoiceHandoff.clearStart(starting.recording)
        }
        startingVoice = nil
        waitingForVoice = nil
        resultWaitBegan = nil
        stoppingVoice = nil
        updateVoiceHandoff()
    }

    private func maybeAutoStartArmedVoice(in standby: VoiceHandoff.Standby) {
        guard hasFullAccess, isKeyboardVisible, viewIfLoaded?.window != nil,
              textDocumentProxy.isSecureTextEntry != true,
              let document = currentDocumentID,
              let armed = VoiceHandoff.pendingArmedStart(for: standby),
              let origin = VoiceDelivery.armedOrigin(for: armed.launchID) else { return }
        // Host apps may regenerate documentIdentifier after an app switch.
        guard origin.document == document
            || (visibleSince.map { Date().timeIntervalSince($0) <= 5 } ?? false) else { return }
        guard VoiceHandoff.consumeArmedStart(armed.launchID, in: standby) != nil else { return }
        VoiceDelivery.clearArmedOrigin(armed.launchID)
        if standbyLaunch?.id == armed.launchID { standbyLaunch = nil }
        singleSource = nil
        if startStandbyDictation(in: standby, document: document, refreshUI: false),
           let starting = startingVoice {
            autoStartedVoice = (starting.recording, Date())
        }
    }

    private func updateVoiceHandoff() {
        let now = Date()
        let document = currentDocumentID
        if let launch = standbyLaunch {
            if let failure = VoiceHandoff.failure(for: launch.id),
               let document = VoiceDelivery.armedOrigin(for: launch.id)?.document {
                voiceLaunchCheck?.cancel()
                standbyLaunch = nil
                singleSource = nil
                VoiceDelivery.clearArmedOrigin(launch.id)
                voiceMessage = ({ failure }, document, now.addingTimeInterval(16))
            } else if launch.expires <= now {
                VoiceDelivery.clearArmedOrigin(launch.id)
                standbyLaunch = nil
            }
        }
        let session = VoiceHandoff.activeRecording()
        let pending = VoiceHandoff.pending()
        let standby = hasFullAccess ? VoiceHandoff.standby() : nil

        let cancelledSession = session.map { VoiceDelivery.wasCancelled($0.id) } ?? false
        if let session, cancelledSession, !session.transcribing {
            _ = notify_post(session.cancelSignal)
        }
        let visibleSession = cancelledSession ? nil : session

        if let auto = autoStartedVoice {
            let stillActive = visibleSession?.id == auto.recording
                || startingVoice?.recording == auto.recording
                || waitingForVoice?.recording == auto.recording
            if !stillActive || now.timeIntervalSince(auto.startedAt) > 5
                || VoiceHandoff.failure(for: auto.recording) != nil {
                autoStartedVoice = nil
            } else if let document {
                let needsRebind = (startingVoice?.recording == auto.recording && startingVoice?.document != document)
                    || (visibleSession?.id == auto.recording && VoiceDelivery.origin(for: auto.recording) != document)
                    || (waitingForVoice?.recording == auto.recording && waitingForVoice?.document != document)
                if needsRebind {
                    _ = VoiceDelivery.rebind(auto.recording, to: document)
                    if let starting = startingVoice, starting.recording == auto.recording {
                        startingVoice = (auto.recording, document, starting.expires)
                    }
                    if let waiting = waitingForVoice, waiting.recording == auto.recording {
                        waitingForVoice = (auto.recording, document)
                    }
                }
            }
        }

        if let retry = retryingVoice {
            if (visibleSession?.id == retry.recording && visibleSession?.transcribing == true) || pending?.recordingID == retry.recording {
                retryingVoice = nil
            } else if retry.until <= now {
                retryingVoice = nil
                let failure = VoiceHandoff.failure(for: retry.recording)
                voiceMessage = ({
                    failure ?? L10n.text("YaH 未确认本机重试，请再点一次。", "YaH hasn’t confirmed the on-device retry. Tap again.")
                }, retry.document, now.addingTimeInterval(16))
            }
        }
        if visibleSession == nil, retryingVoice == nil, startingVoice == nil, waitingForVoice == nil,
           let standby, let request = VoiceHandoff.pendingStart(in: standby), let document,
           !VoiceDelivery.wasCancelled(request),
           VoiceDelivery.origin(for: request) == document, VoiceHandoff.failure(for: request) == nil,
           pending?.recordingID != request {
            startingVoice = (request, document, now.addingTimeInterval(VoiceHandoff.startRequestLifetime))
            waitingForVoice = (request, document)
        }
        if let session = visibleSession {
            standbyLaunch = nil
            if let source = singleSource {
                if now.timeIntervalSince(source.since) < 120, session.started >= source.since.addingTimeInterval(-1) {
                    _ = VoiceDelivery.bind(session.id, to: source.document)
                }
                singleSource = nil
            }
            if startingVoice?.recording == session.id { startingVoice = nil }
            if let origin = VoiceDelivery.origin(for: session.id) { waitingForVoice = (session.id, origin) }
            resultWaitBegan = nil
            voiceLaunchCheck?.cancel()
        } else if let starting = startingVoice {
            if pending?.recordingID == starting.recording { startingVoice = nil }
            else if let failure = VoiceHandoff.failure(for: starting.recording) {
                startingVoice = nil
                waitingForVoice = nil
                voiceMessage = ({ failure }, starting.document, now.addingTimeInterval(16))
            } else if starting.expires <= now || standby.flatMap({ VoiceHandoff.pendingStart(in: $0) }) != starting.recording {
                startingVoice = nil
                waitingForVoice = nil
                voiceMessage = ({ L10n.text("YaH 未确认启动，请再点麦克风重试。", "YaH hasn’t confirmed recording. Tap the microphone again.") }, starting.document, now.addingTimeInterval(16))
            }
        } else if let waiting = waitingForVoice, pending?.recordingID != waiting.recording {
            if let failure = VoiceHandoff.failure(for: waiting.recording) {
                voiceMessage = ({ failure }, waiting.document, now.addingTimeInterval(16))
                waitingForVoice = nil
                resultWaitBegan = nil
            } else {
                if resultWaitBegan == nil { resultWaitBegan = now }
                if let began = resultWaitBegan, now.timeIntervalSince(began) > 45 {
                    voiceMessage = ({ L10n.text("转写尚未送达，可打开 YaH 查看。", "The transcript hasn’t arrived. Open YaH to check.") }, waiting.document, now.addingTimeInterval(16))
                    waitingForVoice = nil
                    resultWaitBegan = nil
                }
            }
        }
        if let ending = endingStandby {
            if standby?.id != ending.id {
                endingStandby = nil
                voiceMessage = ({ L10n.text("连续听写已结束。", "Continuous dictation has ended.") }, ending.document, now.addingTimeInterval(3))
            } else if ending.until <= now {
                endingStandby = nil
                voiceMessage = ({ L10n.text("YaH 未确认结束，请在方案菜单重试。", "YaH hasn’t confirmed that dictation ended. Try again in Settings.") }, ending.document, now.addingTimeInterval(16))
            }
        }
        if let stopping = stoppingVoice, stopping.recording != visibleSession?.id || stopping.until <= now {
            stoppingVoice = nil
        }
        if let message = voiceMessage, message.until <= now { voiceMessage = nil }

        if visibleSession == nil, session == nil, startingVoice == nil, retryingVoice == nil,
           endingStandby == nil, let standby {
            maybeAutoStartArmedVoice(in: standby)
        }

        var status: String?
        if let ending = endingStandby, ending.document == document { status = L10n.text("正在请求结束连续听写…", "Requesting to end continuous dictation…") }
        else if let retry = retryingVoice, retry.document == document { status = L10n.text("正在请求本机重试…", "Requesting an on-device retry…") }
        else if let starting = startingVoice, starting.document == document { status = L10n.text("正在请求 YaH 开始录音…", "Requesting recording in YaH…") }
        else if let message = voiceMessage, message.document == nil || message.document == document { status = message.text() }
        else if visibleSession == nil, resultWaitBegan != nil, waitingForVoice?.document == document { status = L10n.text("正在等待转写结果…", "Waiting for the transcript…") }

        let ownsStarting = startingVoice?.document == document
        let ownsSession = visibleSession.map { VoiceDelivery.origin(for: $0.id) == document } ?? false
        let ownsWaiting = visibleSession == nil && resultWaitBegan != nil && waitingForVoice?.document == document
        let showVoicePanel = document != nil && textDocumentProxy.isSecureTextEntry != true
            && (ownsStarting || visibleSession != nil || ownsWaiting)

        updateVoiceStandbyIndicator(ready: standby != nil && endingStandby?.id != standby?.id)

        voiceStatus.text = status
        voiceStatus.isHidden = status == nil || showVoicePanel
        updateVoiceVisibility()
        voiceRetry.isHidden = voiceStatus.isHidden || retryingVoice != nil || startingVoice != nil
            || visibleSession != nil || VoiceHandoff.recovery() == nil

        if showVoicePanel {
            closeCandidates()
            closeSettings()
            mainToolbar?.isHidden = true
            rows.isHidden = true
            voicePanel.isHidden = false
            if let s = visibleSession {
                let stopping = stoppingVoice?.recording == s.id
                let capturing = !s.transcribing && !stopping
                let snapshot = capturing ? s.currentPreview : nil
                let levels = snapshot.flatMap { now.timeIntervalSince($0.updated) < 0.6 ? $0.levels : nil }
                let listeningTitle = ownsSession ? L10n.text("再次轻触结束", "Tap again to stop") : L10n.text("轻触结束并输入到此处", "Tap to stop and insert here")
                voicePanel.renderDirect(
                    title: capturing ? listeningTitle : L10n.text("正在识别…", "Transcribing…"),
                    message: ownsSession ? (snapshot?.text ?? "") : "",
                    levels: levels ?? [],
                    mode: capturing ? .listening : .finishing,
                    actionTitle: capturing ? L10n.text("完成", "Done") : nil
                )
            } else if startingVoice != nil {
                voicePanel.renderDirect(
                    title: L10n.text("正在准备麦克风…", "Preparing the microphone…"),
                    message: "",
                    levels: [],
                    mode: .starting,
                    actionTitle: nil
                )
            } else {
                voicePanel.renderDirect(
                    title: L10n.text("正在识别并上屏…", "Transcribing and inserting…"),
                    message: "",
                    levels: [],
                    mode: .finishing,
                    actionTitle: nil
                )
            }
        } else {
            voicePanel.hide()
            mainToolbar?.isHidden = false
            rows.isHidden = !candidatePanel.isHidden || !settingsPanel.isHidden
        }

        // Preview freshness and in-flight commands need a short fallback. Idle
        // standby uses the slow fallback, with Darwin notifications waking it immediately.
        let needsFastRefresh = session != nil || standbyLaunch != nil || startingVoice != nil
            || retryingVoice != nil || stoppingVoice != nil || endingStandby != nil
            || resultWaitBegan != nil
        voiceRefresh.schedule(active: needsFastRefresh, messageExpires: voiceMessage?.until)

        // A newer result from another field can replace the shared latest pointer.
        // Scan the extension's opaque origin IDs only on a field or result change.
        if let document, viewIfLoaded?.window != nil,
           lastDeliveryLookup?.document != document || lastDeliveryLookup?.latest != pending?.id {
            lastDeliveryLookup = (document, pending?.id)
            for recording in VoiceDelivery.recordings(in: document) where recording != visibleSession?.id {
                guard let saved = VoiceHandoff.pending(for: recording), !VoiceDelivery.wasInserted(saved.id) else { continue }
                insertPendingVoice(saved)
            }
        }
        guard let item = pending, visibleSession?.id != item.recordingID || visibleSession == nil,
              !VoiceDelivery.wasInserted(item.id) else { canInsertVoice = false; return }
        let origin = item.recordingID.flatMap(VoiceDelivery.origin)
        if let origin, origin == document, viewIfLoaded?.window != nil {
            insertPendingVoice(item)
            return
        }
        canInsertVoice = origin == nil && document != nil
    }

    private func insertPendingVoice(_ item: VoiceHandoff, explicitlyHere: Bool = false) {
        guard viewIfLoaded?.window != nil, let document = currentDocumentID, item.expires > Date() else { return }
        if !explicitlyHere, let recording = item.recordingID, VoiceDelivery.bind(recording, to: document) != document { return }
        guard VoiceDelivery.claim(item.id) else { canInsertVoice = false; return }
        if waitingForVoice?.recording == item.recordingID { waitingForVoice = nil; resultWaitBegan = nil }
        finishComposition()
        textDocumentProxy.insertText(item.text)
        InputStatisticsStore.record(item.text, as: .voice)
        canInsertVoice = false
        playKeyFeedback()
        refresh()
        updateVoiceHandoff()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if let cls = NSClassFromString("YahArbiterHostCache") as? NSObject.Type {
            let sel = NSSelectorFromString("activateArbiterCheck")
            if cls.responds(to: sel) {
                _ = cls.perform(sel)
            }
        }
        InputStatisticsStore.setSharedSyncEnabled(true)
        InputStatisticsStore.syncPendingToShared()
        CrashDiagnostics.markActive()
        isDiagnosticsActive = true
        resetTransientInteractionState()
        L10n.invalidateCache()
        if refreshDisplayLanguage() { rebuild() }
        let sharedFlickSymbols = KeyboardAppearance.savedFlickSymbols
        if sharedFlickSymbols != appearance.flickSymbols {
            appearance.flickSymbols = sharedFlickSymbols
            rebuild()
        }
        lastDeliveryLookup = nil
        voiceRefresh.start()
        let sharedDefaults = Self.sharedDefaults
        let sharedRevision = sharedDefaults?.integer(forKey: "schemeSelectionRevision") ?? 0
        if let shared = sharedDefaults?.string(forKey: "scheme"),
           sharedRevision != UserDefaults.standard.integer(forKey: "keyboardSharedSchemeRevision"),
           let sharedChoice = Scheme(rawValue: shared),
           switchToBuiltInScheme(sharedChoice) {
            UserDefaults.standard.set(sharedRevision, forKey: "keyboardSharedSchemeRevision")
        }
        restoreCommunityScheme()
        if communityID == nil {
            let desiredSchema = effectiveRimeSchemaID(for: scheme)
            if activeRimeSchemaID != desiredSchema {
                _ = switchToBuiltInScheme(scheme)
            }
        }
        let previousSpelling = composition.spelling
        if YahRimeSession.refreshPersonalLexicon() {
            correctionCache.removeAll()
            edgeTouches.removeAll()
            composition.clear()
            // Reloading stabledb recreates the Rime sessions. Restore pending keystrokes
            // when the keyboard is returning to the same input field.
            if !secureEntry, let document, document == currentDocumentID {
                for letter in previousSpelling { composition.append(letter) }
            }
        }
        updateVoiceHandoff()
        updateField()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isKeyboardVisible = true
        visibleSince = Date()
        Self.sharedDefaults?.set(true, forKey: "yahKeyboardWasActivated")
        updateVoiceHandoff()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        resetTransientInteractionState()
        closeCandidates()
        closeSettings()
        voicePanel.hide()
        isKeyboardVisible = false
        visibleSince = nil
    }

    private func resetTransientInteractionState() {
        keyPreview.dismiss()
        stopBackspaceRepeat()
        clearButtonHighlights(in: view)
    }

    private func clearButtonHighlights(in root: UIView) {
        for subview in root.subviews {
            if let button = subview as? UIButton {
                if button.isTracking {
                    button.cancelTracking(with: nil)
                }
                if button.isHighlighted {
                    button.isHighlighted = false
                    button.updateConfiguration()
                }
            }
            if !subview.subviews.isEmpty {
                clearButtonHighlights(in: subview)
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        InputStatisticsStore.syncNow(disableSharedSyncAfter: true)
        if isDiagnosticsActive {
            CrashDiagnostics.markInactive()
            isDiagnosticsActive = false
        }
        isKeyboardVisible = false
        visibleSince = nil
        contextualRanking?.clear()
        composition.updateContextualOrder(nil)
        closeCandidates()
        closeSettings()
        voiceLaunchCheck?.cancel()
        voiceLaunchCheck = nil
        voiceRefresh.stop()
        voicePanel.hide()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        VoiceDebugLog.warning("KB", "didReceiveMemoryWarning visible=\(isKeyboardVisible) composing=\(!composition.spelling.isEmpty)")
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        updateField()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        if english {
            englishShiftOverride = nil
            updateField()
        }
    }

    // UIKit can return nil while attaching a host, although the SDK imports this getter as UUID.
    private var currentDocumentID: UUID? {
        let getter = #selector(getter: UITextDocumentProxy.documentIdentifier)
        return (textDocumentProxy as AnyObject).perform(getter)?.takeUnretainedValue() as? UUID
    }

    private func updateField() {
        let kind = textDocumentProxy.keyboardType ?? .default
        let id = currentDocumentID
        let secure = secureEntry
        // Secure can toggle on the same document (e.g. show/hide password), so it
        // must be part of the field identity: pending pinyin is dropped, never
        // carried into (or committed into) a password field, and the layout is
        // rebuilt because nine-key and flick-letter keys depend on it.
        if field != kind || document != id || fieldIsSecure != secure {
            updateVoiceHandoff()
            composition.clear()
            edgeTouches.removeAll()
            field = kind
            fieldIsSecure = secure
            document = id
            english = [.emailAddress, .URL, .asciiCapable].contains(kind)
            page = isNumericField ? .numbers : .letters
            shifted = false
            rebuild()
        }
        refresh()
    }

    private func restoreCommunityScheme() {
        let latest = CommunitySchemes.installed()
        let saved = UserDefaults.standard.string(forKey: "communitySchema")
        if latest?.revision == communityLibrary?.revision && saved == communityID { return }
        communityLibrary = latest
        if let saved, latest?.schemes.contains(where: { $0.id == saved }) == true,
           activateCommunity(saved) { rebuild(); return }
        if communityID != nil || saved != nil {
            if !switchToBuiltInScheme(scheme) {
                let targetSchema = effectiveRimeSchemaID(for: scheme)
                activeRimeSchemaID = targetSchema
                communityID = nil
                composition.setOutputForm(outputForm)
                UserDefaults.standard.removeObject(forKey: "communitySchema")
            }
            rebuild()
        }
    }

    @discardableResult
    private func switchToBuiltInScheme(_ target: Scheme, resetPage: Bool = false) -> Bool {
        let targetSchema = effectiveRimeSchemaID(for: target)
        guard YahRimeSession.configure(), composition.useSchema(targetSchema) else { return false }
        scheme = target
        activeRimeSchemaID = targetSchema
        communityID = nil
        UserDefaults.standard.removeObject(forKey: "communitySchema")
        correctionSchemaID = nil
        correctionCache.removeAll()
        edgeTouches.removeAll()
        if resetPage {
            english = false
            page = .letters
            shifted = false
        }
        composition.setOutputForm(outputForm)
        return true
    }

    private func activateCommunity(_ id: String) -> Bool {
        guard let library = communityLibrary, let data = try? library.directory(),
              YahRimeSession.configure(community: data), composition.useSchema(id) else { return false }
        correctionCache.removeAll()
        edgeTouches.removeAll()
        communityID = id
        english = false
        page = .letters
        shifted = false
        composition.setOutputForm(outputForm)
        UserDefaults.standard.set(id, forKey: "communitySchema")
        return true
    }

    private enum KeyLayout { case compact, tablet, wide }

    private var renderedKeyLayout: KeyLayout?
    private var keyLayout: KeyLayout {
        let width = view.bounds.width - view.safeAreaInsets.left - view.safeAreaInsets.right
        let pad = traitCollection.userInterfaceIdiom == .pad
        if width >= 900 || (!pad && traitCollection.verticalSizeClass == .compact && width >= 700) {
            return .wide
        }
        return pad && width >= 600 ? .tablet : .compact
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if renderedKeyLayout != keyLayout {
            rebuild()
            refresh()
        }
    }

    private func navigationKeys() -> UIStackView {
        let keys = UIStackView()
        keys.distribution = .fillEqually
        for (title, description, offset) in [("←", L10n.text("光标左移", "Move Cursor Left"), -1), ("Tab", L10n.text("制表符", "Tab"), 0), ("→", L10n.text("光标右移", "Move Cursor Right"), 1)] {
            let cap = button(title, style: .control) { keyboard in
                keyboard.finishComposition()
                if offset == 0 { keyboard.commitTypedText("\t") }
                else { keyboard.adjustCaret(by: offset) }
            }
            cap.accessibilityLabel = description
            keys.addArrangedSubview(cap)
        }
        return keys
    }

    private func wideNineRow(_ index: Int, letters: UIStackView) -> UIStackView {
        let digits = ["123", "456", "789", ".0="][index]
        let symbols = ["+-", "×÷", "，。", "（）"][index]
        let numbers = UIStackView()
        let operators = UIStackView()
        for (group, text) in [(numbers, digits), (operators, symbols)] {
            group.distribution = .fillEqually
            for value in text {
                let cap = button(String(value), style: group === numbers ? .letter : .control) { keyboard in
                    keyboard.finishComposition()
                    keyboard.commitTypedText(String(value))
                }
                cap.accessibilityLabel = (value.isNumber ? L10n.text("数字 ", "Number ") : L10n.text("符号 ", "Symbol ")) + String(value)
                group.addArrangedSubview(cap)
            }
        }
        let row = UIStackView(arrangedSubviews: [numbers, operators, letters])
        row.spacing = 8
        numbers.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.30).isActive = true
        operators.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.20).isActive = true
        return row
    }

    private var isNumericField: Bool {
        Self.isNumericKeyboard(field ?? .default)
    }

    private static func isNumericKeyboard(_ kind: UIKeyboardType) -> Bool {
        [.numberPad, .decimalPad, .numbersAndPunctuation, .phonePad, .asciiCapableNumberPad].contains(kind)
    }

    private var usesASCIIPunctuation: Bool { english || isNumericField }

    private func keyLines() -> [String] {
        switch page {
        case .letters: return nineKeys ? ["123", "456", "789"] : ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        case .numbers:
            return usesASCIIPunctuation ? ["1234567890", "-/:~()@'\"_", ".,?!;&"]
                : ["1234567890", "-/：～（）…@“”", "。，、？！."]
        case .symbols:
            return usesASCIIPunctuation ? ["_|\\%+-×÷=:", "[]{}<>#$&*", "`~^@;\""]
                : ["_—；|%+-×÷=", "【】{}《》#$&·", "「」<>^*"]
        }
    }

    private func pageKey(_ target: KeyPage, style: KeyStyle = .control) -> UIButton {
        let cap = button(target.keyTitle, style: style) {
            $0.showPage(target)
        }
        switch target {
        case .letters:
            cap.accessibilityIdentifier = "ABC"
            cap.configuration?.title = nil
            cap.configuration?.image = UIImage(systemName: "arrow.left")
            cap.accessibilityLabel = L10n.text("返回输入键盘", "Back to Typing Keyboard")
        case .numbers:
            cap.accessibilityIdentifier = "123"
            cap.accessibilityLabel = L10n.text("切换到数字键盘", "Switch to Number Keyboard")
        case .symbols:
            cap.accessibilityIdentifier = "keyboard-symbols"
            cap.accessibilityLabel = L10n.text("切换到符号键盘", "Switch to Symbol Keyboard")
        }
        return cap
    }

    private func showPage(_ target: KeyPage) {
        if !isEnteringCode { finishComposition() }
        page = target
        shifted = false
        englishShiftOverride = nil
        rebuild()
    }

    private func updateQuickPunctuationVisibility() {
        let show = page != .letters && composition.spelling.isEmpty && settingsPanel.isHidden && !canInsertVoice
        quickPunctuation.isHidden = !show
        candidateHeader?.isHidden = show
    }

    private func rebuildQuickPunctuation() {
        quickPunctuation.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard page != .letters else { return }
        let shortcuts = usesASCIIPunctuation ? ["?", "#", "%", "&", "+", "…"] : ["？", "#", "%", "……", "《", "》"]
        for symbol in shortcuts {
            let cap = button(symbol) { $0.insertLiteral(symbol) }
            cap.accessibilityLabel = L10n.text("快捷符号 \(symbol)", "Quick Symbol \(symbol)")
            cap.accessibilityLanguage = L10n.language.rawValue
            cap.accessibilityIdentifier = "quick-punctuation-\(symbol)"
            // These buttons share the available width, like the keys below them.
            cap.setContentHuggingPriority(.defaultLow, for: .horizontal)
            cap.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cap.configuration?.contentInsets = .zero
            quickPunctuation.addArrangedSubview(cap)
        }
        let close = button("") { $0.showPage(.letters) }
        close.configuration?.image = UIImage(systemName: "xmark")
        close.configuration?.contentInsets = .zero
        close.setContentHuggingPriority(.defaultLow, for: .horizontal)
        close.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        close.accessibilityLabel = L10n.text("关闭数字和符号键盘", "Close Numbers and Symbols")
        close.accessibilityLanguage = L10n.language.rawValue
        close.accessibilityIdentifier = "close-quick-punctuation"
        quickPunctuation.addArrangedSubview(close)
    }

    private func rebuild() {
        keyPreview.cancelTracking()
        stopBackspaceRepeat()
        let layout = keyLayout
        renderedKeyLayout = layout
        let wideNine = nineKeys && layout == .wide
        let hasLetters = page == .letters
        letterKeys.removeAll(keepingCapacity: true)
        englishLetterKeys.removeAll(keepingCapacity: true)
        englishShiftKey = nil
        chineseLetterKeys.removeAll(keepingCapacity: true)
        chineseShiftKey = nil
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        rebuildQuickPunctuation()
        var lines = keyLines()
        if hasLetters && !nineKeys && traitCollection.userInterfaceIdiom == .pad && layout == .wide {
            lines.insert("1234567890", at: 0)
        }
        if let communityID, hasLetters, !english,
           let alphabet = communityLibrary?.schemes.first(where: { $0.id == communityID })?.alphabet {
            var visible = Set(lines.joined())
            // Expose additional codes, including uppercase letters and punctuation, in schema order.
            let extra = alphabet.filter { $0.isASCII && !$0.isWhitespace && visible.insert($0).inserted }
            var start = extra.startIndex
            var extraRows: [String] = []
            while start < extra.endIndex {
                let end = extra.index(start, offsetBy: 10, limitedBy: extra.endIndex) ?? extra.endIndex
                extraRows.append(String(extra[start..<end]))
                start = end
            }
            lines.insert(contentsOf: extraRows, at: 0)
        }
        for (index, line) in lines.enumerated() {
            let row = UIStackView()
            let keysRow = UIStackView()
            keysRow.distribution = .fillEqually
            keysRow.setContentHuggingPriority(UILayoutPriority(1), for: .horizontal)
            let last = index == lines.count - 1
            var leading: UIView?
            var trailing: UIView?
            if last && !hasLetters {
                leading = pageKey(page == .numbers ? .symbols : .numbers)
            } else if last && !nineKeys {
                let shift = button("⇧", style: .control) {
                    if $0.english {
                        $0.englishShiftOverride = !$0.englishShifted
                    } else {
                        $0.shifted.toggle()
                        $0.refreshChineseShiftState()
                    }
                }
                shift.configuration?.title = nil
                shift.accessibilityLabel = L10n.text("上档", "Shift")
                shift.accessibilityIdentifier = "keyboard-shift"
                if english { englishShiftKey = shift } else if hasLetters { chineseShiftKey = shift }
                setShiftAppearance(shift, active: shifted)
                leading = shift
            } else if line == "asdfghjkl" && hasLetters && layout == .compact {
                leading = UIView()
            }
            for key in line {
                if nineKeys, let digit = key.wholeNumberValue {
                    if digit == 1 {
                        keysRow.addArrangedSubview(button(L10n.text("分词", "Split"), style: .control) {
                            if !$0.composition.spelling.isEmpty { $0.composition.append("'") }
                        })
                    } else {
                        let code = Character(UnicodeScalar(65 + digit - 2)!)
                        keysRow.addArrangedSubview(letterButton(title: groups[digit - 2], code: code))
                    }
                    continue
                }
                if english && hasLetters && key.isLetter {
                    let cap = button(String(key), style: .letter, previewsLetter: true) { keyboard in
                        let text = keyboard.englishShifted ? String(key).uppercased() : String(key)
                        keyboard.englishShiftOverride = nil
                        keyboard.insertLiteral(text)
                    }
                    englishLetterKeys.append((key, cap))
                    addFlickSymbol(to: cap, letter: key)
                    keysRow.addArrangedSubview(cap)
                    continue
                }
                if communityID == nil && !english && !secureEntry && hasLetters && key.isLetter {
                    let value = shifted ? String(key).uppercased() : String(key)
                    let cap = letterButton(title: value, code: key)
                    chineseLetterKeys.append((key, cap))
                    addFlickSymbol(to: cap, letter: key)
                    keysRow.addArrangedSubview(cap)
                    continue
                }
                let value = shifted && hasLetters ? String(key).uppercased() : String(key)
                let cap = button(value, style: .letter, previewsLetter: hasLetters && key.isLetter) { keyboard in
                    let current = keyboard.shifted && hasLetters ? String(key).uppercased() : String(key)
                    // Password and other secure fields take every keystroke literally:
                    // pinyin composition and Rime lookups never run there.
                    if !keyboard.secureEntry, hasLetters && !keyboard.english && (keyboard.communityID != nil || keyboard.shifted) {
                        if let commit = keyboard.composition.appendCommunity(Character(current)) { keyboard.commitTypedText(commit) }
                    } else if !keyboard.secureEntry, hasLetters && !keyboard.english && key.isLetter {
                        keyboard.composition.append(key)
                    } else {
                        keyboard.insertLiteral(current)
                    }
                    if keyboard.shifted {
                        keyboard.shifted = false
                        keyboard.refreshChineseShiftState()
                    }
                }
                if hasLetters && key.isLetter { chineseLetterKeys.append((key, cap)) }
                if hasLetters { addFlickSymbol(to: cap, letter: key) }
                keysRow.addArrangedSubview(cap)
            }
            if last && !nineKeys {
                let delete = backspaceButton()
                delete.configuration?.title = nil
                delete.configuration?.image = UIImage(systemName: "delete.left")
                trailing = delete
            }
            if let leading, !(leading is UIButton) { trailing = UIView() }
            let insetControls = layout == .compact && last && !nineKeys
            let leftGap = insetControls ? UIView() : nil
            let rightGap = insetControls ? UIView() : nil
            for item in [leading, leftGap, keysRow, rightGap, trailing].compactMap({ $0 }) {
                row.addArrangedSubview(item)
                if item !== keysRow {
                    let fraction: CGFloat = item is UIButton ? (insetControls ? 0.12 : 0.14)
                        : (insetControls ? 0.03 : 0.05)
                    item.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: fraction).isActive = true
                }
            }
            rows.addArrangedSubview(wideNine ? wideNineRow(index, letters: row) : row)
        }
        if wideNine { rows.addArrangedSubview(wideNineRow(3, letters: navigationKeys())) }
        rebuildControls(layout: layout, wideNine: wideNine)
        refreshEnglishKeyCase()
    }

    private func setShiftAppearance(_ key: UIButton, active: Bool) {
        key.configuration?.image = UIImage(systemName: active ? "shift.fill" : "shift")
        key.accessibilityTraits = active ? [.button, .selected] : .button
    }

    private func refreshChineseShiftState() {
        guard !english, page == .letters, !nineKeys else { return }
        if let chineseShiftKey {
            let traits: UIAccessibilityTraits = shifted ? [.button, .selected] : .button
            if chineseShiftKey.accessibilityTraits != traits {
                setShiftAppearance(chineseShiftKey, active: shifted)
            }
        }
        for (letter, key) in chineseLetterKeys {
            let title = shifted ? String(letter).uppercased() : String(letter)
            if key.configuration?.title != title { key.configuration?.title = title }
        }
    }

    private var isCodeLikeASCIIField: Bool {
        (textDocumentProxy.keyboardType ?? .default) == .asciiCapable
            && textDocumentProxy.autocorrectionType == .no
            && textDocumentProxy.spellCheckingType == .no
    }

    private var allowsEnglishTypingAssistance: Bool {
        guard english, page == .letters, !secureEntry else { return false }
        let kind = textDocumentProxy.keyboardType ?? .default
        return kind != .emailAddress && kind != .URL && !Self.isNumericKeyboard(kind) && !isCodeLikeASCIIField
    }

    private func refreshEnglishKeyCase() {
        guard let englishShiftKey else { return }
        let before = textDocumentProxy.documentContextBeforeInput ?? (textDocumentProxy.hasText ? nil : "")
        let enabled = englishShiftOverride ?? (allowsEnglishTypingAssistance && EnglishTyping.shouldCapitalize(
            textDocumentProxy.autocapitalizationType ?? .sentences,
            before: before
        ))
        englishShifted = enabled
        let traits: UIAccessibilityTraits = enabled ? [.button, .selected] : .button
        if englishShiftKey.accessibilityTraits != traits { setShiftAppearance(englishShiftKey, active: enabled) }
        for (letter, key) in englishLetterKeys {
            let title = enabled ? String(letter).uppercased() : String(letter)
            if key.configuration?.title != title { key.configuration?.title = title }
        }
    }

    private func rebuildControls(layout: KeyLayout, wideNine: Bool) {
        let controls = UIStackView()
        var compactWidths: [(UIButton, CGFloat)] = []
        if needsInputModeSwitchKey {
            let globe = styledButton("", style: .control)
            globe.configuration?.image = UIImage(systemName: "globe")
            globe.accessibilityLabel = L10n.text("切换键盘", "Switch Keyboard")
            globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
            controls.addArrangedSubview(globe)
            compactWidths.append((globe, 0.12))
        }
        let switching = pageKey(page == .letters ? .numbers : .letters)
        controls.addArrangedSubview(switching)
        compactWidths.append((switching, page == .letters ? 0.18 : 0.14))
        if page == .letters {
            let punctuation = punctuationKey()
            controls.addArrangedSubview(punctuation)
            compactWidths.append((punctuation, 0.09))
        }
        if nineKeys {
            let backspace = backspaceButton()
            controls.addArrangedSubview(backspace)
            compactWidths.append((backspace, 0.10))
        }
        if !wideNine && layout != .compact {
            let navigation = navigationKeys()
            controls.addArrangedSubview(navigation)
            navigation.widthAnchor.constraint(equalToConstant: 150).isActive = true
        }
        let space = button("", style: .space) { $0.insert(defaultText: " ") }
        space.accessibilityLabel = L10n.text("空格", "Space")
        space.accessibilityHint = L10n.text("长按开始语音转文字", "Touch and hold to start dictation")
        if layout == .compact && page == .letters && !nineKeys {
            space.configuration?.image = voiceMicImage()
            space.configuration?.baseForegroundColor = .secondaryLabel
            spaceMicKey = space
        } else {
            spaceMicKey = nil
        }
        let drag = UILongPressGestureRecognizer(target: self, action: #selector(moveCursor(_:)))
        drag.delegate = self
        space.addGestureRecognizer(drag)
        let voiceHold = UILongPressGestureRecognizer(target: self, action: #selector(spaceVoiceHold(_:)))
        voiceHold.minimumPressDuration = 0.65
        voiceHold.delegate = self
        space.addGestureRecognizer(voiceHold)
        controls.addArrangedSubview(space)
        if page == .letters {
            let language = languageKey()
            controls.addArrangedSubview(language)
            compactWidths.append((language, 0.12))
        }
        let enter = button(L10n.text("回车", "Return"), style: .accent) { $0.commitReturn() }
        enter.configuration?.contentInsets.leading = 5
        enter.configuration?.contentInsets.trailing = 5
        enter.configuration?.titleLineBreakMode = .byClipping
        enter.titleLabel?.numberOfLines = 1
        enter.accessibilityIdentifier = "keyboard-return"
        enterKey = enter
        controls.addArrangedSubview(enter)
        enter.widthAnchor.constraint(equalTo: controls.widthAnchor, multiplier: layout == .compact ? 0.20 : 0.16).isActive = true
        if layout == .compact {
            for (cap, width) in compactWidths {
                cap.widthAnchor.constraint(equalTo: controls.widthAnchor, multiplier: width).isActive = true
            }
        }
        if layout != .compact {
            // Give the remaining width to Space, including its cursor-drag surface.
            for case let cap as UIButton in controls.arrangedSubviews where cap !== enter && cap !== space {
                let width = layout == .tablet ? cap.widthAnchor.constraint(equalToConstant: 56)
                    : cap.widthAnchor.constraint(equalTo: controls.widthAnchor, multiplier: 0.075)
                width.isActive = true
            }
        }
        rows.addArrangedSubview(controls)
        updateReturnTitle()
    }

    private func punctuationKey() -> UIButton {
        let pair: (primary: Character, alternate: Character)
        switch field {
        case .emailAddress: pair = ("@", ".")
        case .URL: pair = ("/", ".")
        default: pair = usesASCIIPunctuation ? (".", ",") : ("，", "。")
        }
        let cap = button(String(pair.primary), style: .control) { $0.insertLiteral(String(pair.primary)) }
        addFlickSymbol(pair.alternate, to: cap)
        return cap
    }

    private func languageKey() -> UIButton {
        let chineseTitle = L10n.text("中", "ZH")
        let englishTitle = L10n.text("英", "EN")
        let titleText = "\(chineseTitle)/\(englishTitle)"
        let cap = button(titleText, style: .control) {
            $0.finishComposition()
            $0.english.toggle()
            $0.shifted = false
            $0.rebuild()
        }
        var title = AttributedString(titleText)
        title.foregroundColor = UIColor.secondaryLabel
        if let range = title.range(of: english ? englishTitle : chineseTitle) {
            title[range].foregroundColor = YahTheme.accentUIColor
        }
        cap.configuration?.attributedTitle = title
        cap.configuration?.contentInsets.leading = 5
        cap.configuration?.contentInsets.trailing = 5
        cap.configuration?.titleLineBreakMode = .byClipping
        cap.titleLabel?.numberOfLines = 1
        cap.accessibilityLabel = english
            ? L10n.text("切换为中文输入", "Switch to Chinese Input")
            : L10n.text("切换为英文输入", "Switch to English Input")
        cap.accessibilityValue = english ? L10n.text("英文", "English") : L10n.text("中文", "Chinese")
        cap.accessibilityIdentifier = english ? "keyboard-switch-to-chinese" : "keyboard-switch-to-english"
        return cap
    }

    private func letterButton(title: String, code: Character) -> LetterButton {
        let cap = LetterButton(type: .custom)
        cap.code = code
        _ = styledButton(title, style: .letter, key: cap)
        if title.count == 1 { configurePreview(for: cap, title: title) }
        cap.addAction(UIAction { [weak self, weak cap] _ in
            guard let self, let cap else { return }
            // A layout built before the field became secure must not start a composition.
            if secureEntry {
                commitTypedText(shifted ? String(code).uppercased() : String(code))
                if shifted {
                    shifted = false
                    refreshChineseShiftState()
                    refresh()
                }
                return
            }
            if shifted {
                if let commit = composition.appendCommunity(Character(String(code).uppercased())) {
                    commitTypedText(commit)
                }
                shifted = false
                refreshChineseShiftState()
                refresh()
                return
            }
            let prefix = composition.spelling
            composition.append(code)
            if let point = cap.takeNeighbourPoint(), let adjacent = letterKeys.first(where: { other in
                other !== cap && other.bounds.contains(other.convert(point, from: cap))
            }), let neighbour = adjacent.code {
                edgeTouches.append(EdgeTouch(prefix: prefix + String(code), neighbour: neighbour))
            }
            refresh()
        }, for: .touchUpInside)
        letterKeys.append(cap)
        return cap
    }

    private var isEnteringCode: Bool {
        guard !english, communityID == nil, scheme != .nine else { return false }
        let first = composition.spelling.first
        return first == "R" || first == "U"
    }

    private func acceptsCodeCharacter(_ key: Character) -> Bool {
        guard isEnteringCode else { return false }
        if key.isNumber { return true }
        return composition.spelling.first == "U" ? "abcdef".contains(key) : key == "."
    }

    private static func buildFlickTable(_ rows: [(String, String)]) -> [Character: Character] {
        var table: [Character: Character] = [:]
        table.reserveCapacity(26)
        for (letters, symbols) in rows {
            for (letter, symbol) in zip(letters, symbols) {
                table[letter] = symbol
            }
        }
        return table
    }

    private static let englishFlickSymbols = buildFlickTable([
        ("qwertyuiop", "1234567890"),
        ("asdfghjkl", "@#$%&*-+/"),
        ("zxcvbnm", "!?(),.:")
    ])

    private static let chineseFlickSymbols = buildFlickTable([
        ("qwertyuiop", "1234567890"),
        ("asdfghjkl", "＠＃￥％＆＊－＋／"),
        ("zxcvbnm", "！？（）。，：")
    ])

    private func addFlickSymbol(to cap: UIButton, letter: Character) {
        guard appearance.flickSymbols,
              let symbol = (english ? Self.englishFlickSymbols : Self.chineseFlickSymbols)[letter] else { return }
        addFlickSymbol(symbol, to: cap)
    }

    private func addFlickSymbol(_ symbol: Character, to cap: UIButton) {
        guard appearance.flickSymbols else { return }
        let hint = UILabel()
        hint.text = String(symbol)
        hint.textColor = .secondaryLabel
        hint.font = .systemFont(ofSize: 9, weight: .medium)
        hint.textAlignment = .center
        hint.isAccessibilityElement = false
        hint.translatesAutoresizingMaskIntoConstraints = false
        cap.addSubview(hint)
        NSLayoutConstraint.activate([
            hint.topAnchor.constraint(equalTo: cap.topAnchor, constant: 6),
            hint.centerXAnchor.constraint(equalTo: cap.centerXAnchor)
        ])
        let flick = SymbolFlick(target: self, action: #selector(insertFlickSymbol(_:)))
        flick.symbol = symbol
        flick.direction = .up
        cap.addGestureRecognizer(flick)
        cap.accessibilityHint = L10n.text("上划输入\(symbol)", "Swipe up to type \(symbol)")
    }

    @objc private func insertFlickSymbol(_ gesture: SymbolFlick) {
        guard let symbol = gesture.symbol else { return }
        insertLiteral(String(symbol))
        refresh()
    }

    private func insertLiteral(_ text: String) {
        if !secureEntry, text.count == 1, let key = text.first, acceptsCodeCharacter(key) {
            if let commit = composition.appendCommunity(key) { commitTypedText(commit) }
        } else {
            finishComposition()
            commitTypedText(text)
        }
    }

    private func commitTypedText(_ text: String) {
        textDocumentProxy.insertText(text)
        // Do not count characters typed into secure fields.
        if !secureEntry { InputStatisticsStore.record(text, as: .typed) }
    }

    private func finishComposition(allowRawFallback: Bool = true) {
        // Never commit a pending composition into a secure field; drop it.
        if secureEntry {
            composition.clear()
            edgeTouches.removeAll()
            return
        }
        while !composition.spelling.isEmpty {
            let pending = composition.spelling
            let preview = composition.displaySpelling
            if !allowRawFallback && !composition.hasNativeCandidates { return }
            if let selected = composition.select(0) {
                commitTypedText(selected)
            }
            if composition.spelling == pending && composition.displaySpelling == preview {
                if !allowRawFallback { return }
                commitTypedText(preview)
                composition.clear()
            }
        }
    }

    private static func returnKeyTitle(for type: UIReturnKeyType) -> String {
        switch type {
        case .send: return L10n.text("发送", "Send")
        case .done: return L10n.text("完成", "Done")
        case .go: return L10n.text("前往", "Go")
        case .next: return L10n.text("下一项", "Next")
        case .join: return L10n.text("加入", "Join")
        case .continue: return L10n.text("继续", "Continue")
        case .search, .google, .yahoo: return L10n.text("搜索", "Search")
        case .route: return L10n.text("路线", "Route")
        default: return L10n.text("换行", "New Line")
        }
    }

    private func updateReturnTitle() {
        let title = composition.spelling.isEmpty
            ? Self.returnKeyTitle(for: textDocumentProxy.returnKeyType ?? .default)
            : L10n.text("回车", "Return")
        if enterKey?.configuration?.title != title {
            enterKey?.configuration?.title = title
        }
    }

    @objc private func moveCursor(_ gesture: UILongPressGestureRecognizer) {
        let x = gesture.location(in: view).x
        if gesture.state == .began { cursorAnchor = x }
        guard gesture.state == .changed else { return }
        let step: CGFloat = 12
        let offset = Int((x - cursorAnchor) / step)
        guard offset != 0 else { return }
        adjustCaret(by: offset)
        cursorAnchor += CGFloat(offset) * step
        if english { refresh() }
    }

    private func adjustCaret(by offset: Int) {
        guard offset != 0 else { return }
        englishShiftOverride = nil
        textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
    }

    @objc private func spaceVoiceHold(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .began { openVoice() }
    }

    private enum KeyStyle: Hashable {
        case letter, control, space, accent, candidate, preferredCandidate

        var isCandidate: Bool { self == .candidate || self == .preferredCandidate }
    }

    private var preferredKeyboardHeight: CGFloat {
        let pad = traitCollection.userInterfaceIdiom == .pad
        let standard: CGFloat = pad ? 320 : 268
        let delta: CGFloat
        switch appearance.height {
        case .small: delta = pad ? -18 : -12
        case .standard: delta = 0
        case .large: delta = pad ? 48 : 36
        }
        return standard + delta + (traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 16 : 0)
    }

    private var preferredToolbarHeight: CGFloat {
        let spellingFont = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
        let candidateHeight = max(36, ceil(keyFont(.preferredCandidate).lineHeight) + 8)
        // Reserve space for both lines even when the spelling label is hidden.
        return max(54, ceil(spellingFont.lineHeight) + candidateHeight)
    }

    private func keyFont(_ style: KeyStyle) -> UIFont {
        let key = FontCacheKey(
            style: style,
            fontLevel: appearance.font,
            sizeCategory: traitCollection.preferredContentSizeCategory
        )
        if let cached = cachedKeyFonts[key] { return cached }
        let base: CGFloat = style == .letter ? 22 : (style.isCandidate ? 19 : 16)
        let adjusted = base + CGFloat(appearance.font.rawValue) * 2
        let maximum: CGFloat = style == .letter ? 34 : (style.isCandidate ? 28 : 25)
        let weight: UIFont.Weight = style == .preferredCandidate ? .semibold : .regular
        let font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: adjusted, weight: weight),
            maximumPointSize: maximum, compatibleWith: traitCollection)
        cachedKeyFonts[key] = font
        return font
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard keyboardHeight != nil,
              previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
        updateAppearance()
    }

    private func updateAppearance() {
        updateKeyboardHeight()
        toolbarHeight?.constant = preferredToolbarHeight
        candidatePanel.wordFont = keyFont(.candidate)
        rebuild()
        refresh()
    }

    private func updateKeyboardHeight() {
        let statusHeight = max(36, ceil(voiceStatus.font.lineHeight * 2) + 6)
        voiceStatusHeightConstraint?.constant = statusHeight
        keyboardHeight?.constant = preferredKeyboardHeight + (voiceStatusRow.isHidden ? 0 : statusHeight)
    }

    @objc private func playKeyFeedback() {
        guard appearance.haptics else { return }
        if feedback == nil { feedback = UIImpactFeedbackGenerator(style: .light) }
        feedback?.impactOccurred()
    }

    private func styledButton(_ title: String, style: KeyStyle, key: UIButton = UIButton(type: .custom)) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.title = title
        config.baseForegroundColor = style == .accent ? Self.accentInk : .label
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 1, bottom: 0, trailing: 1)
        let font = keyFont(style)
        if let candidateKey = key as? CandidateStripButton {
            candidateKey.configuredFont = font
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak candidateKey] attributes in
                var result = attributes
                result.font = candidateKey?.configuredFont
                return result
            }
        } else {
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes
                result.font = font
                return result
            }
        }
        // Only inset the painted cap. The button occupies the entire cell.
        config.background.cornerRadius = 8
        config.background.backgroundInsets = NSDirectionalEdgeInsets(top: 5, leading: 3, bottom: 5, trailing: 3)
        let color: UIColor
        switch style {
        case .letter, .space: color = Self.keyColor
        case .control: color = Self.controlColor
        case .accent: color = Self.accentKey
        case .candidate, .preferredCandidate:
            color = style == .preferredCandidate ? Self.preferredCandidateFill : .clear
            if style == .preferredCandidate { config.baseForegroundColor = YahTheme.accentUIColor }
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
            config.background.backgroundInsets = NSDirectionalEdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
            key.setContentHuggingPriority(.required, for: .horizontal)
            key.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        config.background.backgroundColor = color
        key.configuration = config
        if !style.isCandidate { key.accessibilityLanguage = L10n.language.rawValue }
        key.titleLabel?.adjustsFontSizeToFitWidth = true
        key.titleLabel?.minimumScaleFactor = 0.75
        key.addTarget(self, action: #selector(playKeyFeedback), for: .touchUpInside)
        if let candidateKey = key as? CandidateStripButton {
            candidateKey.normalBackgroundColor = color
            candidateKey.configurationUpdateHandler = { button in
                let normal = (button as? CandidateStripButton)?.normalBackgroundColor ?? .clear
                button.configuration?.background.backgroundColor = button.isHighlighted ? .systemGray2 : normal
            }
        } else {
            key.configurationUpdateHandler = { button in
                button.configuration?.background.backgroundColor = button.isHighlighted ? .systemGray2 : color
            }
        }
        return key
    }

    private func candidateButton(at index: Int, title: String, style: KeyStyle = .candidate,
                                 foregroundColor: UIColor? = nil,
                                 action: @escaping (KeyboardController) -> Void) -> CandidateStripButton {
        let button: CandidateStripButton
        if index < candidateButtonPool.count {
            button = candidateButtonPool[index]
        } else {
            let created = CandidateStripButton(type: .custom)
            _ = styledButton("", style: style, key: created)
            created.addAction(UIAction { [weak self, weak created] _ in
                guard let self, let created else { return }
                closeCandidates()
                created.onTap?(self)
                self.refresh()
            }, for: .touchUpInside)
            candidateButtonPool.append(created)
            suggestions.addArrangedSubview(created)
            button = created
        }
        let fill = style == .preferredCandidate ? Self.preferredCandidateFill : .clear
        let ink = foregroundColor ?? (style == .preferredCandidate ? YahTheme.accentUIColor : .label)
        button.configuredFont = keyFont(style)
        button.normalBackgroundColor = fill
        if var config = button.configuration {
            config.title = title
            config.baseForegroundColor = ink
            config.background.backgroundColor = button.isHighlighted ? .systemGray2 : fill
            button.configuration = config
        }
        button.accessibilityAttributedValue = nil
        button.accessibilityAttributedLabel = nil
        button.accessibilityLanguage = nil
        button.accessibilityIdentifier = nil
        button.onTap = action
        button.isHidden = false
        return button
    }

    private func hideUnusedCandidateButtons(from startIndex: Int) {
        guard startIndex < candidateButtonPool.count else { return }
        for index in startIndex..<candidateButtonPool.count {
            let button = candidateButtonPool[index]
            button.isHidden = true
            button.onTap = nil
        }
    }

    private func insert(defaultText: String) {
        if composition.spelling.isEmpty { commitTypedText(defaultText) }
        else if let word = composition.select(0) { commitTypedText(word) }
    }

    private func commitReturn() {
        let raw = composition.spelling
        if raw.isEmpty {
            commitTypedText("\n")
        } else if communityID == nil, scheme != .nine, !isEnteringCode, !composition.hasSelectedSegment,
                  raw.utf8.contains(where: { (97...122).contains($0) }),
                  raw.utf8.allSatisfy({ (97...122).contains($0) || $0 == 39 }) {
            commitTypedText(raw.replacingOccurrences(of: "'", with: ""))
            composition.clear()
        } else {
            finishComposition(allowRawFallback: false)
        }
        edgeTouches.removeAll()
    }

    private func configurePreview(for key: PreviewKeyButton, title: String) {
        key.updatePreview = { [weak self] key, state in
            guard let self else { return }
            switch state {
            case .pressed: keyPreview.show(key.configuration?.title ?? title, for: key, in: view, font: keyFont(.letter))
            case .released: keyPreview.release(key)
            case .cancelled: keyPreview.cancel(key)
            }
        }
    }

    private func button(_ title: String, style: KeyStyle = .candidate, previewsLetter: Bool = false,
                        action: @escaping (KeyboardController) -> Void) -> UIButton {
        let key: UIButton
        if previewsLetter {
            let cap = PreviewKeyButton(type: .custom)
            key = styledButton(title, style: style, key: cap)
            configurePreview(for: cap, title: title)
        } else {
            key = styledButton(title, style: style)
        }
        key.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            closeCandidates()
            action(self)
            self.refresh()
        }, for: .touchUpInside)
        return key
    }

    private func backspaceButton() -> UIButton {
        let key = button("⌫", style: .control) { $0.backspace() }
        key.accessibilityLabel = L10n.text("退格", "Delete")
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(repeatBackspace(_:)))
        hold.minimumPressDuration = 0.4
        key.addGestureRecognizer(hold)
        key.addAction(UIAction { [weak self, weak hold] _ in
            self?.stopBackspaceRepeat()
            hold?.isEnabled = false
            hold?.isEnabled = true
        }, for: .touchDragExit)
        return key
    }

    private func backspace() {
        if composition.spelling.isEmpty { textDocumentProxy.deleteBackward() }
        else { composition.backspace() }
    }

    private func stopBackspaceRepeat() {
        backspaceTimer?.invalidate()
        backspaceTimer = nil
    }

    @objc private func repeatBackspace(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard let key = gesture.view, key.bounds.contains(gesture.location(in: key)) else { return }
            stopBackspaceRepeat()
            let timer = Timer(timeInterval: 0.07, repeats: true) { [weak self] _ in
                self?.performRepeatedBackspace()
            }
            backspaceTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            performRepeatedBackspace()
        case .changed:
            if let key = gesture.view, !key.bounds.contains(gesture.location(in: key)) { stopBackspaceRepeat() }
        case .ended, .cancelled, .failed:
            stopBackspaceRepeat()
        default:
            break
        }
    }

    private func performRepeatedBackspace() {
        closeCandidates()
        backspace()
        refresh()
    }

    private struct CorrectionCandidate {
        let code: String
        let word: String
    }

    private func correctionCandidates(excluding native: [String]) -> [CorrectionCandidate] {
        let raw = composition.spelling
        edgeTouches.removeAll { !raw.hasPrefix($0.prefix) }
        guard !edgeTouches.isEmpty, (3...48).contains(raw.count),
              communityID == nil, !english, page == .letters, composition.displaySpelling == raw,
              let engine = correctionSession else { return [] }

        let targetSchema = effectiveRimeSchemaID(for: scheme)
        if correctionSchemaID != targetSchema {
            guard engine.useSchema(targetSchema) else { return [] }
            correctionSchemaID = targetSchema
            correctionCache.removeAll(keepingCapacity: true)
        }
        if correctionForm != outputForm || correctionCache.count > 48 {
            correctionCache.removeAll(keepingCapacity: true)
            correctionForm = outputForm
        }
        engine.setOutputForm(outputForm)
        // At most seven alternatives, considering one, two or three touched neighbours together.
        let touches = Array(edgeTouches.suffix(3))
        var seen = Set(native)
        var matches: [(code: String, word: String, edits: Int)] = []
        for mask in 1..<(1 << touches.count) {
            var letters = Array(raw)
            for (i, touch) in touches.enumerated() where mask & (1 << i) != 0 {
                letters[touch.prefix.count - 1] = touch.neighbour
            }
            let code = String(letters)
            let word: String
            if let cached = correctionCache[code] { word = cached }
            else {
                guard engine.replaceInput(code) else { continue }
                word = engine.choices.first ?? ""
                correctionCache[code] = word
            }
            if word.unicodeScalars.contains(where: { $0.properties.isIdeographic }), seen.insert(word).inserted {
                matches.append((code, word, mask.nonzeroBitCount))
            }
        }
        // Prefer a whole phrase over a shorter partial match, then the least invasive correction.
        return matches.sorted {
            if $0.word.count != $1.word.count { return $0.word.count > $1.word.count }
            if $0.edits != $1.edits { return $0.edits < $1.edits }
            return $0.code < $1.code
        }.prefix(3).map { CorrectionCandidate(code: $0.code, word: $0.word) }
    }

    private func enableContextualRanking() {
        contextualRanking = ContextualRanking { [weak self] in
            guard let self, viewIfLoaded?.window != nil else { return }
            refresh()
        }
    }

    private func updateContextualOrder() {
        guard let contextualRanking, contextualRanking.isReady else {
            composition.updateContextualOrder(nil)
            return
        }
        guard communityID == nil, scheme == .full, outputForm == .simplified, !english, page == .letters,
              !composition.spelling.isEmpty, textDocumentProxy.isSecureTextEntry != true else {
            contextualRanking.clear()
            composition.updateContextualOrder(nil)
            return
        }
        composition.updateContextualOrder { [self] raw, choices in
            let prefix = ContextualRanking.trailingHan(in: textDocumentProxy.documentContextBeforeInput)
            return contextualRanking.preferredIndex(raw: raw, choices: choices, prefix: prefix,
                                                    lookup: composition.firstContextMatch)
        }
    }

    private func updateKeyboardAppearance(rebuilding: Bool = false, updatingLayout: Bool = false,
                                          _ mutate: (inout KeyboardAppearance) -> Void) {
        mutate(&appearance)
        appearance.save()
        if updatingLayout {
            updateAppearance()
        } else if rebuilding {
            rebuild()
            refresh()
        } else {
            refresh()
        }
        refreshSettingsPanel()
    }

    private func handleSettingsAction(_ action: KeyboardSettingsPanel.Action) {
        switch action {
        case .close:
            closeSettings()
        case .selectScheme(let raw):
            guard let choice = Scheme(rawValue: raw),
                  switchToBuiltInScheme(choice, resetPage: true) else { return }
            UserDefaults.standard.set(choice.rawValue, forKey: "scheme")
            let shared = Self.sharedDefaults
            shared?.set(choice.rawValue, forKey: "scheme")
            let revision = (shared?.integer(forKey: "schemeSelectionRevision") ?? 0) + 1
            shared?.set(revision, forKey: "schemeSelectionRevision")
            UserDefaults.standard.set(revision, forKey: "keyboardSharedSchemeRevision")
            rebuild()
            refresh()
            refreshSettingsPanel()
        case .selectCommunityScheme(let id):
            guard activateCommunity(id) else { return }
            rebuild()
            refresh()
            refreshSettingsPanel()
        case .selectOutputForm(let raw):
            guard let form = RimeOutputForm(rawValue: raw) else { return }
            outputForm = form
            composition.setOutputForm(form)
            form.save()
            refresh()
            refreshSettingsPanel()
        case .setHeight(let raw):
            guard let level = KeyboardAppearance.Level(rawValue: raw) else { return }
            updateKeyboardAppearance(updatingLayout: true) { $0.height = level }
        case .setFont(let raw):
            guard let level = KeyboardAppearance.Level(rawValue: raw) else { return }
            updateKeyboardAppearance(updatingLayout: true) { $0.font = level }
        case .toggleHaptics:
            updateKeyboardAppearance {
                $0.haptics.toggle()
                if $0.haptics { playKeyFeedback() } else { feedback = nil }
            }
        case .toggleFlickSymbols:
            updateKeyboardAppearance(rebuilding: true) { $0.flickSymbols.toggle() }
        case .resetAppearance:
            feedback = nil
            updateKeyboardAppearance(updatingLayout: true) { $0 = KeyboardAppearance() }
        case .toggleContextual:
            let enabled = contextualRanking == nil
            UserDefaults.standard.set(enabled, forKey: Self.contextPreference)
            if enabled { enableContextualRanking() } else { contextualRanking = nil }
            refresh()
            refreshSettingsPanel()
        case .insertPhrase(let phrase):
            commitTypedText(phrase)
            closeSettings()
        case .saveSelectionPhrase:
            guard let selection = textDocumentProxy.selectedText else { return }
            phrases.add(selection)
            refreshSettingsPanel()
        case .removePhrase(let phrase):
            phrases.remove(phrase)
            refreshSettingsPanel()
        case .startVoice:
            closeSettings()
            openVoice()
        case .insertLatestVoice:
            guard let document = currentDocumentID, let result = VoiceDelivery.latestUninserted() else { return }
            let id = result.id, recording = result.recordingID
            guard currentDocumentID == document,
                  let item = recording.flatMap(VoiceHandoff.pending(for:)) ?? VoiceHandoff.pending(),
                  item.id == id else { return }
            closeSettings()
            insertPendingVoice(item, explicitlyHere: true)
        case .endStandby:
            endStandby()
            refreshSettingsPanel()
        }
    }

    private func refreshSettingsPanel() {
        let state = KeyboardSettingsPanel.State(
            schemes: Scheme.allCases.map {
                .init(id: $0.rawValue, title: $0.title, selected: communityID == nil && $0 == scheme)
            },
            communitySchemes: (communityLibrary?.schemes ?? []).map {
                .init(id: $0.id, title: $0.name, selected: $0.id == communityID)
            },
            currentSchemeTitle: schemeTitle,
            outputForms: (communityID == nil ? RimeOutputForm.allCases : [.simplified, .traditional]).map {
                .init(id: $0.rawValue, title: $0.title, selected: $0 == effectiveOutputForm)
            },
            currentOutputFormTitle: effectiveOutputForm.title,
            heightLevel: appearance.height.rawValue,
            fontLevel: appearance.font.rawValue,
            hapticsEnabled: appearance.haptics,
            flickSymbolsEnabled: appearance.flickSymbols,
            contextualEnabled: contextualRanking != nil,
            phrases: phrases.entries,
            canSaveSelection: textDocumentProxy.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
            hasStandby: hasFullAccess && VoiceHandoff.standby() != nil,
            endingStandby: hasFullAccess && VoiceHandoff.standby().map { endingStandby?.id == $0.id } == true,
            hasUninsertedVoice: currentDocumentID != nil && VoiceDelivery.latestUninserted() != nil
        )
        settingsPanel.render(state)
    }

    private func refresh() {
        // Enforce the secure-field invariant on every refresh, even if the
        // layout was built before the field became secure.
        if secureEntry, !composition.spelling.isEmpty {
            composition.clear()
            edgeTouches.removeAll()
        }
        // The expanded panel keeps the order and absolute indices of the rows already on screen.
        if candidatePanel.isHidden { updateContextualOrder() }
        if composition.spelling.isEmpty { closeCandidates() } else { closeSettings() }
        updateCandidateToggle()
        updateSettingsToggle()
        updateVoiceVisibility()
        updateReturnTitle()
        refreshEnglishKeyCase()
        candidateScroll.setContentOffset(.zero, animated: false)
        if !settingsPanel.isHidden { refreshSettingsPanel() }
        if english {
            spelling.isHidden = true
            refreshEnglishCompletions()
            return
        }
        let presentation = composition.presentation(followingLimit: 16)
        let displayed = presentation.spelling
        spelling.text = nineKeys ? displayed.map { key in
            guard let ascii = key.asciiValue, (65...72).contains(ascii) else { return String(key) }
            return String(ascii - 63)
        }.joined() : displayed
        spelling.isHidden = spelling.text?.isEmpty != false
        let firstPage = presentation.candidates
        let corrections = correctionCandidates(excluding: firstPage)
        var poolIndex = 0
        for (i, word) in firstPage.enumerated() {
            let style: KeyStyle = i == 0 ? .preferredCandidate : .candidate
            let choice = candidateButton(at: poolIndex, title: word, style: style) { keyboard in
                if let selected = keyboard.composition.select(i) { keyboard.commitTypedText(selected) }
            }
            poolIndex += 1
            if i == 0 {
                choice.accessibilityAttributedValue = NSAttributedString(
                    string: L10n.text("首选", "Preferred"),
                    attributes: [.accessibilitySpeechLanguage: L10n.language.rawValue]
                )
                choice.accessibilityIdentifier = "candidate-strip-preferred-word:\(word)"
                for match in corrections {
                    let correction = candidateButton(at: poolIndex, title: match.word, foregroundColor: .systemIndigo) { keyboard in
                        guard keyboard.composition.spelling == displayed else { return }
                        keyboard.edgeTouches.removeAll()
                        keyboard.composition.clear()
                        for key in match.code { keyboard.composition.append(key) }
                        if let text = keyboard.composition.selectNative(at: 0) { keyboard.commitTypedText(text) }
                    }
                    poolIndex += 1
                    let label = NSMutableAttributedString(
                        string: L10n.text("纠错候选，", "Correction, "),
                        attributes: [.accessibilitySpeechLanguage: L10n.language.rawValue]
                    )
                    label.append(NSAttributedString(string: match.word))
                    correction.accessibilityAttributedLabel = label
                }
            } else {
                choice.accessibilityIdentifier = "candidate-strip-first-page-word:\(i):\(word)"
            }
        }
        for (index, word) in presentation.following where !corrections.contains(where: { $0.word == word }) {
            let choice = candidateButton(at: poolIndex, title: word) { keyboard in
                if let selected = keyboard.composition.selectNative(at: index) { keyboard.commitTypedText(selected) }
            }
            poolIndex += 1
            choice.accessibilityIdentifier = "candidate-strip-later-word"
        }
        hideUnusedCandidateButtons(from: poolIndex)
    }

    private func englishCompletionContext() -> (prefix: String, after: String?)? {
        guard allowsEnglishTypingAssistance, textDocumentProxy.autocorrectionType != .no,
              textDocumentProxy.spellCheckingType != .no,
              textDocumentProxy.selectedText?.isEmpty != false else { return nil }
        let after = textDocumentProxy.documentContextAfterInput
        guard let prefix = EnglishTyping.prefix(before: textDocumentProxy.documentContextBeforeInput, after: after) else { return nil }
        return (prefix, after)
    }

    private func refreshEnglishCompletions() {
        guard let document, let (prefix, _) = englishCompletionContext() else {
            englishTyping.clear()
            hideUnusedCandidateButtons(from: 0)
            return
        }
        var poolIndex = 0
        for (index, word) in englishTyping.completions(for: prefix).enumerated() {
            let choice = candidateButton(at: poolIndex, title: word, style: index == 0 ? .preferredCandidate : .candidate) { keyboard in
                guard keyboard.currentDocumentID == document, let context = keyboard.englishCompletionContext(),
                      context.prefix == prefix else { return }
                let suffix = String(word.dropFirst(prefix.count))
                keyboard.englishShiftOverride = nil
                keyboard.commitTypedText(suffix + (context.after?.isEmpty != false ? " " : ""))
            }
            poolIndex += 1
            choice.accessibilityIdentifier = "english-completion:\(word)"
            choice.accessibilityLanguage = "en"
        }
        hideUnusedCandidateButtons(from: poolIndex)
    }
}

private final class CandidateScrollView: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool {
        view is UIButton || super.touchesShouldCancel(in: view)
    }
}

private final class KeyboardSettingsPanel: UIView {
    struct Option {
        let id: String
        let title: String
        let selected: Bool
    }
    struct State {
        let schemes: [Option]
        let communitySchemes: [Option]
        let currentSchemeTitle: String
        let outputForms: [Option]
        let currentOutputFormTitle: String
        let heightLevel: Int
        let fontLevel: Int
        let hapticsEnabled: Bool
        let flickSymbolsEnabled: Bool
        let contextualEnabled: Bool
        let phrases: [String]
        let canSaveSelection: Bool
        let hasStandby: Bool
        let endingStandby: Bool
        let hasUninsertedVoice: Bool
    }
    private enum Page: Equatable {
        case root, schemes, outputForm, appearance, phrases, voice
        var title: String {
            switch self {
            case .root: return L10n.text("设置", "Settings")
            case .schemes: return L10n.text("输入方案", "Input Scheme")
            case .outputForm: return L10n.text("输出字形", "Output Script")
            case .appearance: return L10n.text("外观与触感", "Appearance")
            case .phrases: return L10n.text("快捷短语", "Quick Phrases")
            case .voice: return L10n.text("语音工具", "Dictation")
            }
        }
    }

    enum Action {
        case close
        case selectScheme(String)
        case selectCommunityScheme(String)
        case selectOutputForm(String)
        case setHeight(Int)
        case setFont(Int)
        case toggleHaptics
        case toggleFlickSymbols
        case resetAppearance
        case toggleContextual
        case insertPhrase(String)
        case saveSelectionPhrase
        case removePhrase(String)
        case startVoice
        case insertLatestVoice
        case endStandby
    }

    var onAction: ((Action) -> Void)?

    private var page: Page = .root
    private var lastState: State?

    private static let tileIconConfig = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)
    private static let chipIconConfig = UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
    private static let backIcon = UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))

    private let navBar = UIStackView()
    private let backButton = UIButton(type: .system)
    private let titleLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()

    private static let tileColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.24, alpha: 1) : .white }
    private static let activeTileColor = UIColor { traits in
        YahTheme.accentUIColor.resolvedColor(with: traits)
            .withAlphaComponent(traits.userInterfaceStyle == .dark ? 0.28 : 0.12)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let rootStack = UIStackView()
        rootStack.axis = .vertical
        rootStack.spacing = 6
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        ])

        var backConfig = UIButton.Configuration.plain()
        backConfig.image = Self.backIcon
        backConfig.imagePadding = 3
        backConfig.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 8)
        backButton.configuration = backConfig
        backButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            page = .root
            if let lastState { render(lastState) }
        }, for: .touchUpInside)

        titleLabel.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        titleLabel.textAlignment = .center
        titleLabel.textColor = .label

        var closeConfig = UIButton.Configuration.plain()
        closeConfig.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 4)
        closeButton.configuration = closeConfig
        closeButton.addAction(UIAction { [weak self] _ in self?.onAction?(.close) }, for: .touchUpInside)

        navBar.alignment = .center
        navBar.addArrangedSubview(backButton)
        navBar.addArrangedSubview(titleLabel)
        navBar.addArrangedSubview(closeButton)
        navBar.heightAnchor.constraint(equalToConstant: 32).isActive = true
        backButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        rootStack.addArrangedSubview(navBar)

        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        contentStack.axis = .vertical
        contentStack.spacing = 8
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            contentStack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor)
        ])
        rootStack.addArrangedSubview(scrollView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func resetToRoot() {
        page = .root
    }

    func render(_ state: State) {
        lastState = state
        navBar.isHidden = (page == .root)
        backButton.configuration?.title = L10n.text("返回", "Back")
        closeButton.configuration?.title = L10n.text("完成", "Done")
        titleLabel.text = page.title
        contentStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        scrollView.setContentOffset(.zero, animated: false)

        switch page {
        case .root:
            renderRoot(state)
        case .schemes:
            renderSchemes(state)
        case .outputForm:
            renderOutputForms(state)
        case .appearance:
            renderAppearance(state)
        case .phrases:
            renderPhrases(state)
        case .voice:
            renderVoice(state)
        }
    }

    private func renderRoot(_ state: State) {
        let row1 = UIStackView(arrangedSubviews: [
            makeTile(icon: "keyboard", title: L10n.text("输入方案", "Input Scheme"), subtitle: state.currentSchemeTitle, active: false) { [weak self] in
                self?.navigate(to: .schemes)
            },
            makeTile(icon: "character.book.closed", title: L10n.text("输出字形", "Output Script"), subtitle: state.currentOutputFormTitle, active: false) { [weak self] in
                self?.navigate(to: .outputForm)
            },
            makeTile(icon: "slider.horizontal.3", title: L10n.text("外观与触感", "Appearance"), subtitle: L10n.text("高度 · 字号", "Height · Size"), active: false) { [weak self] in
                self?.navigate(to: .appearance)
            }
        ])
        row1.distribution = .fillEqually
        row1.spacing = 8
        row1.heightAnchor.constraint(equalToConstant: 82).isActive = true

        let count = state.phrases.count.formatted(.number.locale(L10n.locale))
        let phraseCount = state.phrases.isEmpty ? L10n.text("暂无", "None") : L10n.text("\(count) 条", "\(count) saved")
        let row2 = UIStackView(arrangedSubviews: [
            makeTile(icon: "text.quote", title: L10n.text("快捷短语", "Quick Phrases"), subtitle: phraseCount, active: false) { [weak self] in
                self?.navigate(to: .phrases)
            },
            makeTile(icon: "sparkles", title: L10n.text("按上文选词", "Context Ranking"), subtitle: state.contextualEnabled ? L10n.text("已开启", "On") : L10n.text("已关闭", "Off"), active: state.contextualEnabled) { [weak self] in
                self?.onAction?(.toggleContextual)
            },
            makeTile(icon: state.hasStandby && !state.endingStandby ? "mic.fill" : "mic", title: L10n.text("语音工具", "Dictation"), subtitle: state.hasStandby ? L10n.text("待机中", "Standby") : L10n.text("语音输入", "Dictation"), active: state.hasStandby) { [weak self] in
                guard let self else { return }
                if state.hasStandby || state.hasUninsertedVoice {
                    navigate(to: .voice)
                } else {
                    onAction?(.startVoice)
                }
            }
        ])
        row2.distribution = .fillEqually
        row2.spacing = 8
        row2.heightAnchor.constraint(equalToConstant: 82).isActive = true

        contentStack.addArrangedSubview(row1)
        contentStack.addArrangedSubview(row2)
    }

    private func renderSchemes(_ state: State) {
        addOptionGrid(state.schemes) { [weak self] id in self?.onAction?(.selectScheme(id)) }
        if !state.communitySchemes.isEmpty {
            let label = UILabel()
            label.text = L10n.text("社区方案", "Community Schemes")
            label.font = .preferredFont(forTextStyle: .caption1).withWeight(.medium)
            label.textColor = .secondaryLabel
            contentStack.addArrangedSubview(label)
            addOptionGrid(state.communitySchemes) { [weak self] id in self?.onAction?(.selectCommunityScheme(id)) }
        }
    }

    private func renderOutputForms(_ state: State) {
        addOptionGrid(state.outputForms) { [weak self] id in self?.onAction?(.selectOutputForm(id)) }
    }

    private func renderAppearance(_ state: State) {
        contentStack.addArrangedSubview(makeSegmentedRow(
            title: L10n.text("键盘高度", "Key Height"),
            items: [(L10n.text("紧凑", "Compact"), -1), (L10n.text("标准", "Standard"), 0), (L10n.text("加高", "Tall"), 1)],
            selected: state.heightLevel
        ) { [weak self] value in self?.onAction?(.setHeight(value)) })

        contentStack.addArrangedSubview(makeSegmentedRow(
            title: L10n.text("按键字号", "Key Size"),
            items: [(L10n.text("小号", "Small"), -1), (L10n.text("标准", "Standard"), 0), (L10n.text("大号", "Large"), 1)],
            selected: state.fontLevel
        ) { [weak self] value in self?.onAction?(.setFont(value)) })

        let bottomRow = UIStackView(arrangedSubviews: [
            makeActionChip(title: state.hapticsEnabled ? L10n.text("按键触感：开", "Key Haptics On") : L10n.text("按键触感：关", "Key Haptics Off"),
                           icon: "hand.tap",
                           active: state.hapticsEnabled) { [weak self] in self?.onAction?(.toggleHaptics) },
            makeActionChip(title: state.flickSymbolsEnabled ? L10n.text("上滑符号：开", "Swipe-Up Symbols On") : L10n.text("上滑符号：关", "Swipe-Up Symbols Off"),
                           icon: "hand.draw",
                           active: state.flickSymbolsEnabled) { [weak self] in self?.onAction?(.toggleFlickSymbols) }
        ])
        bottomRow.distribution = .fillEqually
        bottomRow.spacing = 8
        bottomRow.heightAnchor.constraint(equalToConstant: 40).isActive = true
        contentStack.addArrangedSubview(bottomRow)
        let reset = makeActionChip(title: L10n.text("恢复默认", "Reset Defaults"), icon: "arrow.counterclockwise", active: false) { [weak self] in
            self?.onAction?(.resetAppearance)
        }
        reset.heightAnchor.constraint(equalToConstant: 40).isActive = true
        contentStack.addArrangedSubview(reset)
    }

    private func renderPhrases(_ state: State) {
        let saveButton = makeActionChip(
            title: state.canSaveSelection ? L10n.text("收藏当前选中文字", "Save Selected Text") : L10n.text("先选中文字即可收藏", "Select Text to Save It"),
            icon: "plus.circle",
            active: state.canSaveSelection
        ) { [weak self] in self?.onAction?(.saveSelectionPhrase) }
        saveButton.isEnabled = state.canSaveSelection
        saveButton.heightAnchor.constraint(equalToConstant: 38).isActive = true
        contentStack.addArrangedSubview(saveButton)

        if state.phrases.isEmpty {
            let empty = UILabel()
            empty.text = L10n.text("暂无收藏短语", "No Saved Phrases")
            empty.font = .preferredFont(forTextStyle: .footnote)
            empty.textColor = .secondaryLabel
            empty.textAlignment = .center
            empty.heightAnchor.constraint(equalToConstant: 44).isActive = true
            contentStack.addArrangedSubview(empty)
        } else {
            for phrase in state.phrases {
                let row = UIStackView()
                row.spacing = 6
                let insertBtn = makeActionChip(title: phrase, icon: nil, active: false) { [weak self] in
                    self?.onAction?(.insertPhrase(phrase))
                }
                let delBtn = UIButton(type: .system)
                delBtn.setImage(UIImage(systemName: "trash"), for: .normal)
                delBtn.accessibilityLabel = L10n.text("移除短语，\(phrase)", "Remove phrase, \(phrase)")
                delBtn.tintColor = .systemRed
                delBtn.widthAnchor.constraint(equalToConstant: 36).isActive = true
                delBtn.addAction(UIAction { [weak self] _ in self?.onAction?(.removePhrase(phrase)) }, for: .touchUpInside)
                row.addArrangedSubview(insertBtn)
                row.addArrangedSubview(delBtn)
                row.heightAnchor.constraint(equalToConstant: 38).isActive = true
                contentStack.addArrangedSubview(row)
            }
        }
    }

    private func renderVoice(_ state: State) {
        let startBtn = makeActionChip(title: L10n.text("开始语音输入", "Start Dictation"), icon: state.hasStandby && !state.endingStandby ? "mic.fill" : "mic", active: true) { [weak self] in
            self?.onAction?(.startVoice)
        }
        startBtn.heightAnchor.constraint(equalToConstant: 44).isActive = true
        contentStack.addArrangedSubview(startBtn)

        if state.hasUninsertedVoice {
            let insertBtn = makeActionChip(title: L10n.text("插入上段听写", "Insert Last Transcript"), icon: "text.badge.plus", active: false) { [weak self] in
                self?.onAction?(.insertLatestVoice)
            }
            insertBtn.heightAnchor.constraint(equalToConstant: 44).isActive = true
            contentStack.addArrangedSubview(insertBtn)
        }
        if state.hasStandby {
            let endBtn = makeActionChip(title: state.endingStandby ? L10n.text("正在结束连续听写…", "Ending Continuous Dictation…") : L10n.text("结束连续听写", "End Continuous Dictation"),
                                        icon: "power",
                                        active: false) { [weak self] in self?.onAction?(.endStandby) }
            endBtn.isEnabled = !state.endingStandby
            endBtn.heightAnchor.constraint(equalToConstant: 44).isActive = true
            contentStack.addArrangedSubview(endBtn)
        }
    }

    private func navigate(to target: Page) {
        page = target
        if let lastState { render(lastState) }
    }

    private func makeTile(icon: String, title: String, subtitle: String, active: Bool, action: @escaping () -> Void) -> UIButton {
        let btn = UIButton(type: .custom)
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = active ? Self.activeTileColor : Self.tileColor
        config.baseForegroundColor = active ? YahTheme.accentUIColor : .label
        config.background.cornerRadius = 12
        config.image = UIImage(systemName: icon, withConfiguration: Self.tileIconConfig)
        config.imagePlacement = .top
        config.imagePadding = 6
        config.title = title
        config.subtitle = subtitle
        config.titleAlignment = .center
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attr in
            var out = attr
            out.font = .systemFont(ofSize: 13, weight: .medium)
            return out
        }
        config.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attr in
            var out = attr
            out.font = .systemFont(ofSize: 11, weight: .regular)
            out.foregroundColor = active ? YahTheme.accentUIColor : UIColor.secondaryLabel
            return out
        }
        btn.configuration = config
        btn.titleLabel?.adjustsFontSizeToFitWidth = true
        btn.titleLabel?.minimumScaleFactor = 0.8
        btn.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return btn
    }

    private func addOptionGrid(_ options: [Option], onSelect: @escaping (String) -> Void) {
        var index = 0
        while index < options.count {
            let row = UIStackView()
            row.distribution = .fillEqually
            row.spacing = 8
            row.heightAnchor.constraint(equalToConstant: 44).isActive = true
            for col in 0..<2 {
                if index + col < options.count {
                    let opt = options[index + col]
                    row.addArrangedSubview(makeActionChip(
                        title: opt.title,
                        icon: opt.selected ? "checkmark.circle.fill" : nil,
                        active: opt.selected
                    ) { onSelect(opt.id) })
                } else {
                    row.addArrangedSubview(UIView())
                }
            }
            contentStack.addArrangedSubview(row)
            index += 2
        }
    }

    private func makeSegmentedRow(title: String, items: [(String, Int)], selected: Int, onSelect: @escaping (Int) -> Void) -> UIView {
        let row = UIStackView()
        row.spacing = 8
        row.alignment = .center
        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .secondaryLabel
        label.widthAnchor.constraint(equalToConstant: 64).isActive = true
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.8
        row.addArrangedSubview(label)

        let pills = UIStackView()
        pills.distribution = .fillEqually
        pills.spacing = 6
        for (name, value) in items {
            let chip = makeActionChip(title: name, icon: nil, active: value == selected) { onSelect(value) }
            pills.addArrangedSubview(chip)
        }
        pills.heightAnchor.constraint(equalToConstant: 36).isActive = true
        row.addArrangedSubview(pills)
        return row
    }

    private func makeActionChip(title: String, icon: String?, active: Bool, action: @escaping () -> Void) -> UIButton {
        let btn = UIButton(type: .custom)
        var config = UIButton.Configuration.filled()
        config.title = title
        config.image = icon.flatMap { UIImage(systemName: $0, withConfiguration: Self.chipIconConfig) }
        config.imagePadding = 5
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
        config.baseBackgroundColor = active ? Self.activeTileColor : Self.tileColor
        config.baseForegroundColor = active ? YahTheme.accentUIColor : .label
        config.background.cornerRadius = 10
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attr in
            var out = attr
            out.font = .systemFont(ofSize: 13, weight: active ? .semibold : .regular)
            return out
        }
        btn.configuration = config
        btn.titleLabel?.adjustsFontSizeToFitWidth = true
        btn.titleLabel?.minimumScaleFactor = 0.8
        btn.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return btn
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}

private struct KeyboardAppearance {
    enum Level: Int, CaseIterable { case small = -1, standard = 0, large = 1 }
    var height: Level = .standard
    var font: Level = .standard
    var haptics = false
    var flickSymbols = true

    static var saved: Self {
        let defaults = UserDefaults.standard
        return Self(height: Level(rawValue: defaults.integer(forKey: "keyboardAppearance.height")) ?? .standard,
                    font: Level(rawValue: defaults.integer(forKey: "keyboardAppearance.font")) ?? .standard,
                    haptics: defaults.bool(forKey: "keyboardAppearance.haptics"),
                    flickSymbols: savedFlickSymbols)
    }

    private static let flickSymbolsKey = "flickSymbols"
    private static let legacyFlickSymbolsKey = "keyboardAppearance.flickSymbols"

    // The App Group value is the source of truth; fall back to the legacy keyboard-only value once.
    static var savedFlickSymbols: Bool {
        if let shared = L10n.sharedDefaults?.object(forKey: flickSymbolsKey) as? Bool {
            return shared
        }
        return UserDefaults.standard.object(forKey: legacyFlickSymbolsKey) as? Bool ?? true
    }

    func save() {
        let defaults = UserDefaults.standard
        defaults.set(height.rawValue, forKey: "keyboardAppearance.height")
        defaults.set(font.rawValue, forKey: "keyboardAppearance.font")
        defaults.set(haptics, forKey: "keyboardAppearance.haptics")
        defaults.removeObject(forKey: Self.legacyFlickSymbolsKey)
        L10n.sharedDefaults?.set(flickSymbols, forKey: Self.flickSymbolsKey)
    }
}

// Store only opaque recording, result and document IDs in the extension's own sandbox.
// Exclusive creation prevents two keyboard instances from inserting one result twice.
private enum VoiceDelivery {
    private static let ensuredDirectory: URL? = {
        guard let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("YahVoiceDelivery", isDirectory: true) else { return nil }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        } catch {
            return nil
        }
    }()
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    private static func file(_ prefix: String, _ id: UUID) -> URL? {
        ensuredDirectory?.appendingPathComponent(prefix + id.uuidString)
    }

    static func origin(for recording: UUID) -> UUID? {
        guard let url = file("origin-", recording), let data = try? Data(contentsOf: url),
              let value = String(data: data, encoding: .utf8) else { return nil }
        return UUID(uuidString: value)
    }

    static func latestUninserted() -> VoiceHandoff? {
        if let latest = VoiceHandoff.pending(), !wasInserted(latest.id) { return latest }
        for id in recordings(in: nil).reversed() {
            if let item = VoiceHandoff.pending(for: id), !wasInserted(item.id) { return item }
        }
        return nil
    }

    static func recordings(in document: UUID?) -> [UUID] {
        guard let directory = ensuredDirectory, let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.creationDateKey]) else { return [] }
        return files.compactMap { url -> (UUID, Date)? in
            let name = url.lastPathComponent
            guard name.hasPrefix("origin-"), let id = UUID(uuidString: String(name.dropFirst(7))) else { return nil }
            if let document, (try? Data(contentsOf: url)) != Data(document.uuidString.utf8) { return nil }
            return (id, (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast)
        }.sorted { $0.1 < $1.1 }.map { $0.0 }
    }

    static func bind(_ recording: UUID, to document: UUID) -> UUID? {
        if let prior = origin(for: recording) { return prior }
        guard let url = file("origin-", recording) else { return nil }
        do {
            try Data(document.uuidString.utf8).write(to: url, options: .withoutOverwriting)
            return document
        } catch { return origin(for: recording) }
    }

    @discardableResult
    static func rebind(_ recording: UUID, to document: UUID) -> UUID? {
        guard let url = file("origin-", recording) else { return nil }
        do {
            try Data(document.uuidString.utf8).write(to: url, options: .atomic)
            return document
        } catch { return origin(for: recording) }
    }

    static func wasInserted(_ id: UUID) -> Bool {
        if UserDefaults.standard.string(forKey: "lastInsertedVoice") == id.uuidString { return true }
        return file("inserted-", id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    static func claim(_ id: UUID) -> Bool {
        guard !wasInserted(id), let url = file("inserted-", id) else { return false }
        do { try Data().write(to: url, options: .withoutOverwriting) }
        catch { return false }
        UserDefaults.standard.set(id.uuidString, forKey: "lastInsertedVoice")
        return true
    }

    static func prune() {
        guard let directory = ensuredDirectory, let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.creationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-86_400)
        for url in urls {
            if let stamp = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate, stamp < cutoff {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    struct ArmedOrigin: Codable {
        let launchID: UUID
        let document: UUID?
        let issued: Date
        let expires: Date
    }

    static func saveArmedOrigin(launchID: UUID, document: UUID, lifetime: TimeInterval = 90) throws {
        guard let url = file("armed-origin-", launchID) else { throw CocoaError(.fileWriteNoPermission) }
        let now = Date()
        let origin = ArmedOrigin(launchID: launchID, document: document, issued: now, expires: now.addingTimeInterval(lifetime))
        try encoder.encode(origin).write(to: url, options: .atomic)
    }

    static func armedOrigin(for launchID: UUID) -> ArmedOrigin? {
        guard let url = file("armed-origin-", launchID),
              let data = try? Data(contentsOf: url),
              let origin = try? decoder.decode(ArmedOrigin.self, from: data),
              origin.launchID == launchID, origin.expires > Date() else { return nil }
        return origin
    }

    static func clearArmedOrigin(_ launchID: UUID) {
        guard let url = file("armed-origin-", launchID) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func markCancelled(_ recording: UUID) {
        guard let url = file("cancelled-", recording) else { return }
        try? Data().write(to: url, options: .atomic)
    }

    static func wasCancelled(_ recording: UUID) -> Bool {
        file("cancelled-", recording).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }
}

extension KeyboardController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        composition.spelling.isEmpty
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

/// Personal phrases live in the keyboard's own container.
final class PhraseBook {
    private let defaults: UserDefaults
    private let key = "personalPhrases"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var entries: [String] { defaults.stringArray(forKey: key) ?? [] }

    func add(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        defaults.set([text] + entries.filter { $0 != text }, forKey: key)
    }

    func remove(_ text: String) {
        defaults.set(entries.filter { $0 != text }, forKey: key)
    }
}

private final class SymbolFlick: UISwipeGestureRecognizer {
    var symbol: Character?
}

private class PreviewKeyButton: UIButton {
    enum PreviewState { case pressed, released, cancelled }
    var updatePreview: ((PreviewKeyButton, PreviewState) -> Void)?
    private var touchIsInside = false

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let tracking = super.beginTracking(touch, with: event)
        touchIsInside = tracking
        if tracking { updatePreview?(self, .pressed) }
        return tracking
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let tracking = super.continueTracking(touch, with: event)
        let inside = tracking && bounds.contains(touch.location(in: self))
        if touchIsInside != inside {
            touchIsInside = inside
            updatePreview?(self, inside ? .pressed : .cancelled)
        }
        return tracking
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        let inside = touch.map { bounds.contains($0.location(in: self)) } ?? false
        updatePreview?(self, inside ? .released : .cancelled)
        touchIsInside = false
        super.endTracking(touch, with: event)
    }

    override func cancelTracking(with event: UIEvent?) {
        updatePreview?(self, .cancelled)
        touchIsInside = false
        super.cancelTracking(with: event)
    }
}

private final class KeyPressPreview: UIView {
    private let silhouette = CAShapeLayer()
    private let glyph = UILabel()
    private weak var source: UIButton?
    private var shownAt: CFTimeInterval = 0
    private var dismissal: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        layer.addSublayer(silhouette)
        silhouette.shadowColor = UIColor.black.cgColor
        silhouette.shadowOpacity = 0.24
        silhouette.shadowRadius = 4
        silhouette.shadowOffset = CGSize(width: 0, height: 2)
        glyph.textAlignment = .center
        glyph.textColor = .label
        glyph.adjustsFontSizeToFitWidth = true
        glyph.minimumScaleFactor = 0.75
        addSubview(glyph)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ title: String, for key: UIButton, in container: UIView, font: UIFont) {
        let cap = key.convert(key.bounds, to: container).insetBy(dx: 2, dy: 3)
        let width = min(container.bounds.width - 8, max(52, cap.width + 22))
        let height = min(max(38, cap.height + 5), cap.minY - container.bounds.minY - 3)
        guard cap.width > 0, cap.height > 0, width > 0, height > 0 else { return }
        let left = min(max(cap.midX - width / 2, container.bounds.minX + 4), container.bounds.maxX - width - 4)
        let top = cap.minY - height
        let frame = CGRect(x: min(left, cap.minX), y: top, width: max(left + width, cap.maxX) - min(left, cap.minX),
                           height: cap.maxY - top)

        dismiss()
        source = key
        shownAt = CACurrentMediaTime()
        self.frame = frame
        let bubble = CGRect(x: left - frame.minX, y: 0, width: width, height: max(1, height - 5))
        let stem = cap.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let path = Self.outline(bubble: bubble, stem: stem)
        silhouette.path = path.cgPath
        silhouette.shadowPath = path.cgPath
        silhouette.fillColor = (container.traitCollection.userInterfaceStyle == .dark
            ? UIColor(white: 0.38, alpha: 1) : .white).cgColor
        glyph.font = font.withSize(min(42, font.pointSize * 1.5))
        glyph.text = title
        glyph.frame = bubble.insetBy(dx: 4, dy: 0)
        container.addSubview(self)
    }

    func release(_ key: UIButton) {
        guard source === key else { return }
        // Keep a very quick tap visible for at least a few frames.
        let remaining = 0.10 - (CACurrentMediaTime() - shownAt)
        guard remaining > 0 else { dismiss(); return }
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    func cancel(_ key: UIButton) {
        if source === key { dismiss() }
    }

    func cancelTracking() {
        if dismissal == nil { dismiss() }
    }

    func dismiss() {
        dismissal?.cancel()
        dismissal = nil
        source = nil
        removeFromSuperview()
    }

    private static func outline(bubble: CGRect, stem: CGRect) -> UIBezierPath {
        let radius = min(9, bubble.height / 2, stem.width / 2, stem.height / 2)
        let shoulder = min(6, bubble.height / 2)
        let path = UIBezierPath()
        path.move(to: CGPoint(x: bubble.minX + radius, y: 0))
        path.addLine(to: CGPoint(x: bubble.maxX - radius, y: 0))
        path.addQuadCurve(to: CGPoint(x: bubble.maxX, y: radius), controlPoint: CGPoint(x: bubble.maxX, y: 0))
        path.addLine(to: CGPoint(x: bubble.maxX, y: bubble.maxY - shoulder))
        path.addCurve(to: CGPoint(x: stem.maxX, y: stem.minY + shoulder),
                      controlPoint1: CGPoint(x: bubble.maxX, y: bubble.maxY),
                      controlPoint2: CGPoint(x: stem.maxX, y: stem.minY))
        path.addLine(to: CGPoint(x: stem.maxX, y: stem.maxY - radius))
        path.addQuadCurve(to: CGPoint(x: stem.maxX - radius, y: stem.maxY), controlPoint: CGPoint(x: stem.maxX, y: stem.maxY))
        path.addLine(to: CGPoint(x: stem.minX + radius, y: stem.maxY))
        path.addQuadCurve(to: CGPoint(x: stem.minX, y: stem.maxY - radius), controlPoint: CGPoint(x: stem.minX, y: stem.maxY))
        path.addLine(to: CGPoint(x: stem.minX, y: stem.minY + shoulder))
        path.addCurve(to: CGPoint(x: bubble.minX, y: bubble.maxY - shoulder),
                      controlPoint1: CGPoint(x: stem.minX, y: stem.minY),
                      controlPoint2: CGPoint(x: bubble.minX, y: bubble.maxY))
        path.addLine(to: CGPoint(x: bubble.minX, y: radius))
        path.addQuadCurve(to: CGPoint(x: bubble.minX + radius, y: 0), controlPoint: CGPoint(x: bubble.minX, y: 0))
        path.close()
        return path
    }
}

private final class LetterButton: PreviewKeyButton {
    var code: Character?
    private var neighbourPoint: CGPoint?

    func takeNeighbourPoint() -> CGPoint? {
        defer { neighbourPoint = nil }
        return neighbourPoint
    }

    override func cancelTracking(with event: UIEvent?) {
        neighbourPoint = nil
        super.cancelTracking(with: event)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let point = touch.location(in: self)
        let xMargin = min(10, bounds.width * 0.2)
        let yMargin = min(9, bounds.height * 0.2)
        // Project through the closest edge only. The real layout accounts for staggered
        // rows, wide nine-key buttons, landscape size, and adjacent non-letter controls.
        let edges: [(distance: CGFloat, beyond: CGPoint)] = [
            (point.x / xMargin, CGPoint(x: bounds.minX - 2, y: point.y)),
            ((bounds.maxX - point.x) / xMargin, CGPoint(x: bounds.maxX + 2, y: point.y)),
            (point.y / yMargin, CGPoint(x: point.x, y: bounds.minY - 2)),
            ((bounds.maxY - point.y) / yMargin, CGPoint(x: point.x, y: bounds.maxY + 2))
        ]
        let closest = edges.min { $0.distance < $1.distance }
        neighbourPoint = closest.flatMap { $0.distance < 1 ? $0.beyond : nil }
        return super.beginTracking(touch, with: event)
    }
}

private final class CandidateStripButton: UIButton {
    var onTap: ((KeyboardController) -> Void)?
    var normalBackgroundColor: UIColor = .clear
    var configuredFont: UIFont?
}
