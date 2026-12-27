import AVKit
import MeshCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A PhotosPicker video materialized as a file on disk. Picked movies arrive
/// as files, not `Data` — a 4K clip in memory would be hundreds of MB; the
/// preparation step (`ImageAttachment.prepareVideo`) transcodes it next.
struct PickedVideo: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { video in
            SentTransferredFile(video.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("picked-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedVideo(url: copy)
        }
    }
}

/// Recording sheet for a voice note (M6): opens and starts recording right
/// away, shows elapsed time and a live input-level meter, and either sends
/// the note or throws it away.
struct VoiceNoteRecorderView: View {
    @StateObject private var recorder = VoiceNoteRecorder()
    let onSend: (Data, Int) -> Void
    let onCancel: () -> Void

    @State private var samples: [Float] = Array(repeating: 0, count: 32)
    @State private var denied = false
    @State private var failed = false
    @State private var started = false

    var body: some View {
        NavigationStack {
            VStack(spacing: Theme.Space.lg) {
                Spacer()
                ZStack {
                    Circle()
                        .fill(Palette.accentSoft)
                        .frame(width: 132, height: 132)
                    Image(systemName: "waveform")
                        .font(.system(size: 46, weight: .light))
                        .foregroundStyle(Palette.accent)
                        .symbolEffect(.variableColor.iterative, options: .repeating, isActive: recorder.isRecording)
                }
                .accessibilityHidden(true)

                VStack(spacing: Theme.Space.xxs) {
                    Text(VoiceNoteRecorder.durationLabel(recorder.elapsed))
                        .font(.system(size: 40, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Palette.textPrimary)
                    Text(statusLine)
                        .font(.footnote)
                        .foregroundStyle(statusColor)
                }

                LevelMeter(samples: samples)
                    .frame(height: 56)
                    .padding(.horizontal, Theme.Space.xl)

                if denied {
                    Text("Microphone access is off. Enable it in Settings → Meshage to record voice notes.")
                        .font(.footnote)
                        .foregroundStyle(Palette.unreachable)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, Theme.Space.xl)
                } else if failed {
                    Text("Couldn't start recording.")
                        .font(.footnote)
                        .foregroundStyle(Palette.unreachable)
                }

                Spacer()

                HStack(spacing: Theme.Space.md) {
                    Button {
                        recorder.cancel()
                        onCancel()
                    } label: {
                        Label("Discard", systemImage: "trash")
                    }
                    .buttonStyle(SecondaryButtonStyle(tint: Palette.unreachable))
                    .accessibilityLabel("Discard recording")

                    Button(action: send) {
                        Label("Send", systemImage: "arrow.up.circle.fill")
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!canSend)
                    .accessibilityLabel("Send voice note")
                }
                .padding(.horizontal, Theme.Space.lg)
                .padding(.bottom, Theme.Space.lg)
            }
            .frame(maxWidth: .infinity)
            .background(Palette.background)
            .navigationTitle("Voice note")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled(recorder.isRecording)
        .task { await begin() }
        .task {
            // Rolling input-level history for the meter.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(70))
                guard recorder.isRecording else { continue }
                samples.removeFirst()
                samples.append(recorder.level)
            }
        }
        .onDisappear { recorder.cancel() }
    }

    private var canSend: Bool {
        recorder.isRecording || recorder.reachedLimit
    }

    private var statusLine: String {
        if denied { return "Not recording" }
        if failed { return "Not recording" }
        if recorder.reachedLimit { return "Maximum length reached" }
        return recorder.isRecording ? "Recording…" : "Starting…"
    }

    private var statusColor: Color {
        recorder.reachedLimit ? Palette.unreachable : Palette.textSecondary
    }

    private func begin() async {
        guard !started else { return }
        started = true
        let granted = await VoiceNoteRecorder.requestPermission()
        guard granted else {
            denied = true
            return
        }
        do {
            try recorder.start()
        } catch {
            failed = true
        }
    }

    private func send() {
        if let recorded = recorder.stopAndCollect() {
            onSend(recorded.data, recorded.durationMs)
        } else {
            recorder.cancel()
            onCancel()
        }
    }
}

/// Bars growing with the microphone level (newest on the right).
struct LevelMeter: View {
    let samples: [Float]

