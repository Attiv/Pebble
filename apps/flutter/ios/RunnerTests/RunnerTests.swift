import Flutter
import Testing
import UserNotifications
import UIKit
@testable import Runner

struct RunnerTests {

  @Test func notificationExpiryCompletesOnceWithAnImmutableFallback() {
    let original = UNMutableNotificationContent()
    original.body = "Original fallback"
    var delivered = [UNNotificationContent]()
    let completion = NotificationDelivery(content: original) { delivered.append($0) }
    original.body = "Changed after the request was captured"
    completion.finish()
    let late = UNMutableNotificationContent()
    late.body = "Late provider response"
    completion.finish(late)
    #expect(completion.isFinished)
    #expect(delivered.count == 1)
    #expect(delivered.first?.body == "Original fallback")
  }

  @Test func notificationResultWinsBeforeExpiryAndCanReenterCompletion() {
    let original = UNMutableNotificationContent()
    original.body = "Fallback"
    let enriched = UNMutableNotificationContent()
    enriched.body = "New mail"
    var delivered = [UNNotificationContent]()
    var completion: NotificationDelivery!
    completion = NotificationDelivery(content: original) { content in
      delivered.append(content)
      completion.finish()
    }
    completion.finish(enriched)
    completion.finish()
    #expect(completion.isFinished)
    #expect(delivered.count == 1)
    #expect(delivered.first?.body == "New mail")
  }

  @Test func concurrentNotificationCompletionsDeliverExactlyOnce() {
    let lock = NSLock()
    var count = 0
    let completion = NotificationDelivery(content: UNMutableNotificationContent()) { _ in
      lock.lock()
      count += 1
      lock.unlock()
    }
    DispatchQueue.concurrentPerform(iterations: 32) { _ in completion.finish() }
    #expect(completion.isFinished)
    #expect(count == 1)
  }

