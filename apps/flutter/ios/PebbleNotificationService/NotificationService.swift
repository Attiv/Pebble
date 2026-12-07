import UserNotifications
import Foundation

/// iOS UNNotificationServiceExtension target (`com.vitta.pebble.NotificationService`).
///
/// Runs the pure-Swift wakeup sync (PebbleWakeupSync) against the shared
/// app-group profile; it never initializes a WebView or a search index.
final class NotificationService: UNNotificationServiceExtension {
    private let stateLock = NSLock()
    private var delivery: NotificationDelivery?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        let current = NotificationDelivery(content: request.content, handler: contentHandler)
        stateLock.lock()
        let previous = delivery
        delivery = current
        stateLock.unlock()
        previous?.finish()

        guard
            let pebble = request.content.userInfo["pebble"] as? [String: Any],
            let accountId = pebble["account_id"] as? String,
            !accountId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            accountId.utf16.count <= 512,
            !accountId.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
            let groupDir = PebbleMobileShared.appGroupDataDir(),
            let dekHex = PebbleMobileShared.readDekHex()
        else {
            current.finish()
            return
        }

        let cursorHint = pebble["cursor"] as? String
        if let cursorHint, cursorHint.utf16.count > 1024 ||
            cursorHint.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            current.finish()
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            guard !current.isFinished else { return }
            let parsed = PebbleWakeupSync.handlePush(
                dataDir: groupDir.path, dekHex: dekHex,
                accountId: accountId, cursorHint: cursorHint)
            guard parsed.ok, parsed.accountId == accountId else {
                current.finish()
                return
            }

            let mutable = (request.content.mutableCopy() as? UNMutableNotificationContent)
                ?? UNMutableNotificationContent()
            mutable.badge = NSNumber(value: parsed.totalUnread)
            if parsed.shouldNotify {
                mutable.title = parsed.senderName ?? "Pebble"
                mutable.subtitle = parsed.subject ?? ""
                mutable.body = parsed.snippet ?? ""
                if let msgId = parsed.messageId, !msgId.isEmpty, msgId.utf16.count <= 512,
                   !msgId.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
                    var info = mutable.userInfo
                    info["message_id"] = msgId
                    info["account_id"] = parsed.accountId
                    mutable.userInfo = info
                }
            }
            current.finish(mutable)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        stateLock.lock()
        let current = delivery
        stateLock.unlock()
        current?.finish()
    }
}
