import Combine
import Foundation
import MeshCore
import OSLog
import WebRTC

/// The call state machine (M6): outgoing offer → ring → connect → active,
/// incoming ring → accept → connect → active. Owns exactly one call at a
/// time; concurrent offers answer `busy`.
///
/// Signaling rides `.call` envelopes (HPKE "call" context, signed — no ratchet
/// interaction); transport direct-first/relay-fallback via `MessageService`.
/// System integration is CallKit (ring UI, audio session, mute) — see
/// `CallKitProvider`. Media is `WebRTCCallSession` with identity-bound DTLS
/// fingerprints (M6 D3): the fingerprint travels inside the *signed* signaling
/// envelope and the received SDP must match it exactly.
///
/// Every ended call writes one `Message` row (`.callLog`) into the
/// conversation timeline — local only, never sent on the wire.
@MainActor
final class CallService: ObservableObject {
    enum Phase: Equatable {
        case idle
        /// Outgoing: creating/sending the offer.
        case offering
        /// Outgoing: offer sent, waiting for answer.
        case ringing
        /// Incoming: offer received, ringing (CallKit reported).
        case incoming
        /// Answer/offer exchanged, ICE connecting.
        case connecting
        case active
        case ended
    }

    enum EndReason: Equatable {
        case localHangup
        case remoteHangup
        /// Peer rejected or answered busy.
        case declined
        /// Outgoing never answered (caller timeout/cancel).
        case unavailable
        /// Incoming never answered (callee timeout).
        case missed
        case deniedPermissions
        case failed(String)
    }

    /// The one live call, for UI.
    struct CallInfo: Identifiable, Equatable {
        /// Signaling correlation id. Becomes the REAL callID once the sealed
        /// offer lands (a placeholder ring starts with a synthetic id while
        /// the CallKit-reported UUID stays stable via `callKitUUID`).
        var id: String
        var peerRoutingID: String
        var peerAlias: String
        var convID: String
        var isOutgoing: Bool
        var video: Bool
        var phase: Phase
        var connectedAt: Date?
        var isMuted = false
        /// Whether we are currently *sending* camera video.
        var isSendingVideo: Bool
        /// CallKit UUID reported to the system — differs from `id` when the
        /// call started as a placeholder ring (VoIP push landed before the
        /// sealed offer revealed the real callID, PLAN-v5 §6.5).
        var callKitUUID: UUID?
        /// True between the push-wake placeholder ring and the offer landing.
        var isPlaceholderIncoming = false
        /// Outgoing only: the callee's device confirmed it is ringing
        /// (`CallSignal.Kind.ringing`) — the far end is reachable.
        var peerRinging = false
        /// When this call state began (for the "still waiting for the device"
        /// hint on outgoing calls).
        var startedAt = Date()

        /// The UUID CallKit knows this call by.
        var systemCallUUID: UUID {
            callKitUUID ?? UUID(uuidString: id) ?? UUID()
        }

        /// When the full-screen call screen should be up (all but a ringing
        /// incoming call — CallKit owns that screen).
        var presenting: Bool {
            switch phase {
            case .offering, .ringing, .connecting, .active, .ended:
                return true
            case .incoming, .idle:
                return false
            }
        }
    }

    @Published private(set) var currentCall: CallInfo?
    /// Speakerphone override for the live call (see `setSpeaker`).
    @Published private(set) var isSpeakerOn = false
    /// Remote/local video tracks surfaced for `CallView` (nil until connected
    /// / capture started).
    @Published private(set) var remoteVideoTrack: RTCVideoTrackProxy?
    @Published private(set) var localVideoTrack: RTCVideoTrackProxy?

    let store: ChatStore
    let identity: any IdentityProviding
    private weak var messages: MessageService?
    private let callKit: CallKitProvider

    /// The pending incoming offer while ringing (accepted on answer).
    private var pendingIncoming: (signal: CallSignal, senderBundle: IdentityPublicBundle, routingID: String)?
    /// Ring timeout task — cancelled when the call progresses.
    private var ringTimeout: Task<Void, Never>?
    /// VoIP push correlation: push wakes the app before the offer arrives;
    /// remember the callID we were told about (best-effort, content-free).
    private(set) var pushedCallID: String?

