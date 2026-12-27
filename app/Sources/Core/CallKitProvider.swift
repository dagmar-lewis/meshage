import AVFoundation
import CallKit
import Foundation
import OSLog
import WebRTC

/// CallKit glue (M6 D5): the system owns incoming/outgoing call UI, audio
/// session activation and mute; `CallService` drives the media stack.
///
/// Apple requires VoIP apps to report calls to CallKit and wake via PushKit —
/// this provider is that reporting path. Audio activation is manual
/// (`RTCAudioSession.useManualAudio`) and driven by `didActivateAudioSession`,
/// which is what keeps a backgrounded answered call producing audio/video.
///
/// Main actor: the provider is configured with `queue: nil` (main queue), and
/// every delegate action forwards into `CallService` (@MainActor).
@objc @MainActor final class CallKitProvider: NSObject, CXProviderDelegate {
    let provider: CXProvider
    let callController = CXCallController()
    /// Set by CallService at construction (callKit.calls = self).
    weak var calls: CallService?

    override init() {
        let config = CXProviderConfiguration(localizedName: "Meshage")
        config.supportsVideo = true
        config.maximumCallsPerCallGroup = 1
        config.maximumCallGroups = 1
        config.includesCallsInRecents = true
        provider = CXProvider(configuration: config)
        super.init()
        provider.setDelegate(self, queue: nil) // main queue — CallService is @MainActor
    }

    // MARK: Report actions (CallService → CallKit)

    /// Outgoing call: present the system "Calling…" screen.
    func startOutgoingCall(uuid: UUID, alias: String, video: Bool) {
        let handle = CXHandle(type: .generic, value: alias)
        let start = CXStartCallAction(call: uuid, handle: handle)
        start.isVideo = video
        callController.requestTransaction(with: [start]) { error in
            if let error {
                Logger(subsystem: "app.meshage", category: "call").error("CallKit start transaction failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Incoming call: ring (system UI; foregrounded calls ring here too).
    func reportIncomingCall(uuid: UUID, alias: String, video: Bool) {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: alias)
        update.hasVideo = video
        update.localizedCallerName = alias
        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            if let error {
                Logger(subsystem: "app.meshage", category: "call").error("CallKit incoming report failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func endActiveCall(uuidString: String) {
        guard let uuid = UUID(uuidString: uuidString) else { return }
        callController.requestTransaction(with: [CXEndCallAction(call: uuid)]) { _ in }
    }

    /// Update an already-reported incoming call — the caller's name/video
    /// once the sealed offer lands after a content-free VoIP push. Apple
    /// endorses report-early/update-late for push-woken calls (PLAN-v5 §6.5).
    func updateIncomingCall(uuidString: String, alias: String, video: Bool) {
        guard let uuid = UUID(uuidString: uuidString) else { return }
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: alias)
        update.hasVideo = video
        update.localizedCallerName = alias
        provider.reportCall(with: uuid, updated: update)
    }

    /// Outgoing call reached the media-connected state — flip the system
    /// screen from "calling…" to connected (recents duration starts here).
    func markOutgoingConnected(uuidString: String) {
        guard let uuid = UUID(uuidString: uuidString) else { return }
        provider.reportOutgoingCall(with: uuid, connectedAt: Date())
    }

    // MARK: CXProviderDelegate (CallKit → CallService)

    func providerDidBegin(_ provider: CXProvider) {}

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        // Outgoing: the system shows "calling…" once the action is fulfilled;
        // markOutgoingConnected flips it when media actually flows.
        calls?.callKitReportedOutgoing()
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        // Configure the audio session category before activation so WebRTC's
        // manual-audio path picks up the right mode. Fulfilling the action is
        // what marks the incoming call connected — no separate report needed.
        configureAudioSession(video: calls?.currentCall?.video ?? false)
        calls?.callKitDidAnswer()
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        calls?.callKitDidEnd()
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        calls?.callKitDidSetMuted(action.isMuted)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        Logger(subsystem: "app.meshage", category: "call").error("CallKit action timed out: \(String(describing: type(of: action)), privacy: .public)")
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        // Hand the system-activated session to WebRTC (manual audio mode).
        RTCAudioSession.sharedInstance().audioSessionDidActivate(audioSession)
        RTCAudioSession.sharedInstance().isAudioEnabled = true
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        RTCAudioSession.sharedInstance().audioSessionDidDeactivate(audioSession)
    }

    func providerDidReset(_ provider: CXProvider) {
        calls?.callKitDidEnd()
    }

    private func configureAudioSession(video: Bool) {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            if video {
                try audioSession.setCategory(.playAndRecord, mode: .videoChat, options: [.allowBluetooth, .defaultToSpeaker])
            } else {
                try audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
            }
        } catch {
            Logger(subsystem: "app.meshage", category: "call").error("CallKit audio session category failed: \(String(describing: error), privacy: .public)")
        }
    }
}
