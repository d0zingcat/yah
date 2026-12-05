import SwiftUI
import UIKit

struct KeyboardVoiceLink: View {
    let title: String
    let isStandbyReady: Bool
    let onRequest: () -> URL?
    let onRejected: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            guard let url = onRequest() else { return }
            openURL(url) { accepted in
                if !accepted { onRejected() }
            }
        } label: {
            Label(title, systemImage: isStandbyReady ? "mic.fill" : "mic")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                .fixedSize()
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(title)
        .accessibilityValue(isStandbyReady
            ? L10n.text("可直接后台录音", "Ready for direct dictation")
            : L10n.text("需先切到主 App", "Will switch to YaH first"))
        .accessibilityIdentifier("keyboard-direct-voice")
    }
}

private enum KeyboardVoiceWaveform {
    static let barCount = 7
    static let minimumHeight: CGFloat = 6
    static let maximumHeight: CGFloat = 50
    static let envelope: [CGFloat] = [0.45, 0.72, 0.92, 1, 0.92, 0.72, 0.45]

    static func response(to level: Float) -> CGFloat {
        guard level.isFinite, level >= 0.08 else { return 0 }
        let normalized = CGFloat((min(1, level) - 0.08) / 0.92)
        return 1.4 * normalized / (1 + 0.4 * normalized)
    }

    static func energies(for levels: [Float]) -> [CGFloat] {
        let recent = levels.suffix(barCount)
        return Array(repeating: 0, count: barCount - recent.count) + recent.map { response(to: $0) }
    }

    static func heights(for energies: [CGFloat]) -> [CGFloat] {
        let current = energies.last ?? 0
        return energies.enumerated().map { index, sample in
            minimumHeight + (maximumHeight - minimumHeight) * envelope[index] * (0.75 * current + 0.25 * sample)
        }
    }
}

private final class KeyboardOrbWaveformView: UIView {
    enum Mode { case idle, starting, listening, finishing }

    // CADisplayLink retains its target. Keep the target from retaining the view.
    private final class AnimationTarget: NSObject {
        weak var orb: KeyboardOrbWaveformView?

        @MainActor @objc func step(_ link: CADisplayLink) {
            orb?.step(at: link.timestamp)
        }
    }

