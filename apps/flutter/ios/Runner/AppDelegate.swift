import Flutter
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import AuthenticationServices
import Network
import BackgroundTasks

private let pebbleMaintenanceTaskIdentifier = "com.vitta.pebble.maintenance"
private let pebbleAPNsTokenDefaultsKey = "pebble.apnsToken"

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, FlutterSceneLifeCycleDelegate {
  private var attachmentExport: AttachmentDocumentExport?
  private var attachmentImport: ComposeDocumentImport?
  private var mailNotifications: MailNotifications?
  private var oauthBrowser: OAuthBrowserSession?
  private var pendingPushToken: FlutterResult?
  private var pushTokenRequest = 0
  private var networkAvailability: NetworkAvailability?
  private var editingAuthorized = false
  private var editingHandoffTask: UIBackgroundTaskIdentifier = .invalid
  private var maintenanceChannel: FlutterMethodChannel?
  private var pendingMaintenanceTask: BGAppRefreshTask?
  let pushIntake = PushNotificationIntake()

  override func application(_ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
    let token = deviceToken.map { String(format: "%02x", $0) }.joined()
    // Kept so a background maintenance pass can renew the relay
    // registration after APNs rotates the token while the app is away.
    UserDefaults.standard.set(token, forKey: pebbleAPNsTokenDefaultsKey)
    pendingPushToken?(["platform": "ios", "pushToken": token,
      "bundleId": Bundle.main.bundleIdentifier ?? "com.vitta.pebble"])
    pendingPushToken = nil
  }

  override func application(_ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error) {
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
    pendingPushToken?(FlutterError(code: "push_unavailable", message: "Device registration is unavailable", details: nil))
    pendingPushToken = nil
  }

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    BGTaskScheduler.shared.register(
      forTaskWithIdentifier: pebbleMaintenanceTaskIdentifier, using: nil
    ) { [weak self] task in
      guard let self, let refresh = task as? BGAppRefreshTask else {
        task.setTaskCompleted(success: false)
        return
      }
      self.handleMaintenanceTask(refresh)
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func handleMaintenanceTask(_ task: BGAppRefreshTask) {
    scheduleMaintenanceTask()
    // Refresh the APNs token opportunistically; the delegate callback
    // stores it for the next pass, this pass uses the last stored token.
    UIApplication.shared.registerForRemoteNotifications()
    pendingMaintenanceTask = task
    task.expirationHandler = { [weak self] in
      self?.completeMaintenanceTask(success: false)
    }
    servicePendingMaintenanceTask()
  }

  private func scheduleMaintenanceTask() {
    let request = BGAppRefreshTaskRequest(identifier: pebbleMaintenanceTaskIdentifier)
    request.earliestBeginDate = Date(timeIntervalSinceNow: 6 * 60 * 60)
    try? BGTaskScheduler.shared.submit(request)
  }

  private func cancelMaintenanceTask() {
    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: pebbleMaintenanceTaskIdentifier)
  }

  private func servicePendingMaintenanceTask() {
    guard pendingMaintenanceTask != nil, let channel = maintenanceChannel else { return }
    let token = UserDefaults.standard.string(forKey: pebbleAPNsTokenDefaultsKey)
    channel.invokeMethod("runMaintenance", arguments: token.map { ["pushToken": $0] }) { [weak self] reply in
      let values = reply as? [String: Any]
      let failed = values?["failed"] as? Bool ?? true
      if !failed, let woken = values?["snoozesWoken"] as? Int, woken > 0 {
        self?.notifySnoozesWoken(woken)
      }
      self?.completeMaintenanceTask(success: !failed)
    }
  }

  /// Tells the user mail returned while the app was away. The notice
  /// carries only a count: no sender, subject or body ever leaves the
  /// profile, matching the push notification privacy boundary.
  private func notifySnoozesWoken(_ count: Int) {
    let content = UNMutableNotificationContent()
    content.title = "Pebble"
    content.body = count == 1
      ? "A snoozed message has returned to your inbox."
      : "\(count) snoozed messages have returned to your inbox."
    content.sound = .default
    let request = UNNotificationRequest(
      identifier: "pebble.snooze-wake.\(UUID().uuidString)", content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request)
  }

  private func completeMaintenanceTask(success: Bool) {
    guard let task = pendingMaintenanceTask else { return }
    pendingMaintenanceTask = nil
    task.setTaskCompleted(success: success)
  }

  override func applicationDidEnterBackground(_ application: UIApplication) {
    beginEditingHandoff(application)
    super.applicationDidEnterBackground(application)
  }

  func sceneDidEnterBackground(_ scene: UIScene) {
    beginEditingHandoff(UIApplication.shared)
  }

  func sceneWillEnterForeground(_ scene: UIScene) {
    finishEditingHandoff()
  }

  private func beginEditingHandoff(_ application: UIApplication) {
    guard editingAuthorized, editingHandoffTask == .invalid else { return }
    editingHandoffTask = application.beginBackgroundTask(withName: "Save draft and pause editing") { [weak self] in
      self?.finishEditingHandoff()
    }
  }

  override func applicationWillEnterForeground(_ application: UIApplication) {
    super.applicationWillEnterForeground(application)
    finishEditingHandoff()
  }

  private func finishEditingHandoff() {
    guard editingHandoffTask != .invalid else { return }
    let task = editingHandoffTask
    editingHandoffTask = .invalid
    UIApplication.shared.endBackgroundTask(task)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PebbleMailto") {
      MailtoIntake.register(with: registrar)
    }
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PebbleProfile") else {
      return
    }
    registrar.addSceneDelegate(self)
    networkAvailability = NetworkAvailability()
    FlutterEventChannel(name: "com.vitta.pebble/network", binaryMessenger: registrar.messenger())
      .setStreamHandler(networkAvailability)
    FlutterEventChannel(name: "com.vitta.pebble/provider-push", binaryMessenger: registrar.messenger())
      .setStreamHandler(pushIntake)
    mailNotifications = MailNotifications(channel: FlutterMethodChannel(
      name: "com.vitta.pebble/mail-notifications", binaryMessenger: registrar.messenger()))
    mailNotifications?.onForegroundRemoteNotification = { [weak self] info in
      self?.pushIntake.receiveForeground(info)
    }
    mailNotifications?.onNotificationResponse = { [weak self] response in
      self?.pushIntake.receiveResponse(response)
    }
    let pushChannel = FlutterMethodChannel(
      name: "com.vitta.pebble/push", binaryMessenger: registrar.messenger())
    pushIntake.onPendingOpen = { pushChannel.invokeMethod("pendingPushOpen", arguments: nil) }
    pushChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      if call.method == "takePendingPushOpen" {
        result(self.pushIntake.takePendingOpen())
        return
      }
      if call.method == "needsTokenCleanup" {
        result(UIApplication.shared.isRegisteredForRemoteNotifications)
        return
      }
      if call.method == "unregisterToken" {
        guard self.pendingPushToken == nil else { result(false); return }
        self.pushTokenRequest += 1
        UIApplication.shared.unregisterForRemoteNotifications()
        result(true)
        return
      }
      guard call.method == "requestToken" else { result(FlutterMethodNotImplemented); return }
      guard self.pendingPushToken == nil else {
        result(FlutterError(code: "push_busy", message: "Device registration is already running", details: nil))
        return
      }
      self.pendingPushToken = result
      self.pushTokenRequest += 1
      let request = self.pushTokenRequest
      UIApplication.shared.registerForRemoteNotifications()
      DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
        guard let self, self.pushTokenRequest == request, let pending = self.pendingPushToken else { return }
        self.pendingPushToken = nil
        pending(FlutterError(code: "push_timeout", message: "Device registration timed out", details: nil))
      }
    }
    let maintenanceChannel = FlutterMethodChannel(
      name: "com.vitta.pebble/maintenance", binaryMessenger: registrar.messenger())
    maintenanceChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      guard call.method == "setScheduled" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let arguments = call.arguments as? [String: Any]
      guard let scheduled = arguments?["scheduled"] as? Bool else {
        result(FlutterError(code: "maintenance_unavailable",
          message: "Maintenance scheduling is unavailable", details: nil))
        return
      }
      if scheduled {
        self.scheduleMaintenanceTask()
      } else {
        self.cancelMaintenanceTask()
      }
      result(nil)
    }
    self.maintenanceChannel = maintenanceChannel
    servicePendingMaintenanceTask()
    oauthBrowser = OAuthBrowserSession()
    let oauthChannel = FlutterMethodChannel(
      name: "com.vitta.pebble/oauth", binaryMessenger: registrar.messenger())
    oauthChannel.setMethodCallHandler { [weak self] call, result in
      guard let browser = self?.oauthBrowser else {
        result(FlutterError(code: "oauth_unavailable", message: "Authorization is unavailable", details: nil))
        return
      }
      if call.method == "cancel" {
        let args = call.arguments as? [String: Any]
        browser.cancel(requestID: args?["requestId"] as? String)
        result(nil)
      } else if call.method == "authorize" {
        browser.authorize(arguments: call.arguments, anchor: registrar.viewController?.viewIfLoaded?.window, result: result)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    let channel = FlutterMethodChannel(
      name: "com.vitta.pebble/profile", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "authorizeProfileEditing" {
        do {
          guard let args = call.arguments as? [String: Any],
            let profile = args["profileDirectory"] as? String,
            let native = PebbleMobileShared.appGroupDataDir(),
            URL(fileURLWithPath: profile).resolvingSymlinksInPath() == native.resolvingSymlinksInPath() else {
            throw CocoaError(.fileReadNoPermission)
          }
          let key = try PebbleMobileShared.getOrCreateDekHex()
          guard setenv("PEBBLE_MOBILE_DEK_HEX", key, 1) == 0 else { throw CocoaError(.fileWriteUnknown) }
          self?.editingAuthorized = true
          result(true)
        } catch {
          result(FlutterError(code: "key_unavailable", message: "Secure profile access is unavailable", details: nil))
        }
        return
      }
      if call.method == "releaseProfileEditing" {
        self?.editingAuthorized = false
        self?.finishEditingHandoff()
        result(nil)
        return
      }
      if call.method == "finishProfileEditingHandoff" {
        self?.finishEditingHandoff()
        result(nil)
        return
      }
      if call.method == "setUnreadCount", let count = call.arguments as? Int, count >= 0 {
        UNUserNotificationCenter.current().setBadgeCount(count) { _ in
          DispatchQueue.main.async { result(nil) }
        }
        return
      }
      if call.method == "getMasterDekHex" {
        do {
          result(try PebbleMobileShared.getOrCreateDekHex())
        } catch {
          result(FlutterError(code: "key_unavailable", message: "Secure profile access is unavailable", details: nil))
        }
        return
      }
      guard call.method == "getProfileDirectory" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let directory = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: "group.com.vitta.pebble") else {
        result(FlutterError(code: "profile_unavailable", message: "Shared profile is unavailable", details: nil))
        return
      }
      result(directory.path)
    }

    let attachmentChannel = FlutterMethodChannel(
      name: "com.vitta.pebble/attachments", binaryMessenger: registrar.messenger())
    attachmentChannel.setMethodCallHandler { [weak self] call, result in
      if call.method == "pickComposeAttachment" {
        guard let self, self.attachmentImport == nil, self.attachmentExport == nil,
          let presenter = registrar.viewController, presenter.presentedViewController == nil else {
          result(FlutterError(code: "attachment_busy", message: "Finish the current file action first", details: nil))
          return
        }
        let picker = ComposeDocumentImport { [weak self] outcome in
          self?.attachmentImport = nil
          result(outcome)
        }
        self.attachmentImport = picker
        picker.present(from: presenter)
        return
      }
      guard call.method == "saveAttachment" || call.method == "shareAttachment" || call.method == "openCalendarInvitation" || call.method == "openAttachment" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let self, self.attachmentExport == nil, self.attachmentImport == nil,
        let presenter = registrar.viewController,
        presenter.presentedViewController == nil,
        let args = call.arguments as? [String: Any],
        let filename = args["filename"] as? String,
        !filename.isEmpty, !filename.hasPrefix("."),
        !filename.contains("/"), !filename.contains("\\"),
        !filename.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
        let bytes = args["bytes"] as? FlutterStandardTypedData,
        bytes.data.count <= 25 * 1024 * 1024
      else {
        result(FlutterError(code: "attachment_unavailable", message: "Attachment could not be saved", details: nil))
        return
      }
      if call.method == "openAttachment", !AttachmentDocumentExport.canOpenAttachmentFilename(filename) {
        result(FlutterError(code: "attachment_unavailable", message: "Attachment could not be opened", details: nil))
        return
      }
      let export = AttachmentDocumentExport { [weak self] outcome in
        self?.attachmentExport = nil
        result(outcome)
      }
      self.attachmentExport = export
      if call.method == "openCalendarInvitation" {
        guard filename == "invitation.ics", !bytes.data.isEmpty, bytes.data.count <= 2 * 1024 * 1024 else {
          self.attachmentExport = nil
          result(FlutterError(code: "calendar_unavailable", message: "Calendar invitation is unavailable", details: nil))
          return
        }
        export.presentCalendar(data: bytes.data, from: presenter)
      } else if call.method == "openAttachment" {
        export.presentOpen(filename: filename, data: bytes.data, from: presenter)
      } else {
        export.present(filename: filename, data: bytes.data, from: presenter,
          sharing: call.method == "shareAttachment")
      }
    }
  }
}

