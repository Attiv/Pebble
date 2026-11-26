import UserNotifications
import Foundation

/// iOS UNNotificationServiceExtension target (`com.vitta.pebble.NotificationService`).
///
/// Links against `libpebble_nse.a` (header: `crates/pebble-nse/include/pebble_nse.h`),
/// keeping memory under iOS's 24 MB ceiling by excluding WebView and Tantivy.
final class NotificationService: UNNotificationServiceExtension {
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?

    private struct WakeupSyncResult: Decodable {
        let ok: Bool
        let should_notify: Bool
        let account_id: String
        let message_id: String?
        let sender_name: String?
        let subject: String?
        let snippet: String?
        let new_count: Int
        let total_unread: Int
    }

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        let mutable = (request.content.mutableCopy() as? UNMutableNotificationContent)
            ?? UNMutableNotificationContent()
        self.bestAttemptContent = mutable

        guard
            let pebble = request.content.userInfo["pebble"] as? [String: Any],
            let accountId = pebble["account_id"] as? String,
            let groupDir = PebbleMobileShared.appGroupDataDir(),
            let dekHex = PebbleMobileShared.readDekHex()
        else {
            contentHandler(mutable)
            return
        }

        let cursorHint = pebble["cursor"] as? String

        DispatchQueue.global(qos: .userInitiated).async {
            let rawPtr: UnsafeMutablePointer<CChar>? = groupDir.path.withCString { dirPtr in
                dekHex.withCString { dekPtr in
                    accountId.withCString { accPtr in
                        if let cursor = cursorHint {
                            return cursor.withCString { curPtr in
                                pebble_nse_handle_push(dirPtr, dekPtr, accPtr, curPtr)
                            }
                        } else {
                            return pebble_nse_handle_push(dirPtr, dekPtr, accPtr, nil)
                        }
                    }
                }
            }

            defer {
                if let ptr = rawPtr {
                    pebble_nse_free_string(ptr)
                }
            }

            guard let ptr = rawPtr,
                  let data = String(cString: ptr).data(using: .utf8),
                  let parsed = try? JSONDecoder().decode(WakeupSyncResult.self, from: data),
                  parsed.ok else {
                contentHandler(mutable)
                return
            }

            mutable.badge = NSNumber(value: parsed.total_unread)
            if parsed.should_notify {
                mutable.title = parsed.sender_name ?? "Pebble"
                mutable.subtitle = parsed.subject ?? ""
                mutable.body = parsed.snippet ?? ""
                if let msgId = parsed.message_id {
                    var info = mutable.userInfo
                    info["message_id"] = msgId
                    info["account_id"] = parsed.account_id
                    mutable.userInfo = info
                }
            }
            contentHandler(mutable)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        if let contentHandler, let bestAttemptContent {
            contentHandler(bestAttemptContent)
        }
    }
}