    private static let restingBarHeights = Array(repeating: KeyboardVoiceWaveform.minimumHeight, count: KeyboardVoiceWaveform.barCount)
    private var targetEnergies = Array(repeating: CGFloat.zero, count: KeyboardVoiceWaveform.barCount)
    private var targetBarHeights = restingBarHeights
    private var barHeights = restingBarHeights
    private var energy: CGFloat = 0
    private var coreScale: CGFloat = 1
    private var displayLink: CADisplayLink?
    private var lastFrame: CFTimeInterval?
    private var elapsed: CGFloat = 0
    private var ripplePhase: CGFloat = 0
    private var mode: Mode = .idle

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateAnimation),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { displayLink?.invalidate() }

    // Keep the pill's layout footprint while giving its ripples room to draw.
    override var alignmentRectInsets: UIEdgeInsets {
        UIEdgeInsets(top: 20, left: 32, bottom: 20, right: 32)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateAnimation()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            setNeedsDisplay()
        }
    }

    func update(levels: [Float], mode: Mode) {
        targetEnergies = KeyboardVoiceWaveform.energies(for: mode == .listening ? levels : [])
        targetBarHeights = mode == .listening ? KeyboardVoiceWaveform.heights(for: targetEnergies) : Self.restingBarHeights
        guard self.mode != mode else {
            if displayLink == nil {
                barHeights = targetBarHeights
                energy = targetEnergies.last ?? 0
                setNeedsDisplay()
            }
            return
        }
        self.mode = mode
        elapsed = 0
        ripplePhase = 0
        setNeedsDisplay()
        updateAnimation()
    }

    @objc private func updateAnimation() {
        guard window != nil, mode != .idle, !UIAccessibility.isReduceMotionEnabled else {
            displayLink?.invalidate()
            displayLink = nil
            lastFrame = nil
            elapsed = 0
            ripplePhase = 0
            energy = targetEnergies.last ?? 0
            coreScale = 1
            barHeights = targetBarHeights
            setNeedsDisplay()
            return
        }

        guard displayLink == nil else { return }
        let target = AnimationTarget()
        target.orb = self
        let link = CADisplayLink(target: target, selector: #selector(AnimationTarget.step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func step(at timestamp: CFTimeInterval) {
        let delta = CGFloat(max(0, min(0.05, timestamp - (lastFrame ?? timestamp))))
        lastFrame = timestamp
        elapsed += delta

        let targetEnergy = targetEnergies.last ?? 0
        let energySpeed: CGFloat = targetEnergy > energy ? 18 : 10
        energy += (targetEnergy - energy) * (1 - exp(-energySpeed * delta))

        let breathing = mode == .listening ? (0.012 + energy * 0.055) * (0.5 + 0.5 * sin(elapsed * 2.4)) : 0
        let targetScale = 1 + breathing
        coreScale += (targetScale - coreScale) * (1 - exp(-12 * delta))
        ripplePhase += delta * (1 + energy * 1.3) / 1.55

        for index in barHeights.indices {
            var target = targetBarHeights[index]
            if mode == .listening {
                let phase = elapsed * 6.5 - CGFloat(index) * 0.9
                let wave = 0.5 + 0.5 * sin(phase)
                let harmonic = 0.5 + 0.5 * sin(elapsed * 9.2 + CGFloat(index) * 1.7)
                let quietHeight = 8 + 8 * wave
                let speechEnergy = 0.75 * energy + 0.25 * targetEnergies[index]
                let speechHeight = KeyboardVoiceWaveform.minimumHeight
                    + (KeyboardVoiceWaveform.maximumHeight - KeyboardVoiceWaveform.minimumHeight)
                    * KeyboardVoiceWaveform.envelope[index] * speechEnergy * (0.45 + 0.35 * wave + 0.20 * harmonic)
                let speechBlend = min(1, energy * 5)
                target = quietHeight * (1 - speechBlend) + speechHeight * speechBlend
            }
            let difference = target - barHeights[index]
            let speed: CGFloat = difference > 0 ? 45 : 16
            barHeights[index] += difference * (1 - exp(-speed * delta))
        }
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        guard bounds.width > 1, bounds.height > 1 else { return }
        let ink = UIColor.label.resolvedColor(with: traitCollection)
        let pillInk = UIColor(white: 0.10, alpha: 1)
        let finishing = mode == .finishing

        let pillSize = CGSize(
            width: max(0, min(220, (bounds.width - 44) / 1.067)),
            height: max(0, min(84, (bounds.height - 25) / 1.067))
        )
        let baseRect = CGRect(
            x: center.x - pillSize.width / 2,
            y: center.y - pillSize.height / 2,
            width: pillSize.width,
            height: pillSize.height
        )
        let pulse = coreScale
        let coreRect = CGRect(
            x: center.x - baseRect.width * pulse / 2,
            y: center.y - baseRect.height * pulse / 2,
            width: baseRect.width * pulse,
            height: baseRect.height * pulse
        )
        let fill = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.90, alpha: 1)
                : UIColor(white: 0.97, alpha: 1)
        }

        if !finishing, displayLink != nil {
            for ring in 0..<3 {
                let progress = (ripplePhase + CGFloat(ring) / 3).truncatingRemainder(dividingBy: 1)
                let expansion = 5 + progress * 16
                let rippleRect = coreRect.insetBy(dx: -expansion, dy: -expansion * 0.55)
                let alpha = (0.20 + energy * 0.22) * (1 - progress)
                let ripple = UIBezierPath(roundedRect: rippleRect, cornerRadius: rippleRect.height / 2)
                ripple.lineWidth = 1.75
                ink.withAlphaComponent(alpha).setStroke()
                ripple.stroke()
            }
        }

        fill.setFill()
        UIBezierPath(roundedRect: coreRect, cornerRadius: coreRect.height / 2).fill()

        if finishing {
            drawLoadingRing(at: center, radius: 12, color: pillInk)
            return
        }

        let icon = UIImage(
            systemName: "mic.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .medium)
        )
        let iconRect = CGRect(x: center.x - 51, y: center.y - 13, width: 26, height: 26)
        icon?.withTintColor(pillInk, renderingMode: .alwaysOriginal).draw(in: iconRect)

        let barWidth: CGFloat = 4
        let pitch: CGFloat = 10
        let startX = center.x - 13
        for (index, height) in barHeights.enumerated() {
            let bar = CGRect(x: startX + CGFloat(index) * pitch, y: center.y - height / 2, width: barWidth, height: height)
            pillInk.withAlphaComponent(0.72 + energy * 0.28).setFill()
            UIBezierPath(roundedRect: bar, cornerRadius: barWidth / 2).fill()
        }
    }

    private func drawLoadingRing(at center: CGPoint, radius: CGFloat, color: UIColor) {
        let lineWidth = max(2, radius * 0.16)
        let track = circlePath(at: center, radius: radius)
        track.lineWidth = lineWidth
        color.withAlphaComponent(0.22).setStroke()
        track.stroke()

        let rotation = (elapsed / 0.9).truncatingRemainder(dividingBy: 1) * 2 * .pi
        let startAngle = rotation - .pi / 2
        let arc = UIBezierPath(arcCenter: center, radius: radius, startAngle: startAngle,
                               endAngle: startAngle + .pi * 0.7, clockwise: true)
        arc.lineWidth = lineWidth
        arc.lineCapStyle = .round
        color.setStroke()
        arc.stroke()
    }

    private func drawCircle(at center: CGPoint, radius: CGFloat, color: UIColor) {
        color.setFill()
        circlePath(at: center, radius: radius).fill()
    }

    private func circlePath(at center: CGPoint, radius: CGFloat) -> UIBezierPath {
        UIBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }
}