  @Test func pushHintsValidateAccountIDsWithoutUsingRemoteCursors() {
    #expect(PushNotificationIntake.accountID(["pebble": ["account_id": "account-1",
      "cursor": "PRIVATE_REMOTE_CURSOR"]]) == "account-1")
    #expect(PushNotificationIntake.accountID(["account_id": "account-1"]) == nil)
    #expect(PushNotificationIntake.accountID(["pebble": "account-1"]) == nil)
    let invalidIDs: [Any] = ["", "   ", "a\nb", "a\u{007f}b", "a\u{0085}b",
      String(repeating: "a", count: 513), String(repeating: "😀", count: 257), 42, NSNull()]
    for value in invalidIDs {
      #expect(PushNotificationIntake.accountID(["pebble": ["account_id": value]]) == nil)
    }
    let boundary = String(repeating: "😀", count: 256)
    #expect(PushNotificationIntake.accountID(["pebble": ["account_id": boundary]]) == boundary)
  }

  @Test func pushOpenRoutesRequireMatchingAccountsAndNeverUseRemoteCursorsAsMessages() {
    let route = ["account_id": "account-1", "message_id": "message-1"]
    #expect(PushNotificationIntake.openRoute(route) == ["accountId": "account-1", "messageId": "message-1"])
    #expect(PushNotificationIntake.openRoute(["account_id": "account-1", "message_id": "message-1",
      "pebble": ["account_id": "account-1"]]) != nil)
    #expect(PushNotificationIntake.openRoute(["pebble": ["account_id": "account-1",
      "cursor": "PRIVATE_SERVER_CURSOR"]]) == ["accountId": "account-1"])
    #expect(PushNotificationIntake.openRoute(["account_id": "account-1",
      "pebble": ["account_id": "account-1"]]) == ["accountId": "account-1"])
    let invalidRoutes: [[AnyHashable: Any]] = [
      ["pebble": ["cursor": "server-cursor"]],
      ["pebble": ["account_id": "   "]],
      ["pebble": ["account_id": "a\nb"]],
      ["pebble": ["account_id": String(repeating: "a", count: 513)]],
      ["account_id": "account-1"],
      ["account_id": "other-account", "pebble": ["account_id": "account-1"]],
      ["account_id": NSNull(), "pebble": ["account_id": "account-1"]],
      ["message_id": "message-1", "pebble": ["account_id": "account-1"]],
      ["account_id": "account-1", "message_id": ""],
      ["account_id": "account-1", "message_id": "a\nb"],
      ["account_id": "account-1", "message_id": String(repeating: "a", count: 513)],
      ["account_id": "account-1", "message_id": "message-1", "pebble": ["account_id": "other-account"]],
      ["account_id": "account-1", "message_id": "message-1", "pebble": NSNull()],
      ["account_id": "account-1", "message_id": NSNull(), "pebble": ["account_id": "account-1"]],
    ]
    for info in invalidRoutes {
      #expect(PushNotificationIntake.openRoute(info) == nil)
    }
  }

  @MainActor @Test func foregroundPushSubscriptionReplacesAndCancelsWithoutRetainingHints() {
    let intake = PushNotificationIntake()
    let info: [AnyHashable: Any] = ["pebble": ["account_id": "account-1", "cursor": "PRIVATE_CURSOR"]]
    var first = [String]()
    var replacement = [String]()
    intake.receiveForeground(info)
    #expect(intake.onListen(withArguments: nil, eventSink: { value in
      if let account = value as? String { first.append(account) }
      else { Issue.record("Only the validated account ID may cross the event channel") }
    }) == nil)
    #expect(first.isEmpty)
    intake.receiveForeground(info)
    #expect(first == ["account-1"])
    #expect(intake.onListen(withArguments: nil, eventSink: { value in
      if let account = value as? String { replacement.append(account) }
    }) == nil)
    intake.receiveForeground(info)
    #expect(first == ["account-1"])
    #expect(replacement == ["account-1"])
    #expect(intake.onCancel(withArguments: nil) == nil)
    intake.receiveForeground(info)
    #expect(replacement == ["account-1"])
  }

  @MainActor @Test func pushOpensSurviveColdIntakeAndDrainOnceAcrossWarmCallbacks() {
    let intake = PushNotificationIntake()
    let first: [AnyHashable: Any] = ["account_id": "account-1", "message_id": "message-1"]
    intake.recordOpen(identifier: "request-1", userInfo: first)
    #expect(intake.takePendingOpen() == ["accountId": "account-1", "messageId": "message-1"])
    #expect(intake.takePendingOpen() == nil)
    var signals = 0
    intake.onPendingOpen = { signals += 1 }
    intake.recordOpen(identifier: "request-1", userInfo: first)
    #expect(signals == 0)
    #expect(intake.takePendingOpen() == nil)
    intake.recordOpen(identifier: "request-2", userInfo: ["pebble": ["account_id": "account-1"]])
    #expect(signals == 1)
    #expect(intake.takePendingOpen() == ["accountId": "account-1"])
    intake.recordOpen(identifier: "request-2", userInfo: first)
    #expect(signals == 1)
    #expect(intake.takePendingOpen() == nil)
    intake.recordOpen(identifier: "request-3", userInfo: ["account_id": "account-2", "message_id": "message-2"])
    #expect(signals == 2)
    #expect(intake.takePendingOpen() == ["accountId": "account-2", "messageId": "message-2"])
    #expect(intake.takePendingOpen() == nil)
  }

  @Test func attachmentOpenPolicyRejectsProgramsWebContentAndPaths() {
    for name in ["report.PDF", "项目.txt", "photo.heic", "data.json"] {
      #expect(AttachmentDocumentExport.canOpenAttachmentFilename(name))
    }
    for name in ["", "pdf", ".pdf", "../a.pdf", "a/b.pdf", "a\\b.pdf", "bad\n.pdf",
      "run.command", "run.sh", "app.apk", "app.exe", "run.desktop", "page.html", "image.svg", "archive.zip", "report.pdf.exe"] {
      #expect(!AttachmentDocumentExport.canOpenAttachmentFilename(name))
    }
  }

  @Test func mailNotificationContainsOnlyALocalizedCount() {
    for count in [1, 3, Int(UInt32.max)] {
      for chinese in [false, true] {
        let request = MailNotifications.request(count: count, chinese: chinese, identifier: "fixture")!
        #expect(request.identifier == "fixture")
        #expect(request.trigger == nil)
        #expect(request.content.userInfo.isEmpty)
        #expect(request.content.sound == nil)
        #expect(request.content.badge == nil)
        #expect(request.content.body == (chinese ? "收到 \(count) 封新邮件。" : "\(count) new message\(count == 1 ? "" : "s")."))
      }
    }
    for count in [-1, 0, Int(UInt32.max) + 1] {
      #expect(MailNotifications.request(count: count, chinese: false, identifier: "fixture") == nil)
    }
  }

  @Test func testNotificationHasNoMessageMetadataOrBadge() {
    for chinese in [false, true] {
      let request = MailNotifications.testRequest(chinese: chinese, identifier: "fixture.test")
      #expect(request.identifier == "fixture.test")
      #expect(request.trigger == nil)
      #expect(request.content.title == (chinese ? "Pebble · 测试通知" : "Pebble · Test notification"))
      #expect(request.content.body == (chinese ? "这是一条本地通知测试。" : "This is a local notification test."))
      #expect(request.content.badge == nil)
      #expect(request.content.sound == nil)
      #expect(request.content.userInfo.isEmpty)
      #expect(request.content.attachments.isEmpty)
      #expect(request.content.threadIdentifier.isEmpty)
    }
  }

  @Test func notificationPermissionNamesAreStable() {
    #expect(MailNotifications.statusName(.notDetermined) == "notDetermined")
    #expect(MailNotifications.statusName(.denied) == "denied")
    #expect(MailNotifications.statusName(.authorized) == "authorized")
    #expect(MailNotifications.statusName(.provisional) == "provisional")
    #expect(MailNotifications.statusName(.ephemeral) == "ephemeral")
  }


  @MainActor @Test func attachmentStagingIsProtectedAndCancellationCleansUpOnce() throws {
    var outcomes = [Any?]()
    let export = AttachmentDocumentExport { outcomes.append($0) }
    let data = Data("Synthetic attachment".utf8)
    let file = try export.prepareFile(filename: "fixture.txt", data: data)
    let directory = file.deletingLastPathComponent()
    #expect(try Data(contentsOf: file) == data)
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    #if targetEnvironment(simulator)
    // Simulators may omit Data Protection metadata; devices must report complete protection.
    if let protection = attributes[.protectionKey] as? String {
      #expect(protection == FileProtectionType.complete.rawValue)
    }
    #else
    #expect(attributes[.protectionKey] as? String == FileProtectionType.complete.rawValue)
    #endif
    #expect(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
    let controller = UIPresentationController(presentedViewController: UIViewController(), presenting: nil)
    export.presentationControllerDidDismiss(controller)
    export.presentationControllerDidDismiss(controller)
    #expect(outcomes.count == 1)
    #expect(outcomes.first! as? Bool == false)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @MainActor @Test func unfinishedAttachmentStagingIsRemovedOnRelease() throws {
    var export: AttachmentDocumentExport? = AttachmentDocumentExport { _ in }
    let file = try export!.prepareFile(filename: "fixture.txt", data: Data())
    export = nil
    #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
  }

}
