import SwiftUI
import VoiceAgyCore

struct BannerPayload: Equatable, Identifiable {
    let id: UUID
    let title: String
    let text: String
    let source: String?
    let eventKind: SpeechEventKind
    let mutedReason: String?

    init(
        id: UUID = UUID(),
        title: String,
        text: String,
        source: String? = nil,
        eventKind: SpeechEventKind = .reply,
        mutedReason: String? = nil
    ) {
        self.id = id
        self.title = title
        self.text = text
        self.source = source
        self.eventKind = eventKind
        self.mutedReason = mutedReason
    }
}

struct BannerCardView: View {
    let payload: BannerPayload
    @ObservedObject var engine: SpeechEngine
    let onTogglePause: () -> Void
    let onStop: () -> Void
    let onSkip: () -> Void
    let onReplay: () -> Void
    let onFocusApp: () -> Void
    let onDismiss: () -> Void
    let onHoverChange: (Bool) -> Void

    private var accentColor: Color {
        if payload.mutedReason != nil {
            return Color.blue.opacity(0.85)
        }
        switch payload.eventKind {
        case .question:
            return .orange
        case .error, .limit:
            return .red
        case .reply, .test, .custom:
            return .accentColor
        }
    }

    private var iconName: String {
        if payload.mutedReason != nil {
            return "speaker.slash.fill"
        }
        switch payload.eventKind {
        case .question:
            return "questionmark.circle.fill"
        case .error, .limit:
            return "exclamationmark.triangle.fill"
        case .reply:
            return "checkmark.circle.fill"
        case .test:
            return "waveform.circle.fill"
        case .custom:
            return "bell.badge.fill"
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2)
                .fill(accentColor)
                .frame(width: 4)
                .padding(.vertical, 8)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: iconName)
                        .font(.subheadline)
                        .foregroundStyle(accentColor)

                    Text(payload.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let source = payload.source, !source.isEmpty {
                        Text(source)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.16), in: Capsule())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let reason = payload.mutedReason, !reason.isEmpty {
                        Text(reason)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(accentColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(accentColor)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if !engine.pendingQueue.isEmpty {
                        Text("+\(engine.pendingQueue.count)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("关闭横幅")
                }

                Text(payload.text)
                    .font(.callout)
                    .foregroundStyle(.primary.opacity(0.92))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    if engine.playbackState == .playing || engine.playbackState == .paused {
                        Button(action: onTogglePause) {
                            Label(
                                engine.playbackState == .paused ? "继续" : "暂停",
                                systemImage: engine.playbackState == .paused ? "play.fill" : "pause.fill"
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    if engine.playbackState != .idle {
                        Button(action: onStop) {
                            Label("停止", systemImage: "stop.fill")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    if !engine.pendingQueue.isEmpty {
                        Button(action: onSkip) {
                            Label("下一条", systemImage: "forward.end.fill")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    Button(action: onReplay) {
                        Label("重播", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Spacer(minLength: 4)

                    Button(action: onFocusApp) {
                        Label("前往 Antigravity", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accentColor)
                    .controlSize(.mini)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
        }
        .frame(width: 360)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(accentColor.opacity(0.28), lineWidth: 1)
        )
        .padding(8)
        .onHover(perform: onHoverChange)
    }
}