final class KeyboardVoicePanel: UIView, UIGestureRecognizerDelegate {
    enum DirectMode: Equatable { case permissions, starting, listening, finishing, failed }
    var onCancel: (() -> Void)?
    var onStop: (() -> Void)?
    var onEndStandby: (() -> Void)?
    var onPanelTap: (() -> Void)?
    var onPrimaryAction: (() -> Void)?
    var onAuthorize: (() -> Void)?

    private let orbView = KeyboardOrbWaveformView()
    private let statusLabel = UILabel()
    private let draftLabel = UILabel()
    private let cancelButton = UIButton(type: .system)
    private let permissionMessage = UILabel()
    private let permissionButton = UIButton(type: .system)
    private let permissionCancelButton = UIButton(type: .system)
    private let settingsContainer = UIView()
    private let permissionContent = UIStackView()
    private let activeContainer = UIView()
    private var directMode: DirectMode?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        activeContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(activeContainer)

        orbView.translatesAutoresizingMaskIntoConstraints = false
        activeContainer.addSubview(orbView)

        statusLabel.font = .systemFont(ofSize: 14, weight: .regular)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .center
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        activeContainer.addSubview(statusLabel)

        draftLabel.font = .preferredFont(forTextStyle: .footnote)
        draftLabel.textColor = .label
        draftLabel.numberOfLines = 1
        draftLabel.lineBreakMode = .byTruncatingHead
        draftLabel.textAlignment = .center
        draftLabel.translatesAutoresizingMaskIntoConstraints = false
        activeContainer.addSubview(draftLabel)