final class PushNotificationIntake: NSObject, FlutterStreamHandler {
  private var events: FlutterEventSink?
  private var pendingOpen: [String: String]?
  private var lastOpenIdentifier: String?
  var onPendingOpen: (() -> Void)?

  static func validID(_ value: Any?) -> String? {
    guard let value = value as? String,
      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      value.utf16.count <= 512,
      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
      return nil
    }
    return value
  }

  static func accountID(_ userInfo: [AnyHashable: Any]) -> String? {
    guard let pebble = userInfo["pebble"] as? [String: Any] else { return nil }
    return validID(pebble["account_id"])
  }

  static func openRoute(_ userInfo: [AnyHashable: Any]) -> [String: String]? {
    if userInfo["message_id"] == nil {
      guard let account = accountID(userInfo) else { return nil }
      if userInfo["account_id"] != nil, validID(userInfo["account_id"]) != account { return nil }
      return ["accountId": account]
    }
    guard let account = validID(userInfo["account_id"]),
      let message = validID(userInfo["message_id"]) else { return nil }
    if userInfo["pebble"] != nil, accountID(userInfo) != account { return nil }
    return ["accountId": account, "messageId": message]
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    self.events = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    events = nil
    return nil
  }

  func receiveForeground(_ userInfo: [AnyHashable: Any]) {
    guard let account = Self.accountID(userInfo) else { return }
    events?(account)
  }

  func receiveResponse(_ response: UNNotificationResponse) {
    let request = response.notification.request
    guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
      request.trigger is UNPushNotificationTrigger else { return }
    recordOpen(identifier: request.identifier, userInfo: request.content.userInfo)
  }

  func recordOpen(identifier: String, userInfo: [AnyHashable: Any]) {
    guard identifier != lastOpenIdentifier, let route = Self.openRoute(userInfo) else { return }
    lastOpenIdentifier = identifier
    pendingOpen = route
    onPendingOpen?()
  }

  func takePendingOpen() -> [String: String]? {
    defer { pendingOpen = nil }
    return pendingOpen
  }
}

