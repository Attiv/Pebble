import Foundation
import UserNotifications

final class NotificationDelivery {
    private let lock = NSLock()
    private let fallback: UNNotificationContent
    private var handler: ((UNNotificationContent) -> Void)?

    init(content: UNNotificationContent, handler: @escaping (UNNotificationContent) -> Void) {
        fallback = content.copy() as! UNNotificationContent
        self.handler = handler
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handler == nil
    }

    func finish(_ content: UNNotificationContent? = nil) {
        lock.lock()
        let callback = handler
        handler = nil
        lock.unlock()
        // Invoke outside the lock: expiration and a completed sync can race.
        callback?(content ?? fallback)
    }
}
