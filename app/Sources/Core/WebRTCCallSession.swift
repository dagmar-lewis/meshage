import AVFoundation
import Foundation
import MeshCore
import OSLog
import WebRTC

/// Callbacks the call state machine needs from the media stack. All fire on
/// the main actor.
struct CallMediaCallbacks {
    /// ICE reached connected/completed — media is flowing.
    var onIceConnected: () -> Void = {}
    /// ICE failed (post-offer/answer) — the call cannot continue.
    var onIceFailed: (String) -> Void = { _ in }
    /// Local description ready — sent immediately; candidates trickle after
    /// (v5 trickle ICE, PLAN-v5 §6.5: the old 2 s gather wait added setup
    /// latency and discarded late candidates on hard NATs).
    var onLocalDescription: (String, String) -> Void = { _, _ in }
    /// One local ICE candidate, trickling (serialized as CallSignal.candidate).
    var onLocalCandidate: (RTCIceCandidate) -> Void = { _ in }
    /// Remote video track appeared (incoming/answered video).
    var onRemoteVideoTrack: (RTCVideoTrack) -> Void = { _ in }
}

/// One live call's WebRTC stack (M6 D1/D3): peer connection, local audio
/// (+ optional camera video), offer/answer exchange, ICE handling.
///
/// Identity binding (D3): the DTLS certificate fingerprint of THIS session's
/// local description is handed to the caller via `onLocalDescription` and
/// must travel inside the signed signaling envelope; `verifyRemoteFingerprint`
/// checks the received SDP against the authenticated value before media is
/// trusted. No fingerprint → fail closed.
///
/// Audio routing: `RTCAudioSession.useManualAudio = true` — actual activation
/// is driven by CallKit (`audioSessionDidActivate`), so a killed-app answered
/// call gets audio even when the app is backgrounded.
@MainActor
final class WebRTCCallSession: NSObject {
    private static let factory: RTCPeerConnectionFactory = {
        _ = RTCInitializeSSL()
        return RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory()
        )
    }()

    /// Manual-audio mode must be set before any CallKit activation arrives.
    static func prepareAudioStack() {
        let session = RTCAudioSession.sharedInstance()
        session.useManualAudio = true
        session.isAudioEnabled = true
    }

    private let peerConnection: RTCPeerConnection
    private var audioTrack: RTCAudioTrack?
    private var videoTrack: RTCVideoTrack?
    private var videoSource: RTCVideoSource?
    /// Created lazily in `startCamera` — `RTCCameraVideoCapturer` requires a
    /// delegate at init, and ours is the video source that only exists on
    /// video calls.
    private var capturer: RTCCameraVideoCapturer?
    /// Our camera track (nil on audio-only calls) — surfaced for local PiP.
    var localVideoTrackForUI: RTCVideoTrack? { videoTrack }
    private(set) var remoteVideoTrack: RTCVideoTrack?
    private var callbacks: CallMediaCallbacks
    /// Set after a successful `setRemoteDescription` — guards fingerprint
    /// verification before any media is exchanged.
    private(set) var verifiedRemoteFingerprint = false

    let sendsVideo: Bool

    init(sendsVideo: Bool, iceServers: [RTCIceServer], callbacks: CallMediaCallbacks) throws {
        self.sendsVideo = sendsVideo
        self.callbacks = callbacks

        let config = RTCConfiguration()
        config.iceServers = iceServers
        config.sdpSemantics = .unifiedPlan
        // Trickle ICE: candidates stream out via onLocalCandidate as they are
        // gathered instead of waiting for a complete gather (PLAN-v5 §6.5).
        config.continualGatheringPolicy = .gatherContinually

        guard let pc = Self.factory.peerConnection(
            with: config,
            constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
            delegate: nil
        ) else {
            throw CallError.mediaSetup("peer connection allocation failed")
        }
        self.peerConnection = pc
        super.init()
        peerConnection.delegate = self

        // Audio always.
        let audioSource = Self.factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let audio = Self.factory.audioTrack(with: audioSource, trackId: "meshage-audio")
        peerConnection.add(audio, streamIds: ["meshage"])
        audioTrack = audio

        // Video when the call wants it (camera starts via startCamera()).
        if sendsVideo {
            let source = Self.factory.videoSource()
            let video = Self.factory.videoTrack(with: source, trackId: "meshage-video")
            peerConnection.add(video, streamIds: ["meshage"])
            videoTrack = video
            videoSource = source
        }
    }

    // MARK: Permissions

    /// Request mic (+ camera when video) access; false when the call cannot
    /// proceed as requested.
    static func requestPermissions(video: Bool) async -> Bool {
        let micGranted = await withCheckedContinuation { cont in
            AVAudioSession.sharedInstance().requestRecordPermission { cont.resume(returning: $0) }
        }
        guard micGranted else { return false }
        guard video else { return true }
        return await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .video) { cont.resume(returning: $0) }
        }
    }

    // MARK: Camera

    private var cameraPosition: AVCaptureDevice.Position = .front

    func startCamera() {
        guard let videoSource, let videoTrack else { return }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera],
            mediaType: .video,
            position: cameraPosition
        )
        guard let device = discovery.devices.first(where: { $0.position == cameraPosition }) ?? discovery.devices.first else {
            Logger(subsystem: "app.meshage", category: "call").info("no camera device — sending audio only")
            return
        }
        // Smallest format that still covers 720p — battery/thermal friendly.
        let target = CGSize(width: 1280, height: 720)
        let format = device.formats.min { a, b in
            let dimsA = a.formatDescription.dimensions
            let dimsB = b.formatDescription.dimensions
            let areaA = abs(Int(dimsA.width) * Int(dimsA.height) - Int(target.width * target.height))
            let areaB = abs(Int(dimsB.width) * Int(dimsB.height) - Int(target.width * target.height))
            return areaA < areaB
        } ?? device.formats.first
        guard let format else { return }
        videoTrack.isEnabled = true
        do {
            let capturer = RTCCameraVideoCapturer(delegate: videoSource)
            self.capturer = capturer
            try capturer.startCapture(with: device, format: format, fps: 30)
        } catch {
            Logger(subsystem: "app.meshage", category: "call").error("camera capture failed to start: \(String(describing: error), privacy: .public)")
        }
    }

    func switchCamera() {
        cameraPosition = cameraPosition == .front ? .back : .front
        startCamera()
    }

    // MARK: Signaling media ops

    /// Create an offer; gathering completes before `onLocalDescription` fires
    /// (v1 non-trickle — candidates ride inside the SDP).
    func makeOffer() {
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: [
                kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueTrue,
                kRTCMediaConstraintsOfferToReceiveVideo: kRTCMediaConstraintsValueTrue,
            ],
            optionalConstraints: nil
        )
        peerConnection.offer(for: constraints) { [weak self] sdp, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.callbacks.onIceFailed("offer failed: \(error.localizedDescription)")
                    return
                }
                guard let sdp else { return }
                self.peerConnection.setLocalDescription(sdp) { [weak self] error in
                    Task { @MainActor in
                        self?.beginTrickleDescription(fallback: sdp)
                    }
                }
            }
        }
    }

    /// Apply the remote offer and produce an answer (callee accept path).
    func applyRemoteOfferAndAnswer(remoteSDP: String) {
        let offer = RTCSessionDescription(type: .offer, sdp: remoteSDP)
        peerConnection.setRemoteDescription(offer) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.callbacks.onIceFailed("remote offer rejected: \(error.localizedDescription)")
                    return
                }
                let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
                self.peerConnection.answer(for: constraints) { [weak self] sdp, error in
                    Task { @MainActor in
                        guard let self else { return }
                        if let error {
                            self.callbacks.onIceFailed("answer failed: \(error.localizedDescription)")
                            return
                        }
                        guard let sdp else { return }
                        self.peerConnection.setLocalDescription(sdp) { [weak self] _ in
                            Task { @MainActor in
                                self?.beginTrickleDescription(fallback: sdp)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Apply the remote answer (callee accepted; caller proceeds to connect).
    func applyRemoteAnswer(remoteSDP: String) {
        let answer = RTCSessionDescription(type: .answer, sdp: remoteSDP)
        peerConnection.setRemoteDescription(answer) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.callbacks.onIceFailed("remote answer rejected: \(error.localizedDescription)")
                }
                // ICE connection continues via delegate notifications.
            }
        }
    }

    /// Apply a trickled remote candidate (`.ice` signal).
    func addRemoteCandidate(_ candidate: RTCIceCandidate) {
        peerConnection.add(candidate) { _ in }
    }

    /// Verify the remote SDP's DTLS fingerprints against the value that rode
    /// inside the signed signaling envelope (M6 D3). Fails closed.
    func verifyRemoteFingerprint(sdp: String, authenticated: String) -> Bool {
        let ok = CallSignal.sdpMatchesFingerprint(sdp, expected: authenticated)
        verifiedRemoteFingerprint = ok
        if !ok {
            Logger(subsystem: "app.meshage", category: "call").fault("SECURITY — remote SDP DTLS fingerprint does not match signed signal")
        }
        return ok
    }

    // MARK: Controls

    /// Route audio to the built-in speaker (or back to the default route:
    /// receiver for audio calls, speaker for video). CallKit owns activation;
    /// this only overrides the output port of the active session.
    func setSpeaker(_ on: Bool) {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        do {
            try session.overrideOutputAudioPort(on ? .speaker : .none)
        } catch {
            Logger(subsystem: "app.meshage", category: "call")
                .info("audio route override failed: \(String(describing: error), privacy: .public)")
        }
    }

    func setAudioEnabled(_ enabled: Bool) {
        audioTrack?.isEnabled = enabled
    }

    func setVideoEnabled(_ enabled: Bool) {
        videoTrack?.isEnabled = enabled
    }

    func close() {
        capturer?.stopCapture()
        peerConnection.close()
    }

    // MARK: Description (trickle ICE — PLAN-v5 §6.5)

    private var gatherWaitTask: Task<Void, Never>?

    /// Hand the local description to the caller immediately after
    /// setLocalDescription; candidates follow via onLocalCandidate. The old
    /// code waited up to 2 s for a complete gather and fell back to a
    /// possibly candidate-less SDP on stalled networks.
    private func beginTrickleDescription(fallback: RTCSessionDescription) {
        gatherWaitTask?.cancel()
        gatherWaitTask = Task { [weak self] in
            guard let self else { return }
            let final = peerConnection.localDescription ?? fallback
            guard let dtls = CallSignal.dtlsFingerprint(inSDP: final.sdp) else {
                callbacks.onIceFailed("local SDP has no DTLS fingerprint")
                return
            }
            callbacks.onLocalDescription(final.sdp, dtls)
        }
    }

    /// ICE servers (M6 D4 → PLAN-v5 §6.5): the explicit JSON override wins;
    /// otherwise the relay's welcome frame (STUN + time-limited TURN creds —
    /// the one-URL contract); otherwise STUN derived from the relay host.
    static func iceServers(from settings: (String) -> String?, welcome: RelayWelcome?) -> [RTCIceServer] {
        if let json = settings("call.iceServersJSON"),
           let urls = try? JSONDecoder().decode([String].self, from: Data(json.utf8)), !urls.isEmpty {
            return [RTCIceServer(urlStrings: urls)]
        }
        if let relayServers = welcome?.iceServers, !relayServers.isEmpty {
            return relayServers.map { server in
                RTCIceServer(urlStrings: server.urls, username: server.username, credential: server.credential)
            }
        }
        var servers: [RTCIceServer] = []
        if let relayURL = settings("relay.url"), let url = URL(string: relayURL), let host = url.host {
            servers.append(RTCIceServer(urlStrings: ["stun:\(host):3478"]))
        }
        return servers
    }
}

// MARK: - RTCPeerConnectionDelegate (WebRTC threads → main actor)

extension WebRTCCallSession: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        Task { @MainActor in
            switch newState {
            case .connected, .completed:
                self.callbacks.onIceConnected()
            case .failed:
                self.callbacks.onIceFailed("ICE connection failed")
            default:
                break // disconnected tolerates blips; closed follows our own close()
            }
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        Task { @MainActor in
            self.callbacks.onLocalCandidate(candidate)
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didReceive statisticsReport: RTCStatisticsReport) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        Task { @MainActor in
            guard let video = rtpReceiver.track as? RTCVideoTrack else { return }
            self.remoteVideoTrack = video
            self.callbacks.onRemoteVideoTrack(video)
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        Task { @MainActor in
            if rtpReceiver.track is RTCVideoTrack {
                self.remoteVideoTrack = nil
            }
        }
    }
}

// MARK: - Errors

enum CallError: LocalizedError {
    case mediaSetup(String)

    var errorDescription: String? {
        switch self {
        case let .mediaSetup(detail):
            return detail
        }
    }
}