final class MailtoIntake: NSObject, FlutterPlugin, FlutterSceneLifeCycleDelegate {
  private let channel: FlutterMethodChannel
  private var pending: [String] = []

  private init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "com.vitta.pebble/mailto", binaryMessenger: registrar.messenger())
    let intake = MailtoIntake(channel: channel)
    registrar.addMethodCallDelegate(intake, channel: channel)
    registrar.addApplicationDelegate(intake)
    registrar.addSceneDelegate(intake)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "takePendingMailtoUrls" else {
      result(FlutterMethodNotImplemented)
      return
    }
    let values = pending
    pending.removeAll()
    result(values)
  }

  private func receive(_ urls: [URL]) -> Bool {
    var handled = false
    for url in urls.prefix(16) where url.scheme?.lowercased() == "mailto" {
      handled = true
      let value = url.absoluteString
      if value.utf8.count <= 64 * 1024, pending.count < 16, !pending.contains(value) {
        pending.append(value)
      }
    }
    if handled { channel.invokeMethod("pendingMailto", arguments: nil) }
    return handled
  }

  func application(_ application: UIApplication, open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
    return receive([url])
  }

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions?) -> Bool {
    return receive(connectionOptions?.urlContexts.map(\.url) ?? [])
  }

  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) -> Bool {
    return receive(URLContexts.map(\.url))
  }
}

