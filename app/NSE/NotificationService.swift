import UserNotifications

/// Notification Service Extension (PLAN-v5 §6.4): the gateway sends alerts with
/// `mutable-content: 1` and the sender's HPKE-sealed preview. This runs as the
/// notification arrives, opens the preview with the shared agreement key and
/// swaps the content-free fallback ("New message") for the real sender and
/// snippet. It never opens the message database and never derives a ratchet
/// key: the preview is a self-contained sealed value (`PushPreviewCodec`).
///
/// Anything it cannot open — previews turned off by the sender, a missing
/// key, a tampered payload — falls through unchanged to the content-free text.
final class NotificationService: UNNotificationServiceExtension {
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttempt: UNMutableNotificationContent?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        let best = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        bestAttempt = best

        if let sealed = request.content.userInfo["preview"] as? String,
           let material = PreviewKeyStore.load(),
           let preview = PreviewUnlocker.open(
               sealed, material: material, allowedSenders: PreviewKeyStore.knownSenders()
           ) {
            best.title = preview.title
            best.body = preview.body
            // `conv` is the sender's routing id — the receiver's key for this
            // thread — so a tap opens the right conversation.
            if let conv = preview.conv {
                best.userInfo["conv"] = conv
                best.threadIdentifier = conv
            }
        }
        contentHandler(best)
        self.contentHandler = nil
    }

    /// The system is about to give up waiting: deliver what we have (the
    /// fallback text if opening never finished).
    override func serviceExtensionTimeWillExpire() {
        if let contentHandler, let bestAttempt {
            contentHandler(bestAttempt)
        }
        contentHandler = nil
    }
}
