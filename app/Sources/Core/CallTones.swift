import AVFoundation
import Foundation

/// The ringback heard by the caller while the far end is ringing (the
/// "ring… ring…" of a normal phone call). CallKit provides the system's
/// outgoing-call UI but no ringback — the app plays it. Synthesized in memory
/// (440 + 480 Hz dual tone, 1 s on / 2 s off) so there is no audio asset to
/// ship or lose.
@MainActor
final class RingbackTone {
    static let shared = RingbackTone()

    private var player: AVAudioPlayer?

    var isPlaying: Bool { player?.isPlaying == true }

    func start() {
        guard player == nil else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let player = try AVAudioPlayer(data: Self.wavData())
            player.numberOfLoops = -1
            guard player.prepareToPlay(), player.play() else { return }
            self.player = player
        } catch {
            player = nil
        }
    }

    func stop() {
        guard let player else { return }
        player.stop()
        self.player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 16-bit mono PCM WAV: one second of the dual tone, then two seconds of
    /// silence, looped. Short fade-in/out so the burst doesn't click.
    static func wavData() -> Data {
        let sampleRate = 44_100
        let toneSamples = sampleRate
        let totalSamples = sampleRate * 3
        var samples = [Int16](repeating: 0, count: totalSamples)
        let fadeSamples = max(1, Int(0.008 * Double(sampleRate)))
        for i in 0..<toneSamples {
            let t = Double(i) / Double(sampleRate)
            let edge = min(i, toneSamples - 1 - i)
            let fade = min(1.0, Double(edge) / Double(fadeSamples))
            let value = 0.16 * fade * (sin(2 * .pi * 440 * t) + sin(2 * .pi * 480 * t)) / 2
            samples[i] = Int16(max(-1, min(1, value)) * Double(Int16.max))
        }
        var data = Data()
        func append(_ string: String) { data.append(contentsOf: Array(string.utf8)) }
        func append32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        func append16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        let dataBytes = totalSamples * 2
        append("RIFF"); append32(UInt32(36 + dataBytes)); append("WAVE")
        append("fmt "); append32(16); append16(1); append16(1)
        append32(UInt32(sampleRate)); append32(UInt32(sampleRate * 2)); append16(2); append16(16)
        append("data"); append32(UInt32(dataBytes))
        samples.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
        return data
    }
}