        var cancelConfig = UIButton.Configuration.filled()
        cancelConfig.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        cancelConfig.cornerStyle = .capsule
        cancelConfig.baseBackgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.24, alpha: 1) : UIColor.black.withAlphaComponent(0.08) }
        cancelConfig.baseForegroundColor = .secondaryLabel
        cancelButton.configuration = cancelConfig
        cancelButton.accessibilityIdentifier = "voice-panel-cancel"
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        activeContainer.addSubview(cancelButton)

        permissionMessage.font = .preferredFont(forTextStyle: .body)
        permissionMessage.adjustsFontForContentSizeCategory = true
        permissionMessage.textColor = .secondaryLabel
        permissionMessage.numberOfLines = 0
        permissionMessage.textAlignment = .center
        permissionButton.accessibilityIdentifier = "voice-permission-authorize"
        permissionButton.addAction(UIAction { [weak self] _ in self?.onAuthorize?() }, for: .touchUpInside)
        settingsContainer.heightAnchor.constraint(equalToConstant: 36).isActive = true

        permissionCancelButton.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        let permissionActions = UIStackView(arrangedSubviews: [permissionCancelButton, permissionButton])
        permissionActions.spacing = 10
        permissionActions.distribution = .fillEqually
        permissionActions.translatesAutoresizingMaskIntoConstraints = false
        permissionActions.heightAnchor.constraint(equalToConstant: 42).isActive = true

        permissionContent.axis = .vertical
        permissionContent.spacing = 10
        permissionContent.alignment = .center
        permissionContent.addArrangedSubview(permissionMessage)
        permissionContent.addArrangedSubview(permissionActions)
        permissionContent.addArrangedSubview(settingsContainer)
        permissionContent.translatesAutoresizingMaskIntoConstraints = false
        permissionContent.isHidden = true
        addSubview(permissionContent)

        let preferredOrbSize = orbView.widthAnchor.constraint(equalToConstant: 220)
        preferredOrbSize.priority = .defaultHigh
        NSLayoutConstraint.activate([
            activeContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            activeContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            activeContainer.topAnchor.constraint(equalTo: topAnchor),
            activeContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            cancelButton.topAnchor.constraint(equalTo: activeContainer.topAnchor, constant: 10),
            cancelButton.trailingAnchor.constraint(equalTo: activeContainer.trailingAnchor, constant: -12),
            cancelButton.widthAnchor.constraint(equalToConstant: 30),
            cancelButton.heightAnchor.constraint(equalToConstant: 30),

            draftLabel.topAnchor.constraint(equalTo: activeContainer.topAnchor, constant: 12),
            draftLabel.leadingAnchor.constraint(equalTo: activeContainer.leadingAnchor, constant: 48),
            draftLabel.trailingAnchor.constraint(equalTo: activeContainer.trailingAnchor, constant: -48),

            orbView.centerXAnchor.constraint(equalTo: activeContainer.centerXAnchor),
            orbView.centerYAnchor.constraint(equalTo: activeContainer.centerYAnchor, constant: -8),
            orbView.topAnchor.constraint(greaterThanOrEqualTo: draftLabel.bottomAnchor, constant: 2),
            orbView.widthAnchor.constraint(lessThanOrEqualTo: activeContainer.widthAnchor, constant: -24),
            orbView.heightAnchor.constraint(equalToConstant: 88),
            preferredOrbSize,

            statusLabel.topAnchor.constraint(equalTo: orbView.bottomAnchor, constant: 4),
            statusLabel.bottomAnchor.constraint(lessThanOrEqualTo: activeContainer.bottomAnchor, constant: -8),
            statusLabel.leadingAnchor.constraint(equalTo: activeContainer.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: activeContainer.trailingAnchor, constant: -16),

            permissionContent.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            permissionContent.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            permissionContent.centerYAnchor.constraint(equalTo: centerYAnchor),
            permissionActions.widthAnchor.constraint(equalTo: permissionContent.widthAnchor),
            permissionMessage.widthAnchor.constraint(equalTo: permissionContent.widthAnchor),
            settingsContainer.widthAnchor.constraint(equalTo: permissionContent.widthAnchor)
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(handlePanelTap))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refreshDisplayLanguage() {
        cancelButton.accessibilityLabel = L10n.text("取消录音", "Cancel Recording")
        let speechLanguage = L10n.language.rawValue
        cancelButton.accessibilityLanguage = speechLanguage
        permissionButton.accessibilityLanguage = speechLanguage
        permissionCancelButton.accessibilityLanguage = speechLanguage
        permissionButton.setTitle(L10n.text("立即开启", "Enable"), for: .normal)
        permissionCancelButton.setTitle(L10n.text("取消", "Cancel"), for: .normal)
    }

    func setSettingsView(_ settingsView: UIView) {
        settingsView.translatesAutoresizingMaskIntoConstraints = false
        settingsContainer.addSubview(settingsView)
        NSLayoutConstraint.activate([
            settingsView.leadingAnchor.constraint(equalTo: settingsContainer.leadingAnchor),
            settingsView.trailingAnchor.constraint(equalTo: settingsContainer.trailingAnchor),
            settingsView.topAnchor.constraint(equalTo: settingsContainer.topAnchor),
            settingsView.bottomAnchor.constraint(equalTo: settingsContainer.bottomAnchor)
        ])
    }

    func hide() {
        isHidden = true
        directMode = nil
        orbView.update(levels: [], mode: .idle)
    }

    func renderDirect(title: String, message: String, levels: [Float], mode: DirectMode, actionTitle: String?) {
        directMode = mode
        let isPermissionOrFailed = (mode == .permissions || mode == .failed)
        activeContainer.isHidden = isPermissionOrFailed
        permissionContent.isHidden = !isPermissionOrFailed

        if isPermissionOrFailed {
            orbView.update(levels: [], mode: .idle)
            permissionMessage.text = message
            permissionButton.isHidden = mode != .permissions
            permissionButton.isEnabled = mode == .permissions
            settingsContainer.isHidden = mode != .failed
            return
        }

        statusLabel.text = title
        let trimmed = message.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        draftLabel.text = trimmed
        draftLabel.isHidden = trimmed.isEmpty
        cancelButton.isHidden = mode == .finishing
        cancelButton.isEnabled = mode == .listening || mode == .starting

        let orbMode: KeyboardOrbWaveformView.Mode
        switch mode {
        case .listening: orbMode = .listening
        case .starting: orbMode = .starting
        case .finishing: orbMode = .finishing
        case .permissions, .failed: orbMode = .idle
        }
        orbView.update(levels: levels, mode: orbMode)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard directMode == .listening else { return false }
        var touchedView = touch.view
        while let current = touchedView {
            if current is UIButton { return false }
            if current === self { break }
            touchedView = current.superview
        }
        return true
    }

    @objc private func handlePanelTap() {
        guard directMode == .listening else { return }
        onPanelTap?()
    }
}
