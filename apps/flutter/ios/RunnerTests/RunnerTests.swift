import Flutter
import Testing
import UserNotifications
import UIKit
@testable import Runner

struct RunnerTests {

  @MainActor @Test func betaPendingFlowIsBoundToLibraryAccountAndExpiry() throws {
    let base=FileManager.default.temporaryDirectory.appendingPathComponent("pending-" + UUID().uuidString)
    let a=base.appendingPathComponent("a"), b=base.appendingPathComponent("b")
    let label=String(repeating:"a",count:64), other=String(repeating:"b",count:64)
    let flow=String(repeating:"f",count:43), start=1000.0
    for lib in [a,b] {
      try FileManager.default.createDirectory(at:lib.appendingPathComponent("db"),withIntermediateDirectories:true)
      try Data().write(to:lib.appendingPathComponent("db/pebble.db"))
      try Data(UUID().uuidString.utf8).write(to:lib.appendingPathComponent("profile-id"))
    }
    defer {
      GmailBetaPendingFlow.clear(a,label,now:start)
      try? FileManager.default.removeItem(at:base)
    }
    #expect(GmailBetaPendingFlow.save(a,label,flow,now:start))
    #expect(GmailBetaPendingFlow.load(a,label,now:start+3)==flow)
    #expect(GmailBetaPendingFlow.load(a,other,now:start+3)==nil)
    #expect(GmailBetaPendingFlow.load(b,label,now:start+3)==nil)
    #expect(GmailBetaPendingFlow.load(a,label,now:start+540)==nil)
    #expect(!GmailBetaPendingFlow.save(a,label,"https://example.invalid",now:start))
    #expect(!GmailBetaPendingFlow.save(a,label,"12345678",now:start))
    #expect(GmailBetaPendingFlow.save(a,label,flow,now:start))
    GmailBetaPendingFlow.clear(a,label,now:start+1)
    #expect(GmailBetaPendingFlow.load(a,label,now:start+1)==nil)
  }