final class OAuthBrowserSession: NSObject, ASWebAuthenticationPresentationContextProviding {
  private var session: ASWebAuthenticationSession?
  private var pendingResult: FlutterResult?
  private var requestID: String?
  private var anchor: UIWindow?

  func authorize(arguments: Any?, anchor: UIWindow?, result: @escaping FlutterResult) {
    guard pendingResult == nil, let args = arguments as? [String: Any],
      let requestID = args["requestId"] as? String, !requestID.isEmpty,
      let value = args["authorizationUrl"] as? String, let url = URL(string: value),
      url.scheme == "https", url.user == nil, url.password == nil, url.fragment == nil,
      ["accounts.google.com", "login.microsoftonline.com"].contains(url.host ?? ""),
      args["redirectUri"] as? String == "com.vitta.pebble://oauth/callback", let anchor else {
      result(FlutterError(code: "oauth_unavailable", message: "Authorization is unavailable", details: nil))
      return
    }
    self.anchor = anchor
    self.requestID = requestID
    pendingResult = result
    let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "com.vitta.pebble") { [weak self] callback, _ in
      DispatchQueue.main.async {
        guard let self, self.requestID == requestID else { return }
        if let callback, callback.scheme == "com.vitta.pebble", callback.host == "oauth", callback.path == "/callback" {
          self.finish(callback.absoluteString)
        } else {
          self.finish(nil)
        }
      }
    }
    self.session = session
    session.presentationContextProvider = self
    if !session.start() { finish(nil) }
  }

  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    return anchor ?? ASPresentationAnchor()
  }

  func cancel(requestID: String?) {
    guard let requestID, self.requestID == requestID else { return }
    let session = self.session
    finish(nil)
    session?.cancel()
  }

  private func finish(_ callback: String?) {
    let result = pendingResult
    pendingResult = nil
    session = nil
    requestID = nil
    anchor = nil
    if let callback { result?(callback) }
    else { result?(FlutterError(code: "oauth_cancelled", message: "Authorization did not finish", details: nil)) }
  }
}

