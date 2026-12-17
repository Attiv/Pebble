import Flutter
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import AuthenticationServices
import Network
import BackgroundTasks
import CryptoKit
import Security

private let pebbleMaintenanceTaskIdentifier = "com.vitta.pebble.maintenance"
private let pebbleAPNsTokenDefaultsKey = "pebble.apnsToken"

/// A remembered decision is scoped to a single existing library and never
/// migrates with a backup, reinstall on another device, or a replaced library.
enum RememberedProfileEditing {
  private static let service = "com.vitta.pebble.local-profile-edit.v1"
  private static let marker = Data([1])
  static func identity(_ root: URL) -> String? {
    let canonical = root.resolvingSymlinksInPath()
    let db = canonical.appendingPathComponent("db/pebble.db")
    let file = canonical.appendingPathComponent("profile-id")
    let fm = FileManager.default
    guard db.resolvingSymlinksInPath().path == db.path,
      let meta = try? fm.attributesOfItem(atPath: db.path),
      (meta[.type] as? FileAttributeType) == .typeRegular else { return nil }
    let tag: String
    if fm.fileExists(atPath: file.path) {
      guard file.resolvingSymlinksInPath().path == file.path,
        let i = try? fm.attributesOfItem(atPath: file.path),
        (i[.type] as? FileAttributeType) == .typeRegular,
        let size = i[.size] as? NSNumber, (1...256).contains(size.intValue),
        let value = try? Data(contentsOf: file), value.count == size.intValue else { return nil }
      tag = "profile:" + Data(SHA256.hash(data: value)).base64EncodedString()
    } else {
      guard let inode = meta[.systemFileNumber] as? NSNumber,
        let born = meta[.creationDate] as? Date else { return nil }
      tag = "legacy:\(inode):\(born.timeIntervalSince1970)"
    }
    return SHA256.hash(data: Data((canonical.path + "\u{0}" + tag).utf8))
      .map { String(format:"%02x",$0) }.joined()
  }
  private static func query(_ identity: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: service, kSecAttrAccount as String: identity]
  }
  static func allowed(_ root: URL) -> Bool {
    guard let id = identity(root) else {return false}
    var q = query(id)
    q[kSecReturnData as String] = kCFBooleanTrue
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var data: CFTypeRef?
    return SecItemCopyMatching(q as CFDictionary, &data) == errSecSuccess && (data as? Data) == marker
  }
  static func remember(_ root: URL) -> Bool {
    guard let id=identity(root) else {return false}
    var q=query(id)
    q[kSecAttrAccessible as String]=kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    q[kSecValueData as String]=marker
    let result=SecItemAdd(q as CFDictionary,nil)
    return result==errSecSuccess || (result==errSecDuplicateItem && allowed(root))
  }
  static func forget(_ root: URL) -> Bool {
    guard let id=identity(root) else {return false}
    let result=SecItemDelete(query(id) as CFDictionary)
    return result==errSecSuccess || result==errSecItemNotFound
  }
}

