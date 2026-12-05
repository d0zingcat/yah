import ActivityKit
import SwiftUI
import WidgetKit

@main
struct YahLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        VoiceLiveActivityWidget()
    }
}

struct VoiceLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VoiceStandbyAttributes.self) { context in
            HStack {
                leadingIcon(context.state)
                status(context.state)
                Spacer()
                actions(context)
            }
            .padding()
            .activityBackgroundTint(.black)
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { leadingIcon(context.state) }
                DynamicIslandExpandedRegion(.trailing) { status(context.state) }
                DynamicIslandExpandedRegion(.bottom) { actions(context) }
            } compactLeading: {
                leadingIcon(context.state)
            } compactTrailing: {
                compactStatus(context.state)
            } minimal: {
                minimalActivity(context.state)
            }
        }
    }

    @ViewBuilder
    private func leadingIcon(_ state: VoiceStandbyAttributes.ContentState) -> some View {
        switch state.phase {
        case .listening:
            Image(systemName: "mic.circle.fill")
                .foregroundStyle(.blue)
                .accessibilityLabel(L10n.text("YaH 语音", "YaH Dictation"))
        case .transcribing:
            Image(systemName: "ellipsis.circle.fill")
                .foregroundStyle(.secondary)
                .accessibilityLabel(L10n.text("正在转写", "Transcribing"))
        case .standby:
            Image(systemName: "circle.dotted")
                .foregroundStyle(.secondary)
                .accessibilityLabel(L10n.text("语音待机", "Dictation Standby"))
        }
    }

    private func minimalActivity(_ state: VoiceStandbyAttributes.ContentState) -> some View {
        ZStack {
            Circle().fill(state.phase == .listening ? .blue : .secondary.opacity(0.35))
            Image(systemName: state.phase == .listening ? "waveform" : (state.phase == .transcribing ? "ellipsis" : "circle.fill"))
                .font(.system(size: state.phase == .standby ? 6 : 11, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: 22, height: 22)
        .accessibilityLabel(L10n.text("YaH 语音", "YaH Dictation"))
    }

    @ViewBuilder
    private func compactStatus(_ state: VoiceStandbyAttributes.ContentState) -> some View {
        switch state.phase {
        case .listening:
            if let started = state.started {
                Text(started, style: .timer)
                    .font(.caption2.monospacedDigit())
                    .environment(\.locale, L10n.locale)
                    .foregroundStyle(.blue)
            } else {
                Image(systemName: "waveform")
                    .font(.caption2)
                    .foregroundStyle(.blue)
            }
        case .transcribing:
            Image(systemName: "ellipsis")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .standby:
            Text(L10n.text("就绪", "Ready"))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func status(_ state: VoiceStandbyAttributes.ContentState) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(state.phase.title)
                .font(.headline)
                .lineLimit(2)
            if state.phase == .listening, let started = state.started {
                Text(started, style: .timer)
                    .font(.caption.monospacedDigit())
                    .environment(\.locale, L10n.locale)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func actions(_ context: ActivityViewContext<VoiceStandbyAttributes>) -> some View {
        if #available(iOS 17.0, *) {
            HStack {
                if context.state.phase == .listening, let recording = context.state.recordingID {
                    Button(intent: StopVoiceDictationIntent(recordingID: recording)) {
                        Label(L10n.text("停止录音", "Stop"), systemImage: "stop.circle")
                    }
                    .accessibilityLabel(L10n.text("停止录音", "Stop Recording"))
                }
                Button(intent: EndVoiceStandbyIntent(sessionID: context.attributes.sessionID)) {
                    Label(L10n.text("结束待机", "End Standby"), systemImage: "power")
                }
            }
            .buttonStyle(.bordered)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
    }
}

private extension VoiceStandbyAttributes.ContentState.Phase {
    var title: String {
        switch self {
        case .standby: L10n.text("语音待机", "Dictation Standby")
        case .listening: L10n.text("正在录音", "Recording")
        case .transcribing: L10n.text("正在转写", "Transcribing")
        }
    }
}