final class AttachmentDocumentExport: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate, UIDocumentInteractionControllerDelegate {
  private var result: FlutterResult?
  private var directory: URL?
  private var documentInteraction: UIDocumentInteractionController?
  private var documentSent = false

  init(result: @escaping FlutterResult) {
    self.result = result
  }

  func present(filename: String, data: Data, from presenter: UIViewController, sharing: Bool) {
    do {
      let file = try prepareFile(filename: filename, data: data)
      if sharing {
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        sheet.completionWithItemsHandler = { [weak self] _, completed, _, error in
          self?.finish(error == nil ? completed : FlutterError(
            code: "attachment_unavailable", message: "Attachment could not be shared", details: nil))
        }
        if let popover = sheet.popoverPresentationController {
          popover.sourceView = presenter.view
          popover.sourceRect = CGRect(x: presenter.view.bounds.midX,
            y: presenter.view.bounds.maxY - presenter.view.safeAreaInsets.bottom - 1, width: 1, height: 1)
          popover.permittedArrowDirections = .down
        }
        presenter.present(sheet, animated: true)
        sheet.presentationController?.delegate = self
      } else {
        let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
        picker.delegate = self
        presenter.present(picker, animated: true)
        picker.presentationController?.delegate = self
      }
    } catch {
      finish(FlutterError(code: "attachment_unavailable", message: "Attachment could not be exported", details: nil))
    }
  }

  static func canOpenAttachmentFilename(_ filename: String) -> Bool {
    return !filename.hasPrefix(".") && !filename.contains("/") && !filename.contains("\\") &&
      !filename.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
      ["pdf", "txt", "md", "csv", "json", "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp"]
        .contains((filename as NSString).pathExtension.lowercased())
  }

