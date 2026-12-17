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

        if let beta = request.content.userInfo["pebble_gmail_beta"] {
            guard let signal = GmailBetaAlertSignal(beta) else {current.finish();return}
            beginBeta(signal, request:request, delivery:current)
            return
        }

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
            _ = GmailBetaAlertState.markBadge(groupDir)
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

    private func beginBeta(_ signal:GmailBetaAlertSignal, request:UNNotificationRequest,delivery:NotificationDelivery) {
        guard let group=PebbleMobileShared.appGroupDataDir(),
              let scope=GmailBetaAlertState.scope(group),
              !GmailBetaAlertState.explicitlyRemoved(scope,signal.slot),
              let dek=PebbleMobileShared.readDekHex() else {delivery.finish();return}
        let appURL=Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        guard appURL.pathExtension=="app",let app=Bundle(url:appURL),
              let prefix=app.object(forInfoDictionaryKey:"PebbleGoogleClientPrefix") as? String,
              prefix.range(of:#"^[0-9]+-[a-z0-9]+$"#,options:.regularExpression) != nil
        else {delivery.finish();return}
        let client=prefix+".apps.googleusercontent.com"
        let task=Task {
            let settings=await UNUserNotificationCenter.current().notificationSettings()
            // Never load preview text when iOS preview privacy is None or
            // requires unlock. No title/body from APNs is trusted as mail.
            let optIn=settings.showPreviewsSetting == .always &&
                GmailBetaAlertState.allowsHeaders(scope,signal.slot)
            let mayBadge=settings.badgeSetting == .enabled
            let epoch=mayBadge ? GmailBetaAlertState.markBadge(group) : nil
            guard !Task.isCancelled,!delivery.isFinished,(optIn || mayBadge),
                let data=try? GmailBetaAlert.snapshot(group,signal,dek,client:client),
                data.scope==scope else {delivery.finish();return}
            let first=GmailBetaAlertState.firstDelivery(scope,signal.slot,signal.id)
            // A duplicate can refresh the real system badge (no increment),
            // but its headers and sound are not presented repeatedly.
            let mayShow=optIn && first
            let resolved=await GmailBetaAlert.resolve(data,signal:signal,client:client,preview:mayShow,badge:epoch != nil)
            guard !Task.isCancelled,!delivery.isFinished,
                  GmailBetaAlertState.scope(group)==scope,
                  !GmailBetaAlertState.explicitlyRemoved(scope,signal.slot),
                  let m=request.content.mutableCopy() as? UNMutableNotificationContent else {delivery.finish();return}
            if resolved.verified {GmailBetaAlertState.setEnabled(scope,signal.slot,true)}
            if !first {m.sound=nil}
            if mayShow,GmailBetaAlertState.allowsHeaders(scope,signal.slot),let display=resolved.display {
                m.title=display.from
                m.subtitle=display.subject
                // The existing generic text is the only body; no mail content.
            }
            if let epoch,let count=resolved.badge,GmailBetaAlertState.latest(epoch,group) {
                m.badge=NSNumber(value:count)
            }
            delivery.finish(m)
        }
        delivery.attachCancellation {task.cancel()}
        DispatchQueue.global(qos:.utility).asyncAfter(deadline:.now()+8) {
            delivery.finish()
        }
    }

    override func serviceExtensionTimeWillExpire() {
        stateLock.lock()
        let current = delivery
        stateLock.unlock()
        current?.finish()
    }
}
