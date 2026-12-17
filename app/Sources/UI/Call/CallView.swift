import SwiftUI
import WebRTC

/// Presents the full-screen call screen whenever the service has a call that
/// should be on screen (outgoing from dial through end, incoming after
/// accept). A ringing incoming call is owned by CallKit's system UI, so it
/// does not present here.
struct CallScreenPresenter: ViewModifier {
    @EnvironmentObject private var calls: CallService

    func body(content: Content) -> some View {
        content.fullScreenCover(item: Binding(
            get: { calls.currentCall.flatMap { $0.presenting ? $0 : nil } },
            set: { _ in } // dismissal is driven by CallService state, not swipe
        )) { call in
            CallView(callID: call.id)
        }
    }
}

/// The live call surface: remote video full-bleed (video calls), state
/// overlay, duration, local PiP, and the control bar (M6.4).
struct CallView: View {
    @EnvironmentObject private var calls: CallService

    let callID: String

    private var info: CallService.CallInfo? {
        guard let info = calls.currentCall, info.id == callID else { return nil }
        return info
    }

    var body: some View {
        ZStack {
            Palette.background.ignoresSafeArea()

            if let info {
                if info.video && info.phase == .active {
                    videoLayout(info)
                } else {
                    audioLayout(info)
                }
                controlOverlay(info)
            } else {
                Text("Call ended")
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: Layouts

    private func audioLayout(_ info: CallService.CallInfo) -> some View {
        VStack(spacing: Theme.Space.lg) {
            Spacer()
            Image(systemName: info.video ? "video.fill" : "phone.fill")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Palette.accent)
                .frame(width: 110, height: 110)
                .background(Circle().fill(Palette.accentSoft))
            Text(info.peerAlias)
                .font(.title.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
            statusText(info)
            Spacer()
        }
    }

    private func videoLayout(_ info: CallService.CallInfo) -> some View {
        ZStack {
            if let remote = calls.remoteVideoTrack {
                VideoCanvasView(track: remote.track, contentMode: .scaleAspectFill)
                    .ignoresSafeArea()
            } else {
                // Connecting — quiet placeholder until their stream lands.
                VStack(spacing: Theme.Space.md) {
                    Image(systemName: "video.fill")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(Palette.textTertiary)
                    statusText(info)
                }
            }

            // Local PiP, top-right.
            VStack {
                HStack {
                    Spacer()
                    if let local = calls.localVideoTrack, info.isSendingVideo {
                        VideoCanvasView(track: local.track, contentMode: .scaleAspectFill)
                            .frame(width: 104, height: 148)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.md))
                            .overlay(
                                RoundedRectangle(cornerRadius: Theme.Radius.md)
                                    .strokeBorder(Palette.separator, lineWidth: 1)
                            )
                            .padding(.trailing, Theme.Space.md)
                            .padding(.top, Theme.Space.md)
                            .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                    }
                }
                Spacer()
            }
        }
    }

    private func controlOverlay(_ info: CallService.CallInfo) -> some View {
        VStack {
            // Top bar: name + status (video layout keeps these too).
            if info.video {
                VStack(spacing: Theme.Space.xxs) {
                    Text(info.peerAlias)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                    if info.phase == .active {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(durationString(info))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                }
                .padding(.top, Theme.Space.lg)
                .frame(maxWidth: .infinity)
                .background(
                    LinearGradient(colors: [.black.opacity(0.5), .clear], startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                )
            }
            Spacer()

            // Controls — active only; pre-connect shows just the cancel button.
            if info.phase == .active {
                HStack(spacing: Theme.Space.xl) {
                    ControlButton(
                        systemImage: info.isMuted ? "mic.slash.fill" : "mic.fill",
                        label: info.isMuted ? "Unmute" : "Mute",
                        isOn: info.isMuted
                    ) {
                        calls.setMuted(!info.isMuted)
                    }
                    if info.video {
                        ControlButton(
                            systemImage: info.isSendingVideo ? "video.fill" : "video.slash.fill",
                            label: info.isSendingVideo ? "Stop" : "Start",
                            isOn: !info.isSendingVideo
                        ) {
                            calls.toggleVideo()
                        }
                        ControlButton(systemImage: "arrow.triangle.2.circlepath.camera", label: "Flip", isOn: false) {
                            calls.flipCamera()
                        }
                    }
                }
                .padding(.bottom, Theme.Space.xl)
            }

            ControlButton(
                systemImage: "phone.down.fill",
                label: info.isOutgoing && info.phase != .active ? "Cancel" : "End",
                isOn: false,
                isDestructive: true,
                large: true
            ) {
                Task { await calls.hangUp() }
            }
            .padding(.bottom, Theme.Space.xxl)
        }
    }

    @ViewBuilder
    private func statusText(_ info: CallService.CallInfo) -> some View {
        switch info.phase {
        case .offering:
            Text("Preparing…")
                .font(.subheadline)
                .foregroundStyle(Palette.textSecondary)
        case .ringing:
            Text("Ringing…")
                .font(.subheadline)
                .foregroundStyle(Palette.textSecondary)
        case .connecting:
            Text("Connecting…")
                .font(.subheadline)
                .foregroundStyle(Palette.textSecondary)
        case .active:
            if !info.video {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(durationString(info))
                        .font(.body.monospacedDigit())
                        .foregroundStyle(Palette.textSecondary)
                }
            }
        default:
            EmptyView()
        }
    }

    private func durationString(_ info: CallService.CallInfo) -> String {
        guard let connectedAt = info.connectedAt else { return "0:00" }
        let total = Int(Date().timeIntervalSince(connectedAt))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Round call-control button (mute/video/flip/end) — dark surface, high
/// contrast against video, pressed feedback per design system.
struct ControlButton: View {
    let systemImage: String
    let label: String
    var isOn: Bool
    var isDestructive = false
    var large = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: Theme.Space.xxs) {
                Image(systemName: systemImage)
                    .font(.system(size: large ? 26 : 20, weight: .medium))
                    .foregroundStyle(foreground)
                    .frame(width: large ? 72 : 56, height: large ? 72 : 56)
                    .background(Circle().fill(fill))
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .scaleEffect(1) // pressed feedback:
        .buttonStyle(CallControlStyle())
    }

    private var foreground: Color {
        isDestructive ? Palette.bubbleOutgoingText : (isOn ? Palette.textPrimary : Palette.textSecondary)
    }

    private var fill: Color {
        if isDestructive { return Palette.unreachable }
        return isOn ? Palette.surfaceElevated.opacity(0.9) : Palette.surface.opacity(0.55)
    }
}

/// Press feedback for control buttons (dim on press, ~0.94 scale).
struct CallControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(Theme.Motion.quickFade, value: configuration.isPressed)
    }
}

/// `RTCMTLVideoView` bridge. The renderer is bound for the lifetime of the
/// UIView; re-binding swaps tracks in `updateUIView` (e.g. flip camera does
/// not change the track, but a fresh remote track does).
struct VideoCanvasView: UIViewRepresentable {
    let track: RTCVideoTrack
    var contentMode: UIView.ContentMode = .scaleAspectFit

