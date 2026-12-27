import AVFoundation
import Foundation

/// Records one voice note to an AAC `.m4a` file (~8 KB per second at 64 kbps
/// mono — a one-minute note is under 500 KB, so it sends almost instantly),
/// publishing elapsed time and input level for the recorder UI.
@MainActor
final class VoiceNoteRecorder: NSObject, ObservableObject {
    /// Longest single voice note; the recorder stops itself here and the UI
    /// offers to send what was captured.
    static let maxDuration: TimeInterval = 300

    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    /// Normalized input level (0…1) for the meter.
    @Published private(set) var level: Float = 0
    /// True once recording auto-stopped at `maxDuration`.
    @Published private(set) var reachedLimit = false

    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    private var ticker: Task<Void, Never>?
    private var lastElapsed: TimeInterval = 0

    /// Microphone permission (prompts once).
    static func requestPermission() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioApplication.requestRecordPermission { cont.resume(returning: $0) }
        }
    }

    func start() throws {
        guard !isRecording else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try session.setActive(true)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshage-voice-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        guard recorder.prepareToRecord(), recorder.record() else {
            throw NSError(domain: "app.meshage.voice", code: 1, userInfo: [NSLocalizedDescriptionKey: "recorder could not start"])
        }
        self.recorder = recorder
        self.fileURL = url
        elapsed = 0
        lastElapsed = 0
        level = 0
        reachedLimit = false
        isRecording = true

        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(60))
                guard let self, let recorder = self.recorder, recorder.isRecording else { return }
                let current = recorder.currentTime
                self.elapsed = current
                self.lastElapsed = current
                recorder.updateMeters()
                // averagePower is −160…0 dB; map a useful speech range to 0…1.
                let power = recorder.averagePower(forChannel: 0)
                self.level = max(0, min(1, (power + 50) / 50))
                if current >= Self.maxDuration {
                    self.reachedLimit = true
                    recorder.stop()
                    self.isRecording = false
                    self.level = 0
                    return
                }
            }
        }
    }

    /// Stops and hands back the bytes + duration; nil when nothing usable was
    /// captured (too short, or already collected).
    func stopAndCollect() -> (data: Data, durationMs: Int)? {
        guard let recorder, let fileURL else { return nil }
        ticker?.cancel()
        ticker = nil
        let duration = max(lastElapsed, recorder.currentTime)
        recorder.stop()
        self.recorder = nil
        self.fileURL = nil
        isRecording = false
        level = 0
        defer { try? FileManager.default.removeItem(at: fileURL) }
        guard duration >= 0.4, let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return nil }
        return (data, Int(duration * 1000))
    }

    func cancel() {
        ticker?.cancel()
        ticker = nil
        recorder?.stop()
        recorder = nil
        isRecording = false
        level = 0
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        fileURL = nil
        elapsed = 0
        lastElapsed = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// "0:07" — duration label shared with the bubble.
    static func durationLabel(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Plays one voice-note attachment at a time and publishes which message is
/// playing plus the playhead position, so the bubble can draw its progress.
@MainActor
final class VoiceNotePlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = VoiceNotePlayer()

    @Published private(set) var playingMessageID: String?
    @Published private(set) var progress: Double = 0
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0

    private var player: AVAudioPlayer?
    private var ticker: Task<Void, Never>?

    /// Start this voice note, or stop it if it is the one already playing.
    func toggle(messageID: String, url: URL) {
        if playingMessageID == messageID {
            stop()
            return
        }
        stop()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            guard player.prepareToPlay(), player.play() else { return }
            self.player = player
            duration = player.duration
            currentTime = 0
            progress = 0
            playingMessageID = messageID
            ticker?.cancel()
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard let self, let player = self.player, player.isPlaying else { return }
                    self.currentTime = player.currentTime
                    self.duration = player.duration
                    self.progress = player.duration > 0 ? min(1, player.currentTime / player.duration) : 0
                }
            }
        } catch {
            stop()
        }
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
        player?.stop()
        player = nil
        playingMessageID = nil
        progress = 0
        currentTime = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.stop()
        }
    }
}