/// The flow reference alone cannot grant access: the relay still requires the
/// same iPhone key, same Gmail account, valid Google callback and completion PIN.
enum GmailBetaPendingFlow {
  private static let service = "com.vitta.pebble.gmail-beta.pending-flow.v1"
  private static let maxAge: TimeInterval = 9 * 60
  struct Entry: Codable {
    let flow:String
    let expiry:TimeInterval
  }
  typealias Entries=[String:Entry]
  static func labelOK(_ value:String)->Bool {
    value.range(of:#"^[a-f0-9]{64}$"#,options:.regularExpression) != nil && value.utf8.count==64
  }
  static func flowOK(_ value:String)->Bool {
    value.range(of:#"^[A-Za-z0-9_-]{43}$"#,options:.regularExpression) != nil && value.utf8.count==43
  }
  private static func key(_ profile:URL)->[String:Any]? {
    guard let id=RememberedProfileEditing.identity(profile) else {return nil}
    return [kSecClass as String:kSecClassGenericPassword,
      kSecAttrService as String:service,kSecAttrAccount as String:id]
  }
  private static func read(_ query:[String:Any],now:TimeInterval)->Entries? {
    var search=query
    search[kSecReturnData as String]=kCFBooleanTrue
    search[kSecMatchLimit as String]=kSecMatchLimitOne
    var data:CFTypeRef?
    let status=SecItemCopyMatching(search as CFDictionary,&data)
    if status==errSecItemNotFound {return [:]}
    guard status==errSecSuccess,let bytes=data as? Data,bytes.count<=2048,
      let entries=try? JSONDecoder().decode(Entries.self,from:bytes),entries.count<=3 else {return nil}
    return entries.filter { labelOK($0.key) && flowOK($0.value.flow)
      && $0.value.expiry>now && $0.value.expiry<=now+maxAge }
  }
  private static func write(_ query:[String:Any],_ entries:Entries)->Bool {
    if entries.isEmpty {
      let result=SecItemDelete(query as CFDictionary)
      return result==errSecSuccess || result==errSecItemNotFound
    }
    guard let bytes=try? JSONEncoder().encode(entries),bytes.count<=2048 else {return false}
    let value=[kSecValueData as String:bytes] as CFDictionary
    let update=SecItemUpdate(query as CFDictionary,value)
    if update==errSecSuccess{return true}
    guard update==errSecItemNotFound else {return false}
    var item=query
    item[kSecValueData as String]=bytes
    item[kSecAttrAccessible as String]=kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    return SecItemAdd(item as CFDictionary,nil)==errSecSuccess
  }
  static func load(_ profile:URL,_ label:String,now:TimeInterval=Date().timeIntervalSince1970)->String? {
    guard labelOK(label),let q=key(profile),let entries=read(q,now:now) else {return nil}
    if entries.isEmpty {_=write(q,entries)}
    return entries[label]?.flow
  }
  static func save(_ profile:URL,_ label:String,_ flow:String,now:TimeInterval=Date().timeIntervalSince1970)->Bool {
    guard labelOK(label),flowOK(flow),let q=key(profile),var entries=read(q,now:now) else {return false}
    if entries[label]==nil && entries.count>=3 {
      guard let first=entries.min(by:{$0.value.expiry<$1.value.expiry})?.key else {return false}
      entries.removeValue(forKey:first)
    }
    entries[label]=Entry(flow:flow,expiry:now+maxAge)
    return write(q,entries)
  }
  static func clear(_ profile:URL,_ label:String,now:TimeInterval=Date().timeIntervalSince1970) {
    guard labelOK(label),let q=key(profile),var entries=read(q,now:now) else {return}
    entries.removeValue(forKey:label)
    _=write(q,entries)
  }
}

/// This object outlives the worker's last SQLite handle, even if UIKit's
/// background assertion expires first. No UIKit or Flutter calls on SQL threads.
final class ProfileReadCancellation {
  private let lock = NSLock()
  private var stopped = false
  func cancel() { lock.lock(); stopped = true; lock.unlock() }
  func check() -> Int32 { lock.lock(); defer { lock.unlock() }; return stopped ? 1 : 0 }
}
private let profileReadProgress: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { raw in
  guard let raw else { return 1 }
  return Unmanaged<ProfileReadCancellation>.fromOpaque(raw).takeUnretainedValue().check()
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, FlutterSceneLifeCycleDelegate {
  private let gmailForeground = GmailForeground()
  private var foregroundReceiveRequests: [UUID: Task<Void, Never>] = [:]
  private var attachmentExport: AttachmentDocumentExport?
  private var attachmentImport: ComposeDocumentImport?
  private var mailNotifications: MailNotifications?
  private var oauthBrowser: OAuthBrowserSession?
  private var pendingPushToken: FlutterResult?
  private var pendingBetaPushToken: FlutterResult?
  private var pushTokenRequest = 0
  private var networkAvailability: NetworkAvailability?
  private var authorizedProfilePath: String?
  private var editingAuthorized: Bool { authorizedProfilePath != nil }
  private var editingHandoffTask: UIBackgroundTaskIdentifier = .invalid
  private func profileAppIsActive() -> Bool {
    UIApplication.shared.applicationState == .active ||
      UIApplication.shared.connectedScenes.contains { $0.activationState == .foregroundActive }
  }

  private var readTickets: [String: (state: ProfileReadCancellation, task: UIBackgroundTaskIdentifier)] = [:]
  private var profileResigning = false
  private func beginProfileRead() -> [String: Any]? {
    guard !profileResigning, profileAppIsActive(), readTickets.count < 4 else { return nil }
    let id = UUID().uuidString
    let state = ProfileReadCancellation()
    let task = UIApplication.shared.beginBackgroundTask(withName: "Finish Pebble profile read") { [weak self] in
      guard let self, let t = self.readTickets[id] else {return}
      t.state.cancel()
      self.readTickets[id] = (t.state, .invalid)
      if t.task != .invalid { UIApplication.shared.endBackgroundTask(t.task) }
    }
    guard task != .invalid else {return nil}
    readTickets[id] = (state, task)
    return ["id": id, "progress": Int(bitPattern: unsafeBitCast(profileReadProgress, to: UnsafeRawPointer.self)),
      "context": Int(bitPattern: Unmanaged.passUnretained(state).toOpaque())]
  }

  func profileWillResign() {
    profileResigning = true
    for request in foregroundReceiveRequests.values {request.cancel()}
    for item in readTickets.values {item.state.cancel()}
    prepareProfileHandoff()
  }

  private func endProfileRead(_ id: String) -> Bool {
    guard let t = readTickets.removeValue(forKey: id) else {return true}
    if t.task != .invalid {UIApplication.shared.endBackgroundTask(t.task)}
    return t.state.check() != 0
  }
  private var maintenanceChannel: FlutterMethodChannel?
  private var pendingMaintenanceTask: BGAppRefreshTask?
  let pushIntake = PushNotificationIntake()

  // The legacy Tauri config identifier differs from this Flutter bundle ID.
  private static let legacyTauriAppDataIdentifier = "com.qingj01.pebble"

  static func resolveProfileDirectory(appGroupDirectory: URL, legacyTauriDirectory: URL) -> URL {
    for directory in [appGroupDirectory, legacyTauriDirectory] {
      let database = directory.appendingPathComponent("db/pebble.db")
      if FileManager.default.fileExists(atPath: database.path) { return directory }
    }
    return appGroupDirectory
  }

  private func resolvedProfileDirectory() -> URL? {
    guard let appGroupDirectory = PebbleMobileShared.appGroupDataDir(),
      let applicationSupport = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
    return Self.resolveProfileDirectory(
      appGroupDirectory: appGroupDirectory,
      legacyTauriDirectory: applicationSupport.appendingPathComponent(
        Self.legacyTauriAppDataIdentifier, isDirectory: true))
  }

  override func application(_ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
    let token = deviceToken.map { String(format: "%02x", $0) }.joined()
    if let beta = pendingBetaPushToken {
      pendingBetaPushToken = nil
      beta(token)
      return
    }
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
    if let beta = pendingBetaPushToken {
      pendingBetaPushToken = nil
      beta(FlutterError(code: "beta_push_unavailable", message: "Device registration is unavailable", details: nil))
      return
    }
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

  private func gmailBetaBase64(_ bytes: Data) -> String {
    bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  /// Distinct device-only Keychain entry. Does not import a mailbox or a
  /// production push credential, and never returns the signing private key.
  private func gmailBetaDeviceKey() throws -> Curve25519.Signing.PrivateKey {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "com.vitta.pebble.gmail-beta.device",
      kSecAttrAccount as String: "ios-v1",
    ]
    var requested = query
    requested[kSecReturnData as String] = kCFBooleanTrue
    requested[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(requested as CFDictionary, &result)
    if status == errSecSuccess, let material = result as? Data {
      return try Curve25519.Signing.PrivateKey(rawRepresentation: material)
    }
    guard status == errSecItemNotFound else {
      throw NSError(domain: "PebbleGmailBeta", code: Int(status))
    }
    let key = Curve25519.Signing.PrivateKey()
    var item = query
    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    item[kSecValueData as String] = key.rawRepresentation
    let saved = SecItemAdd(item as CFDictionary, nil)
    guard saved == errSecSuccess else { throw NSError(domain: "PebbleGmailBeta", code: Int(saved)) }
    return key
  }

  private func requestGmailBetaAPNsToken(_ result: @escaping FlutterResult) {
    let center = UNUserNotificationCenter.current()
    let begin: (Bool) -> Void = { [weak self] allowed in
      DispatchQueue.main.async {
        guard let self else { return }
        guard allowed else {
          result(FlutterError(code: "beta_notifications_denied", message: "Allow notifications in Settings", details: nil))
          return
        }
        guard self.pendingPushToken == nil, self.pendingBetaPushToken == nil else {
          result(FlutterError(code: "beta_push_busy", message: "Device registration is already running", details: nil))
          return
        }
        self.pendingBetaPushToken = result
        self.pushTokenRequest += 1
        let request = self.pushTokenRequest
        UIApplication.shared.registerForRemoteNotifications()
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
          guard let self, self.pushTokenRequest == request, let beta = self.pendingBetaPushToken else { return }
          self.pendingBetaPushToken = nil
          beta(FlutterError(code: "beta_push_timeout", message: "Device registration timed out", details: nil))
        }
      }
    }
    center.getNotificationSettings { settings in
      switch settings.authorizationStatus {
      case .authorized, .provisional, .ephemeral: begin(true)
      case .notDetermined:
        center.requestAuthorization(options: [.alert, .sound, .badge]) { accepted, _ in begin(accepted) }
      default: begin(false)
      }
    }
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

  override func applicationWillResignActive(_ application: UIApplication) {
    profileWillResign()
    super.applicationWillResignActive(application)
  }

  func prepareProfileHandoff() {
    beginEditingHandoff(UIApplication.shared)
  }

  override func applicationDidEnterBackground(_ application: UIApplication) {
    profileWillResign()
    super.applicationDidEnterBackground(application)
  }

  func sceneDidEnterBackground(_ scene: UIScene) {
    profileWillResign()
  }

  func sceneWillEnterForeground(_ scene: UIScene) {
    finishEditingHandoff()
  }

  func rearmActiveProfileHandoff() {
    profileResigning = false
    // Re-arm before resumed Dart can reopen the leased writer.
    if editingAuthorized { prepareProfileHandoff() }
  }

  override func applicationDidBecomeActive(_ application: UIApplication) {
    rearmActiveProfileHandoff()
    super.applicationDidBecomeActive(application)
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
        guard self.pendingPushToken == nil, self.pendingBetaPushToken == nil else { result(false); return }
        self.pushTokenRequest += 1
        UIApplication.shared.unregisterForRemoteNotifications()
        result(true)
        return
      }
      guard call.method == "requestToken" else { result(FlutterMethodNotImplemented); return }
      guard self.pendingPushToken == nil, self.pendingBetaPushToken == nil else {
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
    let gmailBetaChannel = FlutterMethodChannel(
      name: "com.vitta.pebble/gmail-invite-beta", binaryMessenger: registrar.messenger())
    gmailBetaChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterMethodNotImplemented); return }
      switch call.method {
      case "alertPreview", "setAlertPreview", "noteAlertEnrollment":
        guard self.profileAppIsActive(),let args=call.arguments as? [String:Any],
              let directory=args["directory"] as? String,let slot=args["accountLabel"] as? String,
              GmailBetaAlertSignal.validSlot(slot),
              let group=PebbleMobileShared.appGroupDataDir()?.resolvingSymlinksInPath(),
              let current=self.resolvedProfileDirectory()?.resolvingSymlinksInPath(),
              current.path==group.path,
              URL(fileURLWithPath:directory).resolvingSymlinksInPath().path==group.path,
              let scope=GmailBetaAlertState.scope(group) else {result(false);return}
        if call.method=="alertPreview" {result(GmailBetaAlertState.allowsHeaders(scope,slot));return}
        guard let value=args["value"] as? Bool else{result(false);return}
        if call.method=="setAlertPreview" {GmailBetaAlertState.setHeaders(scope,slot,value)}
        else {GmailBetaAlertState.setEnabled(scope,slot,value)}
        result(true)
      case "pendingFlow", "savePendingFlow", "clearPendingFlow":
        guard self.profileAppIsActive(), let args=call.arguments as? [String:Any],
          let dir=args["directory"] as? String, let label=args["accountLabel"] as? String,
          GmailBetaPendingFlow.labelOK(label),
          let current=self.resolvedProfileDirectory()?.resolvingSymlinksInPath(),
          URL(fileURLWithPath:dir).resolvingSymlinksInPath().path==current.path else {
          result(FlutterError(code:"beta_pending_unavailable",message:"Pending pairing unavailable",details:nil))
          return
        }
        switch call.method {
          case "pendingFlow": result(GmailBetaPendingFlow.load(current,label))
          case "savePendingFlow":
            result((args["flow"] as? String).map{ GmailBetaPendingFlow.save(current,label,$0) } ?? false)
          default:
            GmailBetaPendingFlow.clear(current,label)
            result(nil)
        }
      case "requestBetaApnsToken":
        self.requestGmailBetaAPNsToken(result)
      case "devicePublicKey", "signRequest":
        do {
          let key = try self.gmailBetaDeviceKey()
          if call.method == "devicePublicKey" {
            result(self.gmailBetaBase64(key.publicKey.rawRepresentation))
          } else {
            guard let value = call.arguments as? String, value.utf8.count <= 512,
              value.hasPrefix("pebble-gmail-beta-v1\nPOST\n/v1/gmail/beta/device\n") else {
                result(FlutterError(code: "beta_invalid_proof", message: "Unexpected signing request", details: nil))
                return
            }
            result(self.gmailBetaBase64(try key.signature(for: Data(value.utf8))))
          }
        } catch {
          result(FlutterError(code: "beta_device_key_unavailable", message: "Device key unavailable", details: nil))
        }
      default:
        result(FlutterMethodNotImplemented)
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
      if call.method == "beginProfileRead" || call.method == "beginForegroundReceive" {
        guard let self, let a=call.arguments as? [String:Any],
          let dir=a["profileDirectory"] as? String,
          let current=self.resolvedProfileDirectory()?.resolvingSymlinksInPath(),
          URL(fileURLWithPath:dir).resolvingSymlinksInPath().path == current.path else {
          result(nil)
          return
        }
        let ticket = self.beginProfileRead()
        if call.method == "beginForegroundReceive" {result(ticket?["id"])} else {result(ticket)}
        return
      }
      if call.method == "endProfileRead" {
        result((call.arguments as? String).flatMap {self?.endProfileRead($0)} ?? true)
        return
      }
      if call.method == "canCreateFirstProfile" || call.method == "createFirstProfile" {
        // Native-owned destinations; never accept a Flutter-supplied path or SQL.
        guard let group = PebbleMobileShared.appGroupDataDir(),
          let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else {
          result(FlutterError(code: "profile_unavailable", message: "Shared profile is unavailable", details: nil))
          return
        }
        let legacy = support.appendingPathComponent(Self.legacyTauriAppDataIdentifier, isDirectory: true)
        if call.method == "canCreateFirstProfile" {
          result(FirstRunProfile.available(group: group, legacy: legacy))
          return
        }
        do {
          guard let sql = Bundle.main.url(forResource: "FINAL_SCHEMA", withExtension: "sql") else {
            throw CocoaError(.fileReadNoSuchFile)
          }
          try FirstRunProfile.create(group: group, legacy: legacy, schema: String(contentsOf: sql, encoding: .utf8))
          result(nil)
        } catch {
          result(FlutterError(code: "profile_setup_failed", message: "Local profile could not be created", details: nil))
        }
        return
      }
      if call.method.hasPrefix("gmailReceive") {
        guard let self, let args=call.arguments as? [String:Any], let id=args["accountId"] as? String,
          let path=args["directory"] as? String, let dir=self.resolvedProfileDirectory(),
          URL(fileURLWithPath:path).resolvingSymlinksInPath().path==dir.resolvingSymlinksInPath().path else {
          result(FlutterError(code:"denied",message:"Profile changed",details:nil)); return
        }
        let ticket=args["ticket"] as? String ?? ""
        func fail(_ error:Error) { result(FlutterError(code:(error as? GmailForeground.Failure)?.rawValue ?? "unavailable",message:"Mailbox receive unavailable",details:nil)) }
        do {
          switch call.method {
          case "gmailReceiveLock": self.gmailForeground.lockProfile(dir); result(nil)
          case "gmailReceiveMode": result(try self.gmailForeground.mode(dir,id))
          case "gmailReceiveChoose": result(try self.gmailForeground.choose(dir,id,args["mode"] as? String ?? ""))
          case "gmailReceiveFinish": self.gmailForeground.finish(dir,id,ticket); result(nil)
          case "gmailReceiveGet":
            guard UIApplication.shared.applicationState == .active, let url=args["url"] as? String else { throw GmailForeground.Failure.denied }
            guard !self.profileResigning else {throw GmailForeground.Failure.denied}
            let key = UUID()
            self.foregroundReceiveRequests[key] = Task { @MainActor in
              defer {self.foregroundReceiveRequests.removeValue(forKey:key)}
              do {
                let (body,code)=try await self.gmailForeground.get(dir,id,ticket,url)
                await MainActor.run { result(["status":code,"body":FlutterStandardTypedData(bytes:body)]) }
              } catch { await MainActor.run { fail(error) } }
            }
          default: result(FlutterMethodNotImplemented)
          }
        } catch { fail(error) }
        return
      }
      if ["restoreProfileEditing", "rememberProfileEditing", "forgetProfileEditing"].contains(call.method) {
        guard let self, let args=call.arguments as? [String:Any],
          let name=args["profileDirectory"] as? String,
          let native=self.resolvedProfileDirectory()?.resolvingSymlinksInPath(),
          URL(fileURLWithPath:name).resolvingSymlinksInPath().path == native.path else {
          result(FlutterError(code:"edit_consent_profile_changed",message:"The library changed",details:nil))
          return
        }
        // UIKit may still be completing its scene transition. Never apply a
        // saved editing decision or write it on behalf of an inactive session.
        let uiActive = UIApplication.shared.applicationState == .active ||
          UIApplication.shared.connectedScenes.contains { $0.activationState == .foregroundActive }
        guard uiActive else {
          result(FlutterError(code:"edit_consent_not_active",message:"Return to Pebble before changing consent",details:nil))
          return
        }
        if call.method == "forgetProfileEditing" {
          let forgotten=RememberedProfileEditing.forget(native)
          self.authorizedProfilePath=nil
          self.finishEditingHandoff()
          result(forgotten)
        } else if call.method == "rememberProfileEditing" {
          guard self.authorizedProfilePath == native.path else {
            result(FlutterError(code:"edit_consent_no_session",message:"No editing session to remember",details:nil))
            return
          }
          guard RememberedProfileEditing.remember(native) else {
            result(FlutterError(code:"edit_consent_storage",message:"Could not save the consent securely",details:nil))
            return
          }
          result(true)
        } else {
          guard RememberedProfileEditing.allowed(native),
            PebbleMobileShared.readDekHex() != nil else { result(false); return }
          self.authorizedProfilePath=native.path
          self.prepareProfileHandoff()
          result(true)
        }
        return
      }
      if call.method == "authorizeProfileEditing" {
        do {
          guard let args = call.arguments as? [String: Any],
            let profile = args["profileDirectory"] as? String,
            let native = self?.resolvedProfileDirectory(),
            self?.profileAppIsActive() == true,
            URL(fileURLWithPath: profile).resolvingSymlinksInPath() == native.resolvingSymlinksInPath() else {
            throw CocoaError(.fileReadNoPermission)
          }
          // Verify protected storage is available without publishing a secret
          // into the process environment. Flutter requests it for this grant.
          _ = try PebbleMobileShared.getOrCreateDekHex()
          self?.authorizedProfilePath = native.resolvingSymlinksInPath().path
          self?.prepareProfileHandoff()
          result(true)
        } catch {
          result(FlutterError(code: "key_unavailable", message: "Secure profile access is unavailable", details: nil))
        }
        return
      }
      if call.method == "releaseProfileEditing" {
        self?.authorizedProfilePath = nil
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
        if let group=PebbleMobileShared.appGroupDataDir() {_=GmailBetaAlertState.markBadge(group)}
        UNUserNotificationCenter.current().setBadgeCount(count) { _ in
          DispatchQueue.main.async { result(nil) }
        }
        return
      }
      if call.method == "getMasterDekHex" {
        guard let self, let granted = self.authorizedProfilePath,
          let current = self.resolvedProfileDirectory(),
          granted == current.resolvingSymlinksInPath().path else {
          result(FlutterError(code: "editing_not_authorized", message: "Allow profile editing first", details: nil))
          return
        }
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
      guard let directory = self?.resolvedProfileDirectory() else {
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
      url.port == nil,
      let requested = args["redirectUri"] as? String,
      let redirect = Self.expectedRedirect(for: url), requested == redirect.absoluteString, let anchor else {
      result(FlutterError(code: "oauth_unavailable", message: "Authorization is unavailable", details: nil))
      return
    }
    self.anchor = anchor
    self.requestID = requestID
    pendingResult = result
    let session = ASWebAuthenticationSession(url: url, callbackURLScheme: redirect.scheme) { [weak self] callback, error in
      DispatchQueue.main.async {
        guard let self, self.requestID == requestID else { return }
        if let callback, callback.scheme == redirect.scheme, callback.host == redirect.host, callback.path == redirect.path,
           callback.user == nil, callback.password == nil, callback.port == nil, callback.fragment == nil {
          self.finish(callback.absoluteString)
        } else {
          let ns = error as NSError?
          let cancelled = ns?.domain == ASWebAuthenticationSessionError.errorDomain && ns?.code == ASWebAuthenticationSessionError.canceledLogin.rawValue
          self.finish(nil, cancelled: cancelled)
        }
      }
    }
    self.session = session
    session.presentationContextProvider = self
    if !session.start() { finish(nil) }
  }

  static func expectedRedirect(for url: URL, prefix: String? = Bundle.main.object(forInfoDictionaryKey: "PebbleGoogleClientPrefix") as? String) -> URL? {
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let redirect: String
    if url.host == "accounts.google.com", url.path == "/o/oauth2/v2/auth" {
      guard let prefix, prefix.range(of: #"^[0-9]+-[a-z0-9]+$"#, options: .regularExpression) != nil,
            items.filter({ $0.name == "client_id" }).map(\.value) == ["\(prefix).apps.googleusercontent.com"] else { return nil }
      redirect = "com.googleusercontent.apps.\(prefix):/oauthredirect"
    } else if url.host == "login.microsoftonline.com" {
      redirect = "com.vitta.pebble://oauth/callback"
    } else { return nil }
    guard items.filter({ $0.name == "redirect_uri" }).map(\.value) == [redirect] else { return nil }
    return URL(string: redirect)
  }

  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    return anchor ?? ASPresentationAnchor()
  }

  func cancel(requestID: String?) {
    guard let requestID, self.requestID == requestID else { return }
    let session = self.session
    finish(nil, cancelled: true)
    session?.cancel()
  }

  private func finish(_ callback: String?, cancelled: Bool = false) {
    let result = pendingResult
    pendingResult = nil
    session = nil
    requestID = nil
    anchor = nil
    if let callback { result?(callback) }
    else { result?(FlutterError(code: cancelled ? "oauth_cancelled" : "oauth_unavailable", message: "Authorization did not finish", details: nil)) }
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