    var body: some View {
        GeometryReader { geo in
            let count = max(1, samples.count)
            let gap: CGFloat = 3
            let barWidth = max(2, (geo.size.width - CGFloat(count - 1) * gap) / CGFloat(count))
            HStack(alignment: .center, spacing: gap) {
                ForEach(Array(samples.enumerated()), id: \.offset) { _, sample in
                    let height = max(4, geo.size.height * CGFloat(max(0.05, min(1, sample))))
                    Capsule()
                        .fill(Palette.accent.opacity(0.85))
                        .frame(width: barWidth, height: height)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .animation(.linear(duration: 0.07), value: samples)
        }
        .accessibilityHidden(true)
    }
}

/// Voice-note bubble content: a play/pause (or download, when the bytes have
/// not arrived yet) control, a waveform with played progress, and duration.
struct VoiceNoteBubble: View {
    @ObservedObject private var player = VoiceNotePlayer.shared

    let messageID: String
    let meta: AttachmentMeta
    let isOutgoing: Bool
    /// Local file URL when the note is downloaded; nil → show the download control.
    let localURL: URL?
    /// True when the last fetch failed — the control turns into a retry.
    let failed: Bool
    let onDownload: () -> Void

    /// Set when the user tapped download; cleared when the file lands (or fails).
    @State private var requestedDownload = false

    private var isDownloading: Bool { localURL == nil && requestedDownload && !failed }

    private var isPlayingThis: Bool { player.playingMessageID == messageID }
    private var totalDuration: TimeInterval {
        if isPlayingThis, player.duration > 0 { return player.duration }
        return TimeInterval(meta.durationMs ?? 0) / 1000
    }

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            controlButton
            VStack(alignment: .leading, spacing: 5) {
                waveform
                Text(durationText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(secondaryColor)
                    .lineLimit(1)
            }
            .frame(minWidth: 120)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isButton)
    }

    private var controlButton: some View {
        Button {
            if let localURL {
                player.toggle(messageID: messageID, url: localURL)
            } else if !isDownloading {
                requestedDownload = true
                onDownload()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(isOutgoing ? Palette.bubbleOutgoingText.opacity(0.20) : Palette.accent)
                    .frame(width: 40, height: 40)
                if localURL == nil, isDownloading {
                    ProgressView()
                        .tint(isOutgoing ? Palette.bubbleOutgoingText : Palette.onAccent)
                } else if localURL == nil {
                    Image(systemName: failed ? "arrow.clockwise" : "arrow.down")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText : Palette.onAccent)
                } else if isPlayingThis {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText : Palette.onAccent)
                } else {
                    Image(systemName: "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText : Palette.onAccent)
                        .offset(x: 1)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(localURL == nil ? (failed ? "Retry downloading voice note" : "Download voice note") : (isPlayingThis ? "Pause voice note" : "Play voice note"))
        .onChange(of: localURL) { _, url in
            if url != nil { requestedDownload = false }
        }
        .onChange(of: failed) { _, isFailed in
            if isFailed { requestedDownload = false }
        }
    }

    /// Deterministic waveform from the message id — same note, same shape,
    /// no waveform data needed on the wire.
    private var waveformHeights: [CGFloat] {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in messageID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return (0..<26).map { index in
            hash = hash &* 6364136223846793005 &+ 1442695040888963407
            let unit = CGFloat((hash >> 33) & 0xFF) / 255.0
            return 0.22 + unit * 0.78
        }
    }

    private var progress: CGFloat {
        guard isPlayingThis, player.duration > 0 else { return 0 }
        return CGFloat(min(max(player.progress, 0), 1))
    }

    private var waveform: some View {
        let heights = waveformHeights
        let playedCount = Int((CGFloat(heights.count) * progress).rounded())
        return HStack(alignment: .center, spacing: 2) {
            ForEach(Array(heights.enumerated()), id: \.offset) { index, height in
                Capsule()
                    .fill(index < playedCount ? playedColor : trackColor)
                    .frame(width: 2.5, height: max(4, 22 * height))
            }
        }
        .frame(height: 24)
        .accessibilityHidden(true)
    }

    private var durationText: String {
        if failed, localURL == nil { return "Couldn't fetch · tap to retry" }
        if isPlayingThis, player.duration > 0 {
            return "\(VoiceNoteRecorder.durationLabel(player.currentTime)) / \(VoiceNoteRecorder.durationLabel(player.duration))"
        }
        return VoiceNoteRecorder.durationLabel(totalDuration)
    }

    private var accessibilityText: String {
        let length = VoiceNoteRecorder.durationLabel(totalDuration)
        if localURL == nil, failed { return "Voice note, \(length). Couldn't fetch, retry" }
        if localURL == nil { return "Voice note, \(length). Download to play" }
        return isPlayingThis ? "Voice note, \(length), playing. Pause" : "Voice note, \(length). Play"
    }

    private var playedColor: Color {
        isOutgoing ? Palette.bubbleOutgoingText : Palette.accent
    }

    private var trackColor: Color {
        isOutgoing ? Palette.bubbleOutgoingText.opacity(0.30) : Palette.separatorStrong
    }

    private var secondaryColor: Color {
        isOutgoing ? Palette.bubbleOutgoingText.opacity(0.8) : Palette.textSecondary
    }
}

/// Full-screen playback for a downloaded video attachment.
struct VideoPlayerView: View {
    let url: URL
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            if let player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
            } else {
                ProgressView().tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .glassSurface(in: Circle(), interactive: true)
            }
            .padding(Theme.Space.md)
            .accessibilityLabel("Close")
        }
        .onAppear {
            let item = AVPlayer(url: url)
            player = item
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            item.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        .preferredColorScheme(.dark)
        .accessibilityLabel("Video, \(name)")
    }
}