  func presentCalendar(data: Data, from presenter: UIViewController) {
    presentOpen(filename: "invitation.ics", data: data, from: presenter, calendar: true)
  }

  func presentOpen(filename: String, data: Data, from presenter: UIViewController, calendar: Bool = false) {
    let failure = FlutterError(code: calendar ? "calendar_unavailable" : "attachment_unavailable",
      message: calendar ? "No calendar application accepted the invitation" : "Attachment could not be opened", details: nil)
    guard (calendar ? filename == "invitation.ics" : Self.canOpenAttachmentFilename(filename)),
      (!calendar || !data.isEmpty), data.count <= (calendar ? 2 : 25) * 1024 * 1024 else {
      finish(failure)
      return
    }
    do {
      let file = try prepareFile(filename: filename, data: data)
      let interaction = UIDocumentInteractionController(url: file)
      interaction.uti = calendar ? "com.apple.ical.ics" : UTType(filenameExtension: file.pathExtension)?.identifier
      interaction.delegate = self
      documentInteraction = interaction
      let rect = CGRect(x: presenter.view.bounds.midX,
        y: presenter.view.bounds.maxY - presenter.view.safeAreaInsets.bottom - 1, width: 1, height: 1)
      if !interaction.presentOpenInMenu(from: rect, in: presenter.view, animated: true) {
        finish(failure)
      }
    } catch {
      finish(failure)
    }
  }

  func documentInteractionController(_ controller: UIDocumentInteractionController,
      willBeginSendingToApplication application: String?) {
    documentSent = true
  }

  func documentInteractionController(_ controller: UIDocumentInteractionController,
      didEndSendingToApplication application: String?) {
    finish(true)
  }

  func documentInteractionControllerDidDismissOpenInMenu(_ controller: UIDocumentInteractionController) {
    if !documentSent { finish(false) }
  }

  func prepareFile(filename: String, data: Data) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("pebble-export-\(UUID().uuidString)", isDirectory: true)
    self.directory = directory
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
    let file = directory.appendingPathComponent(filename)
    try data.write(to: file, options: [.atomic, .completeFileProtection])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    return file
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    finish(!urls.isEmpty)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finish(false)
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finish(false)
  }

  private func finish(_ outcome: Any) {
    guard let result else { return }
    self.result = nil
    if let directory { try? FileManager.default.removeItem(at: directory) }
    self.directory = nil
    result(outcome)
  }

  deinit {
    if let directory { try? FileManager.default.removeItem(at: directory) }
  }
}

final class ComposeDocumentImport: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
  private var completion: FlutterResult?
  init(_ completion: @escaping FlutterResult) { self.completion = completion }

  func present(from presenter: UIViewController) {
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: false)
    picker.allowsMultipleSelection = false
    picker.delegate = self
    presenter.present(picker, animated: true)
    picker.presentationController?.delegate = self
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let url = urls.first else { finish(nil); return }
    DispatchQueue.global(qos: .userInitiated).async {
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      let outcome: Any
      do {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: 25 * 1024 * 1024 + 1) ?? Data()
        guard bytes.count <= 25 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        outcome = ["filename": url.lastPathComponent, "bytes": FlutterStandardTypedData(bytes: bytes)]
      } catch {
        outcome = FlutterError(code: "attachment_unavailable", message: "Choose a readable file up to 25 MiB", details: nil)
      }
      DispatchQueue.main.async { self.finish(outcome) }
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { finish(nil) }
  private func finish(_ outcome: Any?) {
    guard let completion else { return }
    self.completion = nil
    completion(outcome)
  }
}


private final class NetworkAvailability: NSObject, FlutterStreamHandler {
  private var monitor: NWPathMonitor?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    monitor?.cancel()
    let current = NWPathMonitor()
    monitor = current
    current.pathUpdateHandler = { [weak self, weak current] path in
      let available = path.status == .satisfied
      DispatchQueue.main.async {
        guard let self, let current, self.monitor === current else { return }
        events(available)
      }
    }
    current.start(queue: DispatchQueue(label: "com.vitta.pebble.network"))
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    monitor?.cancel()
    monitor = nil
    return nil
  }

  deinit { monitor?.cancel() }
}