    init(store: ChatStore, identity: any IdentityProviding, messages: MessageService) {
        self.store = store
        self.identity = identity
        self.messages = messages
        self.callKit = CallKitProvider()
        self.callKit.calls = self
        WebRTCCallSession.prepareAudioStack()
    }

    // MARK: Outgoing

    func startCall(convID: String, video: Bool) {
        guard currentCall == nil else { return }
        guard let conv = store.conversation(id: convID),
              let contact = store.contact(routingID: conv.peerRoutingID),
              let peerBundle = contact.identity,
              !contact.isBlocked else { return }

        let callID = UUID().uuidString
        currentCall = CallInfo(
            id: callID,
            peerRoutingID: contact.routingID,
            peerAlias: contact.alias,
            convID: conv.id,
            isOutgoing: true,
            video: video,
            phase: .offering,
            connectedAt: nil,
            isSendingVideo: video,
            callKitUUID: UUID(uuidString: callID)
        )
        let timeoutCallID = callID
        ringTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            // `sleep` throws when this task is cancelled — and cancelling the
            // timer is exactly what the answer/reject/hang-up paths do. A
            // cancelled timer must not fire: without these guards, cancelling
            // on answer woke this task immediately and ended the call the
            // instant the callee picked up.
            guard let self, !Task.isCancelled, self.currentCall?.id == timeoutCallID else { return }
            self.endCallLocally(reason: .unavailable)
        }

        // CallKit start (system "Calling…" screen + audio session plumbing).
        callKit.startOutgoingCall(uuid: UUID(uuidString: callID) ?? UUID(), alias: contact.alias, video: video)