  @MainActor @Test func editingConsentUsesDeviceKeychainAndExactSyntheticLibrary() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("pebble-consent-" + UUID().uuidString)
    let first = base.appendingPathComponent("one")
    let other = base.appendingPathComponent("other")
    let identity = Data(UUID().uuidString.utf8)
    for root in [first,other] {
      try fm.createDirectory(at:root.appendingPathComponent("db"),withIntermediateDirectories:true)
      try Data().write(to:root.appendingPathComponent("db/pebble.db"))
      try identity.write(to:root.appendingPathComponent("profile-id"))
    }
    defer {
      _ = RememberedProfileEditing.forget(first)
      _ = RememberedProfileEditing.forget(other)
      try? fm.removeItem(at:base)
    }
    #expect(!RememberedProfileEditing.allowed(first))
    #expect(RememberedProfileEditing.remember(first))
    #expect(RememberedProfileEditing.allowed(first))
    #expect(!RememberedProfileEditing.allowed(other))
    try Data(UUID().uuidString.utf8).write(to:first.appendingPathComponent("profile-id"))
    #expect(!RememberedProfileEditing.allowed(first))
    try identity.write(to:first.appendingPathComponent("profile-id"))
    #expect(RememberedProfileEditing.forget(first))
    #expect(!RememberedProfileEditing.allowed(first))
  }

  @Test func gmailForegroundGrantIsBoundToIdentityAndRefreshesOnlyThatMailbox() async throws {
    let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("db"),withIntermediateDirectories:true)
    defer {try? FileManager.default.removeItem(at:root)}
    try Data("test-profile".utf8).write(to:root.appendingPathComponent("profile-id"))
    let dbUrl=root.appendingPathComponent("db/pebble.db")
    try Data().write(to:dbUrl)
    let db=try SqliteDb(path:dbUrl.path)
    try db.exec("CREATE TABLE accounts(id TEXT PRIMARY KEY,email TEXT,oauth_subject TEXT,created_at INTEGER,provider TEXT,auth_data BLOB)")
    let hex=String(repeating:"1f",count:32), prefix="1234-synthetic"
    let key=try PebbleCrypto.fromKeyHex(hex)
    let auth:[String:Any]=["access_token":"expired-test-only","refresh_token":"test-only","oauth_client_id":prefix+".apps.googleusercontent.com","expires_at":1]
    let raw=try JSONSerialization.data(withJSONObject:auth)
    for id in ["a","b"] {
      let encrypted=try PebbleCrypto.encryptFor(key:key,purpose:"accounts.auth_data",recordId:id,data:raw)
      try db.run("INSERT INTO accounts VALUES(?,?,?,?,?,?)",[id,id+"@example.invalid","sub-"+id,1,"gmail",encrypted])
    }
    let name="pebble.foreground.tests."+UUID().uuidString
    let prefs=UserDefaults(suiteName:name)!
    defer {prefs.removePersistentDomain(forName:name)}
    var posted=0, fetched=0, keyReads=0
    let service=GmailForeground(defaults:prefs,transport:{ request in
      switch (request.url?.host,request.httpMethod) {
      case ("oauth2.googleapis.com","POST"):
        posted+=1
        #expect(request.url?.path=="/token")
        return (try JSONSerialization.data(withJSONObject:["access_token":"new-fake-token","refresh_token":"new-fake-rt","expires_in":3600]),200)
      case ("www.googleapis.com","GET"):
        fetched+=1
        #expect(request.value(forHTTPHeaderField:"Authorization")=="Bearer new-fake-token")
        return (Data("{}".utf8),200)
      default: throw GmailForeground.Failure.invalid
      }
    },readKey:{keyReads+=1;return hex},clientPrefix:{prefix})
    let url="https://www.googleapis.com/gmail/v1/users/me/history?startHistoryId=42"
    for bad in ["http://www.googleapis.com/gmail/v1/users/me/messages","https://other.invalid/gmail/v1/users/me/messages","https://www.googleapis.com/gmail/v1/users/me/messages/1/trash","https://www.googleapis.com/gmail/v1/users/me/drafts/1","https://www.googleapis.com/gmail/v1/users/me/messages?a=b"] {
      #expect(GmailForeground.gmailReadURL(bad)==nil)
    }
    #expect(try !service.mode(root,"a"))
    do {_ = try await service.get(root,"a","",url); Issue.record("Missing grant was accepted")} catch {}
    #expect(keyReads==0 && fetched==0 && posted==0)
    _=try service.choose(root,"a","always")
    #expect(try service.mode(root,"a")); #expect(try !service.mode(root,"b"))
    #expect(try await service.get(root,"a","",url).1==200)
    #expect(try await service.get(root,"a","",url).1==200)
    #expect(posted==1 && fetched==2)
    let blob=try #require(try db.query("SELECT auth_data FROM accounts WHERE id='a'",[]).first?.first as? Data)
    #expect(blob != raw)
    let saved=try JSONSerialization.jsonObject(with:PebbleCrypto.decryptFor(key:key,purpose:"accounts.auth_data",recordId:"a",data:blob)) as? [String:Any]
    #expect(saved?["refresh_token"] as? String=="new-fake-rt")
    _=try service.choose(root,"a","off")
    let once=try service.choose(root,"a","once")
    #expect(try !service.mode(root,"a"));#expect(try await service.get(root,"a",once,url).1==200)
    service.finish(root,"a",once)
    do {_ = try await service.get(root,"a",once,url); Issue.record("Expired ticket accepted")} catch {}
    _=try service.choose(root,"a","always")
    let wrongClient=GmailForeground(defaults:prefs,transport:{_ in fatalError("Must not contact other client")},readKey:{hex},clientPrefix:{"1234-wrong"})
    do { _=try await wrongClient.get(root,"a","",url); Issue.record("Other OAuth client accepted") }
    catch GmailForeground.Failure.reconnect { }
    service.lockProfile(root)
    #expect(try !service.mode(root,"a"))
    _=try service.choose(root,"a","always")
    try db.run("UPDATE accounts SET oauth_subject='other' WHERE id='a'",[])
    #expect(try !service.mode(root,"a"))
  }


  @MainActor @Test func nativeGoogleRouteMatchesOnlyThePublicClientAndExactRedirect() throws {
    let prefix = "1234-synthetic"
    let callback = "com.googleusercontent.apps.\(prefix):/oauthredirect"
    func auth(_ id: String, _ redirect: String, extra: [URLQueryItem] = []) -> URL {
      var parts = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
      parts.queryItems = [URLQueryItem(name:"client_id",value:id), URLQueryItem(name:"redirect_uri",value:redirect)] + extra
      return parts.url!
    }
    let id = "\(prefix).apps.googleusercontent.com"
    #expect(OAuthBrowserSession.expectedRedirect(for: auth(id,callback), prefix:prefix)?.absoluteString == callback)
    #expect(OAuthBrowserSession.expectedRedirect(for: auth("desktop",callback), prefix:prefix) == nil)
    #expect(OAuthBrowserSession.expectedRedirect(for: auth(id,"com.vitta.pebble://oauth/callback"), prefix:prefix) == nil)
    #expect(OAuthBrowserSession.expectedRedirect(for: auth(id,callback,extra:[URLQueryItem(name:"redirect_uri",value:callback)]), prefix:prefix) == nil)
    #expect(OAuthBrowserSession.expectedRedirect(for: auth(id,callback), prefix:"unconfigured") == nil)
  }

  @MainActor @Test func existingTauriProfileIsUsedWhenAppGroupDatabaseIsAbsent() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("pebble-profile-path-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let appGroup = root.appendingPathComponent("group", isDirectory: true)
    let legacyTauri = root.appendingPathComponent(
      "Library/Application Support/com.qingj01.pebble", isDirectory: true)
    let database = legacyTauri.appendingPathComponent("db/pebble.db")
    try FileManager.default.createDirectory(
      at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("fixture".utf8).write(to: database)

    #expect(AppDelegate.resolveProfileDirectory(
      appGroupDirectory: appGroup, legacyTauriDirectory: legacyTauri) == legacyTauri)
  }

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
