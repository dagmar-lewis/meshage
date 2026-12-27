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
/// overlay, duration, local PiP, and floating glass controls (M6.4).
struct CallView: View {
    @EnvironmentObject private var calls: CallService

    let callID: String

    /// Where the user dragged the local video PiP (relative to its top-right
    /// resting spot); clamped to the screen on release.
    @State private var pipOffset: CGSize = .zero
    @GestureState private var pipDrag: CGSize = .zero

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
            ZStack {
                Circle()
                    .strokeBorder(Palette.accent.opacity(0.10), lineWidth: 1)
                    .frame(width: 196, height: 196)
                Circle()
                    .strokeBorder(Palette.accent.opacity(0.18), lineWidth: 1)
                    .frame(width: 160, height: 160)
                AvatarView(alias: info.peerAlias, size: 124)
            }
            .accessibilityHidden(true)

            VStack(spacing: Theme.Space.xs) {
                Text(info.peerAlias)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                    .multilineTextAlignment(.center)
                statusText(info)
            }
            Spacer()
        }
        .padding(.horizontal, Theme.Space.lg)
    }

    private func videoLayout(_ info: CallService.CallInfo) -> some View {
        GeometryReader { geo in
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
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // Local PiP: top-right by default, draggable anywhere on screen.
                if let local = calls.localVideoTrack, info.isSendingVideo {
                    let pipSize = CGSize(width: 104, height: 148)
                    let margin = Theme.Space.md
                    VStack {
                        HStack {
                            Spacer()
                            VideoCanvasView(track: local.track, contentMode: .scaleAspectFill)
                                .frame(width: pipSize.width, height: pipSize.height)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                                        .strokeBorder(.white.opacity(0.22), lineWidth: 1)
                                )
                                .shadow(color: .black.opacity(0.4), radius: 14, y: 4)
                                .padding(.trailing, margin)
                                .padding(.top, margin)
                                .offset(
                                    x: clampedPipOffset(geo.size, pip: pipSize).width + pipDrag.width,
                                    y: clampedPipOffset(geo.size, pip: pipSize).height + pipDrag.height
                                )
                                .gesture(
                                    DragGesture()
                                        .updating($pipDrag) { value, state, _ in state = value.translation }
                                        .onEnded { value in
                                            pipOffset = clampedPipOffset(
                                                geo.size, pip: pipSize,
                                                proposed: CGSize(
                                                    width: pipOffset.width + value.translation.width,
                                                    height: pipOffset.height + value.translation.height
                                                )
                                            )
                                        }
                                )
                                .accessibilityLabel("Your video, drag to move")
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    /// Keeps the PiP fully on screen: x in [-(restingX - margin), 0] from the
    /// top-right rest position, y between the top bar and the controls.
    private func clampedPipOffset(_ container: CGSize, pip: CGSize, proposed: CGSize? = nil) -> CGSize {
        let margin = Theme.Space.md
        let restingX = container.width - pip.width - margin
        let p = proposed ?? pipOffset
        let minX = -(max(0, restingX - margin))
        let maxY = max(0, container.height - pip.height - margin - 190) // clear of the control bar
        return CGSize(width: min(0, max(minX, p.width)), height: min(maxY, max(margin, p.height)))
    }

    private func controlOverlay(_ info: CallService.CallInfo) -> some View {
        VStack {
            // Top bar: name + status over video.
            if info.video {
                VStack(spacing: Theme.Space.xxs) {
                    Text(info.peerAlias)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                    if info.phase == .active {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(durationString(info))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                }
                .padding(.top, Theme.Space.md)
                .padding(.horizontal, Theme.Space.md)
                .padding(.bottom, Theme.Space.xl)
                .frame(maxWidth: .infinity)
                .background(
                    LinearGradient(colors: [.black.opacity(0.5), .clear], startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                )
            }
            Spacer()

            // Controls — active only; pre-connect shows just the cancel button.
            if info.phase == .active {
                HStack(spacing: Theme.Space.sm) {
                    Spacer(minLength: 0)
                    ControlButton(
                        systemImage: info.isMuted ? "mic.slash.fill" : "mic.fill",
                        label: info.isMuted ? "Unmute" : "Mute",
                        isOn: info.isMuted
                    ) {
                        calls.setMuted(!info.isMuted)
                    }
                    ControlButton(
                        systemImage: calls.isSpeakerOn ? "speaker.wave.3.fill" : "speaker.fill",
                        label: calls.isSpeakerOn ? "Speaker on" : "Speaker",
                        isOn: calls.isSpeakerOn
                    ) {
                        calls.setSpeaker(!calls.isSpeakerOn)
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
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.bottom, Theme.Space.md)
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
            .padding(.bottom, Theme.Space.xl + Theme.Space.sm)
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
            // "Calling…" until the callee's device confirms it is ringing,
            // then "Ringing…". With no confirmation after a few seconds, say
            // plainly that we are still waiting for their device (it may be
            // offline; the relay rings it as soon as it is reachable).
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                VStack(spacing: Theme.Space.xs) {
                    Text(info.peerRinging ? "Ringing…" : "Calling…")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Palette.textSecondary)
                    if !info.peerRinging, Date().timeIntervalSince(info.startedAt) > 8 {
                        Text("Waiting for \(info.peerAlias)'s device — it will ring as soon as it can be reached.")
                            .font(.caption)
                            .foregroundStyle(Palette.textTertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Theme.Space.xl)
                    }
                }
            }
        case .connecting:
            Text("Connecting…")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Palette.textSecondary)
        case .active:
            if !info.video {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(durationString(info))
                        .font(.body.weight(.medium).monospacedDigit())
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

/// Round glass call-control button (mute/video/flip/end) — floating functional
/// chrome over video or the dark call canvas; responds on press-down.
struct ControlButton: View {
    let systemImage: String
    let label: String
    var isOn: Bool
    var isDestructive = false
    var large = false
    let action: () -> Void

    private var diameter: CGFloat { large ? 68 : 56 }
    private var iconColor: Color {
        if isDestructive { return .white }
        return isOn ? Palette.onAccent : Palette.textPrimary
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: Theme.Space.xxs + 2) {
                ZStack {
                    if isDestructive {
                        Circle().fill(Palette.unreachable)
                    } else if isOn {
                        Circle().fill(Palette.accent)
                    }
                    Image(systemName: systemImage)
                        .font(.system(size: large ? 24 : 19, weight: .semibold))
                        .foregroundStyle(iconColor)
                }
                .frame(width: diameter, height: diameter)
                .glassSurface(in: Circle(), interactive: true)
                .overlay(
                    Circle().strokeBorder(
                        isDestructive ? Color.white.opacity(0.14) : Palette.glassHairline,
                        lineWidth: 0.75
                    )
                )

                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .buttonStyle(CallControlStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isDestructive ? "" : (isOn ? "on" : "off"))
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

/// One ended call in the thread — a quiet centered row, not a bubble. When
/// the thread supplies `onCallBack`, tapping the row places the call again.
struct CallLogRow: View {
    let log: CallLog
    let isOutgoing: Bool
    var onCallBack: (() -> Void)? = nil

    var body: some View {
        Group {
            if let onCallBack {
                Button(action: onCallBack) { pill }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("\(title), \(log.video ? "video call" : "call")"))
                    .accessibilityHint("Calls back")
                    .accessibilityAddTraits(.isButton)
            } else {
                pill
                    .accessibilityElement(children: .combine)
            }
        }
    }

    private var pill: some View {
        HStack(spacing: 6) {
            Image(systemName: log.video ? "video.fill" : "phone.fill")
                .font(.system(size: 11, weight: .semibold))
            Text(title)
                .font(.caption.weight(.semibold))
            if log.state == .completed {
                Text(log.durationText)
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(Palette.textTertiary)
            }
            if onCallBack != nil {
                Image(systemName: "phone.arrow.up.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.textTertiary)
            }
        }
        .foregroundStyle(color)
        .padding(.horizontal, Theme.Space.sm + 2)
        .padding(.vertical, 7)
        .background(Palette.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.separator, lineWidth: 0.75))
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