        Task { await dialPeer(callID: callID, peerBundle: peerBundle, video: video) }
    }

    private func dialPeer(callID: String, peerBundle: IdentityPublicBundle, video: Bool) async {
        guard currentCall?.id == callID else { return }
        let granted = await WebRTCCallSession.requestPermissions(video: video)
        guard currentCall?.id == callID else { return }
        guard granted else {
            endCallLocally(reason: .deniedPermissions)
            return
        }
        guard let session = try? WebRTCCallSession(
            sendsVideo: video,
            iceServers: WebRTCCallSession.iceServers(
                from: { self.store.setting($0) },
                welcome: messages?.relayClient?.welcome
            ),
            callbacks: mediaCallbacks(callID: callID)
        ) else {
            endCallLocally(reason: .failed("media stack unavailable"))
            return
        }
        attachMedia(session: session)
        if video { session.startCamera() }

        let media = CallSignal.Media(video: video)
        let offerDeadline = ContinuousClock.now + .seconds(10)
        session.makeOffer()
        // onLocalDescription fires when gathering completes (or times out).
        while currentCall?.phase == .offering, ContinuousClock.now < offerDeadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard currentCall?.id == callID, currentCall?.phase == .ringing,
              let sentOffer = pendingOfferSend else {
            if currentCall?.id == callID { endCallLocally(reason: .failed("offer could not be prepared")) }
            return
        }
        pendingOfferSend = nil
        // Ringback: the caller hears the far end ringing until the answer (or
        // reject / timeout) — CallKit has no ringback tone of its own.
        RingbackTone.shared.start()
        await sendSignal(CallSignal(
            callID: callID,
            kind: .offer,
            media: media,
            ts: nowMs(),
            sdp: sentOffer.sdp,
            dtls: sentOffer.dtls
        ), to: peerBundle)
    }

    // MARK: Incoming

    /// `.call` envelopes land here via MessageService.
    func handleIncomingSignal(_ signal: CallSignal, senderBundle: IdentityPublicBundle, senderRoutingID: String) async {
        switch signal.kind {
        case .offer:
            await handleOffer(signal, senderBundle: senderBundle, senderRoutingID: senderRoutingID)
        case .answer:
            await handleAnswer(signal, senderBundle: senderBundle)
        case .ringing:
            handlePeerRinging(callID: signal.callID)
        case .unknown:
            break
        case .ice:
            handleRemoteCandidate(signal)
        case .hangup:
            handleRemoteHangup(callID: signal.callID)
        case .reject, .busy:
            handleRejection(callID: signal.callID)
        }
    }

    /// VoIP push landed before the offer (content-free, PLAN-v5 §6.5): ring
    /// through CallKit IMMEDIATELY with placeholder details — Apple requires
    /// prompt reporting after a VoIP push, and blesses updating the caller
    /// info once fetched. `handleOffer` fills in the real caller.
    func ringForPush() {
        guard currentCall == nil else { return }
        let callID = UUID().uuidString
        currentCall = CallInfo(
            id: callID,
            peerRoutingID: "",
            peerAlias: "Meshage",
            convID: "",
            isOutgoing: false,
            video: false,
            phase: .incoming,
            connectedAt: nil,
            isSendingVideo: false,
            callKitUUID: UUID(uuidString: callID),
            isPlaceholderIncoming: true
        )
        remoteVideoTrack = nil
        localVideoTrack = nil
        let placeholderID = callID
        ringTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard let self, !Task.isCancelled, self.currentCall?.id == placeholderID else { return }
            self.timeoutPlaceholder()
        }
        callKit.reportIncomingCall(uuid: UUID(uuidString: callID) ?? UUID(), alias: "Meshage", video: false)
    }

    /// Placeholder ring timeout: the offer never arrived (relay unreachable
    /// or stale). End quietly — we don't know who called, so no call-log row.
    private func timeoutPlaceholder() {
        guard let info = currentCall, info.isPlaceholderIncoming else { return }
        callKit.endActiveCall(uuidString: info.id)
        clearCall()
    }

    private func handleOffer(_ signal: CallSignal, senderBundle: IdentityPublicBundle, senderRoutingID: String) async {
        // Duplicate offer (direct + relay race).
        guard currentCall == nil || currentCall?.isPlaceholderIncoming == true else {
            if currentCall?.id == signal.callID {
                // Re-offer for the call that is already ringing: re-confirm so
                // a lost "ringing" ack still reaches the caller.
                if currentCall?.phase == .incoming {
                    await sendSignal(ringingSignal(for: signal), to: senderBundle)
                }
                return
            }
            await sendSignal(CallSignal(callID: signal.callID, kind: .busy, media: .init(video: false), ts: nowMs()), to: senderBundle)
            return
        }
        guard !signal.isStaleOffer(nowMs: nowMs()) else {
            // Stale offer (sat in the relay inbox while we were offline):
            // never ring, but the timeline records the missed call so it is
            // not silent (M6 staleness rule, PLAN-v5).
            Logger(subsystem: "app.meshage", category: "call")
                .error("stale offer dropped (logged as missed)")
            if let conv = store.conversation(peerRoutingID: senderRoutingID) {
                let info = CallInfo(
                    id: signal.callID,
                    peerRoutingID: senderRoutingID,
                    peerAlias: store.contact(routingID: senderRoutingID)?.alias ?? "Unknown",
                    convID: conv.id,
                    isOutgoing: false,
                    video: signal.media.video,
                    phase: .ended,
                    connectedAt: nil,
                    isSendingVideo: false
                )
                writeCallLog(info: info, state: .missed, durationMs: 0)
            }
            return
        }
        guard let sdp = signal.sdp else { return }
        guard CallSignal.sdpMatchesFingerprint(sdp, expected: signal.dtls ?? "") else {
            Logger(subsystem: "app.meshage", category: "call")
                .error("SECURITY — offer SDP DTLS fingerprint missing/mismatched — dropped")
            return
        }

        let alias = store.contact(routingID: senderRoutingID)?.alias ?? "Unknown"
        let conv = store.conversation(peerRoutingID: senderRoutingID)

        if let placeholder = currentCall, placeholder.isPlaceholderIncoming {
            // Fill in the already-ringing CallKit call (same system UUID).
            currentCall?.id = signal.callID
            currentCall?.peerRoutingID = senderRoutingID
            currentCall?.peerAlias = alias
            currentCall?.convID = conv?.id ?? ""
            currentCall?.video = signal.media.video
            currentCall?.isSendingVideo = signal.media.video
            currentCall?.isPlaceholderIncoming = false
            callKit.updateIncomingCall(
                uuidString: placeholder.systemCallUUID.uuidString,
                alias: alias,
                video: signal.media.video
            )
        } else {
            let info = CallInfo(
                id: signal.callID,
                peerRoutingID: senderRoutingID,
                peerAlias: alias,
                convID: conv?.id ?? "",
                isOutgoing: false,
                video: signal.media.video,
                phase: .incoming,
                connectedAt: nil,
                isSendingVideo: signal.media.video,
                callKitUUID: UUID(uuidString: signal.callID)
            )
            currentCall = info
            callKit.reportIncomingCall(uuid: UUID(uuidString: signal.callID) ?? UUID(), alias: alias, video: signal.media.video)
        }
        pendingIncoming = (signal, senderBundle, senderRoutingID)
        let incomingID = signal.callID
        ringTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard let self, !Task.isCancelled, self.currentCall?.id == incomingID else { return }
            self.timeoutIncoming()
        }
        // Tell the caller the device is ringing (reachability + "Ringing…"
        // instead of "Calling…"). Loss is harmless: the caller's timeout and
        // the status hint still work without it.
        await sendSignal(ringingSignal(for: signal), to: senderBundle)
    }

    private func ringingSignal(for offer: CallSignal) -> CallSignal {
        CallSignal(callID: offer.callID, kind: .ringing, media: .init(video: offer.media.video), ts: nowMs())
    }

    /// User answered (CallKit action or in-app UI).
    func acceptCall() {
        guard let info = currentCall, info.phase == .incoming,
              let pending = pendingIncoming else { return }
        ringTimeout?.cancel()
        currentCall?.phase = .connecting

        Task {
            let mediaOK = await WebRTCCallSession.requestPermissions(video: info.video)
            guard currentCall?.id == info.id else { return }
            guard mediaOK else {
                await declineCall()
                return
            }
            guard let session = try? WebRTCCallSession(
                sendsVideo: info.video,
                iceServers: WebRTCCallSession.iceServers(
                    from: { self.store.setting($0) },
                    welcome: messages?.relayClient?.welcome
                ),
                callbacks: mediaCallbacks(callID: info.id)
            ) else {
                endCallLocally(reason: .failed("media stack unavailable"))
                return
            }
            attachMedia(session: session)
            if info.video { session.startCamera() }
            session.applyRemoteOfferAndAnswer(remoteSDP: pending.signal.sdp ?? "")
        }
    }

    /// Answer SDP prepared by the media stack — send it (called via callbacks).
    func sendAnswerIfNeeded(sdp: String, dtls: String) async {
        guard let info = currentCall, info.phase == .connecting,
              let pending = pendingIncoming, let media = mediaSession else { return }
        // Verify the *received* offer's SDP fingerprint one more time against
        // the authenticated value before our answer reveals media candidates.
        guard media.verifyRemoteFingerprint(sdp: pending.signal.sdp ?? "", authenticated: pending.signal.dtls ?? "") else {
            endCallLocally(reason: .failed("DTLS fingerprint mismatch"))
            return
        }
        await sendSignal(
            CallSignal(callID: info.id, kind: .answer, media: .init(video: info.video), ts: nowMs(), sdp: sdp, dtls: dtls),
            to: pending.senderBundle
        )
    }

    /// User declined (CallKit action or in-app UI).
    func declineCall() async {
        guard let info = currentCall, info.phase == .incoming else { return }
        ringTimeout?.cancel()
        if let pending = pendingIncoming {
            await sendSignal(CallSignal(callID: info.id, kind: .reject, media: .init(video: false), ts: nowMs()), to: pending.senderBundle)
        }
        // A declined placeholder (offer never landed) has nobody to signal.
        if !info.isPlaceholderIncoming {
            writeCallLog(info: info, state: .declined, durationMs: 0)
        }
        callKit.endActiveCall(uuidString: info.systemCallUUID.uuidString)
        clearCall()
    }

    /// Ring timeout on the incoming side — nobody answered.
    private func timeoutIncoming() {
        guard let info = currentCall, info.phase == .incoming else { return }
        Task { [weak self] in
            if let pending = self?.pendingIncoming {
                await self?.sendSignal(
                    CallSignal(callID: pending.signal.callID, kind: .hangup, media: .init(video: false), ts: nowMs()),
                    to: pending.senderBundle
                )
            }
            self?.writeCallLog(info: info, state: .missed, durationMs: 0)
            self?.callKit.endActiveCall(uuidString: info.id)
            self?.clearCall()
        }
    }

    // MARK: Signal handlers

    private func handleAnswer(_ signal: CallSignal, senderBundle: IdentityPublicBundle) async {
        guard let info = currentCall, info.id == signal.callID, info.isOutgoing, info.phase == .ringing,
              let media = mediaSession, let sdp = signal.sdp else { return }
        ringTimeout?.cancel()
        guard media.verifyRemoteFingerprint(sdp: sdp, authenticated: signal.dtls ?? "") else {
            endCallLocally(reason: .failed("DTLS fingerprint mismatch"))
            return
        }
        RingbackTone.shared.stop()
        currentCall?.phase = .connecting
        media.applyRemoteAnswer(remoteSDP: sdp)
    }

    /// The callee's device says it is ringing: the offer landed and CallKit
    /// is ringing over there. Flips the caller's status from "Calling…" to
    /// "Ringing…" — the reachability signal the caller was missing.
    private func handlePeerRinging(callID: String) {
        guard let info = currentCall, info.id == callID, info.isOutgoing, info.phase == .ringing else { return }
        currentCall?.peerRinging = true
    }

    private func handleRemoteCandidate(_ signal: CallSignal) {
        // Trickle ICE (PLAN-v5 §6.5): candidates arrive as .ice signals.
        guard let json = signal.candidate, let data = json.data(using: .utf8),
              let candidate = try? JSONDecoder().decode(SerializedCandidate.self, from: data) else { return }
        let rtc = RTCIceCandidate(
            sdp: candidate.sdp,
            sdpMLineIndex: candidate.index,
            sdpMid: candidate.mid
        )
        mediaSession?.addRemoteCandidate(rtc)
    }

    private func handleRemoteHangup(callID: String) {
        guard let info = currentCall, info.id == callID else { return }
        ringTimeout?.cancel()
        switch info.phase {
        case .ringing, .incoming:
            // Peer cancelled / hung up before the call was answered.
            writeCallLog(info: info, state: .missed, durationMs: 0)
        case .offering:
            writeCallLog(info: info, state: .unavailable, durationMs: 0)
        case .connecting, .active:
            writeCallLog(info: info, state: info.connectedAt == nil ? .missed : .completed, durationMs: elapsedMs(info))
        default:
            break
        }
        callKit.endActiveCall(uuidString: info.systemCallUUID.uuidString)
        mediaSession?.close()
        mediaSession = nil
        clearCall()
    }

    private func handleRejection(callID: String) {
        guard let info = currentCall, info.id == callID, info.isOutgoing else { return }
        ringTimeout?.cancel()
        writeCallLog(info: info, state: .declined, durationMs: 0)
        callKit.endActiveCall(uuidString: info.systemCallUUID.uuidString)
        mediaSession?.close()
        mediaSession = nil
        clearCall()
    }

    // MARK: Local actions

    /// Hang up the current call (user action).
    func hangUp() async {
        guard let info = currentCall else { return }
        ringTimeout?.cancel()
        if !info.isPlaceholderIncoming,
           let contact = store.contact(routingID: info.peerRoutingID), let peerBundle = contact.identity {
            await sendSignal(CallSignal(callID: info.id, kind: .hangup, media: .init(video: false), ts: nowMs()), to: peerBundle)
        }
        if !info.isPlaceholderIncoming {
            writeCallLog(
                info: info,
                state: info.connectedAt == nil
                    ? (info.isOutgoing ? .unavailable : .missed)
                    : .completed,
                durationMs: elapsedMs(info)
            )
        }
        callKit.endActiveCall(uuidString: info.systemCallUUID.uuidString)
        mediaSession?.close()
        mediaSession = nil
        clearCall()
    }

    /// Terminate locally without notifying the peer (permission failure,
    /// local setup failure mid-offer).
    private func endCallLocally(reason: EndReason) {
        guard let info = currentCall else { return }
        ringTimeout?.cancel()
        switch reason {
        case .unavailable:
            Task { [weak self] in
                if let contact = self?.store.contact(routingID: info.peerRoutingID), let peerBundle = contact.identity {
                    await self?.sendSignal(CallSignal(callID: info.id, kind: .hangup, media: .init(video: false), ts: nowMs()), to: peerBundle)
                }
            }
            writeCallLog(info: info, state: .unavailable, durationMs: 0)
        case .deniedPermissions:
            writeCallLog(info: info, state: .failed, durationMs: 0)
        case let .failed(detail):
            Logger(subsystem: "app.meshage", category: "call").error("call failed: \(detail, privacy: .public)")
            writeCallLog(info: info, state: .failed, durationMs: 0)
        default:
            writeCallLog(info: info, state: .failed, durationMs: 0)
        }
        callKit.endActiveCall(uuidString: info.systemCallUUID.uuidString)
        mediaSession?.close()
        mediaSession = nil
        clearCall()
    }

    func setMuted(_ muted: Bool) {
        currentCall?.isMuted = muted
        mediaSession?.setAudioEnabled(!muted)
    }

    func toggleVideo() {
        guard let info = currentCall, let mediaSession else { return }
        let next = !info.isSendingVideo
        currentCall?.isSendingVideo = next
        mediaSession.setVideoEnabled(next)
        if next { mediaSession.startCamera() }
    }

    func flipCamera() {
        mediaSession?.switchCamera()
    }

    /// Speakerphone on/off: a manual audio-route override on the live session.
    func setSpeaker(_ on: Bool) {
        isSpeakerOn = on
        mediaSession?.setSpeaker(on)
    }

    // MARK: Media callbacks

    private var mediaSession: WebRTCCallSession?
    /// Offer prepared by the media stack, awaiting send.
    private var pendingOfferSend: (sdp: String, dtls: String)?

    private func attachMedia(session: WebRTCCallSession) {
        mediaSession = session
        if let track = session.localVideoTrackForUI {
            localVideoTrack = RTCVideoTrackProxy(track: track)
        }
    }

    private func mediaCallbacks(callID: String) -> CallMediaCallbacks {
        CallMediaCallbacks(
            onIceConnected: { [weak self] in
                self?.mediaConnected(callID: callID)
            },
            onIceFailed: { [weak self] detail in
                self?.mediaFailed(callID: callID, detail: detail)
            },
            onLocalDescription: { [weak self] sdp, dtls in
                Task { await self?.handleLocalDescription(callID: callID, sdp: sdp, dtls: dtls) }
            },
            onLocalCandidate: { [weak self] candidate in
                self?.sendIceCandidate(candidate, callID: callID)
            },
            onRemoteVideoTrack: { [weak self] track in
                self?.remoteVideoTrack = RTCVideoTrackProxy(track: track)
            }
        )
    }

    /// Wire form for one trickled candidate (CallSignal.candidate JSON).
    struct SerializedCandidate: Codable {
        let sdp: String
        let mid: String?
        let index: Int32
    }

    private func sendIceCandidate(_ candidate: RTCIceCandidate, callID: String) {
        guard let info = currentCall, info.id == callID,
              let peerBundle = store.contact(routingID: info.peerRoutingID)?.identity else { return }
        let serialized = SerializedCandidate(sdp: candidate.sdp, mid: candidate.sdpMid, index: candidate.sdpMLineIndex)
        let json = (try? JSONEncoder().encode(serialized)).flatMap { String(data: $0, encoding: .utf8) }
        Task {
            await sendSignal(CallSignal(callID: callID, kind: .ice, media: .init(video: info.video), ts: nowMs(), candidate: json), to: peerBundle)
        }
    }

    private func handleLocalDescription(callID: String, sdp: String, dtls: String) async {
        guard let info = currentCall, info.id == callID else { return }
        if info.isOutgoing {
            pendingOfferSend = (sdp, dtls)
            currentCall?.phase = .ringing
        } else {
            await sendAnswerIfNeeded(sdp: sdp, dtls: dtls)
        }
    }

    private func mediaConnected(callID: String) {
        guard let info = currentCall, info.id == callID else { return }
        guard info.phase == .connecting || info.phase == .ringing else { return }
        currentCall?.phase = .active
        currentCall?.connectedAt = Date()
        if info.isOutgoing {
            callKit.markOutgoingConnected(uuidString: info.id)
        }
    }

    private func mediaFailed(callID: String, detail: String) {
        guard let info = currentCall, info.id == callID else { return }
        guard info.phase != .ended else { return }
        endCallLocally(reason: .failed(detail))
    }

    // MARK: CallKit plumbing

    func callKitDidAnswer() {
        acceptCall()
    }

    func callKitDidEnd() {
        Task { await hangUp() }
    }

    func callKitDidSetMuted(_ muted: Bool) {
        setMuted(muted)
    }

    func callKitReportedOutgoing() {
        // System screen shown; nothing to do — dialing continues in dialPeer.
    }

    // MARK: VoIP push correlation

    /// PushKit woke us for an incoming call whose offer may not have arrived
    /// yet (content-free push, M6 D5). The offer itself comes from the relay
    /// fetch that `MessageService.start()` triggers; this records the callID
    /// so UI/logs can correlate.
    func noteIncomingPush(callID: String?) {
        pushedCallID = callID
    }

    // MARK: Helpers

    private func sendSignal(_ signal: CallSignal, to peerBundle: IdentityPublicBundle) async {
        guard let messages else { return }
        guard let body = try? identity.keystore.sealCallSignal(signal, to: peerBundle) else { return }
        var envelope = Envelope(
            type: .call,
            to: peerBundle.base64,
            conv: store.conversation(peerRoutingID: Fingerprint.routingID(for: peerBundle))?.id,
            sender: identity.bundle.base64,
            body: body
        )
        try? envelope.sign(with: identity.keystore)
        if let contact = store.contact(routingID: Fingerprint.routingID(for: peerBundle)) {
            await messages.deliverCallEnvelope(envelope, contact: contact)
        }
    }

    private func clearCall() {
        RingbackTone.shared.stop()
        pendingIncoming = nil
        pendingOfferSend = nil
        remoteVideoTrack = nil
        localVideoTrack = nil
        isSpeakerOn = false
        currentCall?.phase = .ended
        currentCall = nil
    }

    private func elapsedMs(_ info: CallInfo) -> Int64 {
        guard let connectedAt = info.connectedAt else { return 0 }
        return Int64(Date().timeIntervalSince(connectedAt) * 1000)
    }

    private func writeCallLog(info: CallInfo, state: CallLog.State, durationMs: Int64) {
        let log = CallLog(video: info.video, state: state, durationMs: durationMs)
        let json = (try? JSONEncoder().encode(log)).flatMap { String(data: $0, encoding: .utf8) }
        let now = Date().timeIntervalSince1970
        let message = Message(
            id: "call-\(info.id)",
            conv: info.convID,
            senderRoutingID: info.isOutgoing ? identity.routingID : info.peerRoutingID,
            seq: 0, // call rows are local-only, outside the wire sequence space
            ts: now * 1000,
            kind: .callLog,
            text: nil,
            attachmentJSON: nil,
            callJSON: json,
            direction: info.isOutgoing ? "out" : "in",
            state: "delivered",
            receivedAt: now
        )
        store.appendCallLog(convID: info.convID, message: message)
    }

    /// Relay time, when the home relay told us its clock: both ends of a call
    /// then judge offer staleness on one clock, and a phone whose own clock is
    /// off neither drops fresh offers as stale nor revives week-old ones.
    private func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000) + (messages?.relayClient?.serverTimeOffsetMs ?? 0)
    }
}

/// Video tracks must cross into SwiftUI views; libwebrtc types are not
/// Sendable, so views read through this tiny holder from the main actor.
final class RTCVideoTrackProxy: Equatable {
    let track: RTCVideoTrack

    init(track: RTCVideoTrack) {
        self.track = track
    }

    static func == (lhs: RTCVideoTrackProxy, rhs: RTCVideoTrackProxy) -> Bool {
        lhs === rhs
    }
}
