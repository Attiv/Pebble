import Foundation
import UserNotifications

final class NotificationDelivery {
    private let lock = NSLock()
    private let fallback: UNNotificationContent
    private var handler: ((UNNotificationContent) -> Void)?
    private var cancellation:(() -> Void)?

    init(content: UNNotificationContent, handler: @escaping (UNNotificationContent) -> Void) {
        fallback = content.copy() as! UNNotificationContent
        self.handler = handler
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handler == nil
    }

    func attachCancellation(_ stop:@escaping () -> Void) {
        lock.lock()
        if handler != nil {cancellation=stop;lock.unlock()}
        else {lock.unlock();stop()}
    }

    func finish(_ content: UNNotificationContent? = nil) {
        lock.lock()
        let callback = handler
        let stop=cancellation
        handler = nil
        cancellation=nil
        lock.unlock()
        // Invoke outside the lock: expiration and a completed sync can race.
        stop?()
        callback?(content ?? fallback)
    }
}