    final class Coordinator {
        var track: RTCVideoTrack
        init(track: RTCVideoTrack) {
            self.track = track
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(track: track)
    }

    func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView(frame: .zero)
        view.videoContentMode = contentMode
        track.add(view)
        return view
    }

    func updateUIView(_ uiView: RTCMTLVideoView, context: Context) {
        if context.coordinator.track !== track {
            context.coordinator.track.remove(uiView)
            track.add(uiView)
            context.coordinator.track = track
        }
    }

    static func dismantleUIView(_ uiView: RTCMTLVideoView, coordinator: Coordinator) {
        coordinator.track.remove(uiView)
    }
}

// MARK: - Call log rows (conversation timeline)

/// One ended call in the thread — a quiet centered row, not a bubble.
struct CallLogRow: View {
    let log: CallLog
    let isOutgoing: Bool

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            Image(systemName: log.video ? "video.fill" : "phone.fill")
                .font(.system(size: 11))
            Text(title)
                .font(.caption.weight(.medium))
            if log.state == .completed {
                Text(log.durationText)
                    .font(.caption.monospacedDigit())
            }
        }
        .foregroundStyle(color)
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.xs)
        .background(color.opacity(0.10), in: Capsule())
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Space.xxs)
    }

    private var title: String {
        switch log.state {
        case .completed:
            return isOutgoing ? "Outgoing call" : "Incoming call"
        case .missed:
            return "Missed call"
        case .declined:
            return "Declined"
        case .unavailable:
            return "No answer"
        case .failed:
            return "Call failed"
        }
    }

    private var color: Color {
        switch log.state {
        case .completed:
            return Palette.textSecondary
        case .missed, .declined, .unavailable, .failed:
            return Palette.unreachable
        }
    }
}
