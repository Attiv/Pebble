import Foundation
import UserNotifications
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

final class MailNotifications: NSObject, UNUserNotificationCenterDelegate {
  private let center = UNUserNotificationCenter.current()
  private var generation = 0
  private var prefix: String?
  var onForegroundRemoteNotification: (([AnyHashable: Any]) -> Void)?
  var onNotificationResponse: ((UNNotificationResponse) -> Void)?

  init(channel: FlutterMethodChannel) {
    super.init()
    center.delegate = self
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(false); return }
      switch call.method {
      case "restoreEnabled":
        // Cold start only reads Apple's current permission. Rehydrating an app
        // preference never prompts, revokes permission or overwrites the choice.
        let generation = self.generation
        self.center.getNotificationSettings { settings in
          DispatchQueue.main.async {
            guard self.generation == generation else { result(false); return }
            let status = Self.statusName(settings.authorizationStatus)
            let allowed = ["authorized", "provisional", "ephemeral"].contains(status)
            if allowed && self.prefix == nil { self.prefix = "pebble.mail.\(UUID().uuidString)." }
            result(allowed)
          }
        }
      case "setEnabled":
        guard let enabled = call.arguments as? Bool else { result(false); return }
        self.disable()
        guard enabled else { result(false); return }
        let generation = self.generation
        self.center.requestAuthorization(options: [.alert, .badge]) { allowed, error in
          DispatchQueue.main.async {
            guard generation == self.generation else { result(false); return }
            if allowed && error == nil { self.prefix = "pebble.mail.\(UUID().uuidString)." }
            result(self.prefix != nil)
          }
        }
      case "getStatus":
        self.center.getNotificationSettings { settings in
          DispatchQueue.main.async {
            result(Self.statusName(settings.authorizationStatus))
          }
        }
      case "requestPermission":
        self.center.requestAuthorization(options: [.alert, .badge]) { _, _ in
          self.center.getNotificationSettings { settings in
            DispatchQueue.main.async {
              result(Self.statusName(settings.authorizationStatus))
            }
          }
        }
      case "showNewMail":
        self.show(call.arguments, result: result)
      case "showTest":
        self.show(call.arguments, test: true, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  static func statusName(_ status: UNAuthorizationStatus) -> String {
    switch status {
    case .notDetermined: return "notDetermined"
    case .denied: return "denied"
    case .authorized: return "authorized"
    case .provisional: return "provisional"
    case .ephemeral: return "ephemeral"
    @unknown default: return "unknown"
    }
  }

  private func disable() {
    generation += 1
    guard let previous = prefix else { return }
    prefix = nil
    center.getPendingNotificationRequests { requests in
      self.center.removePendingNotificationRequests(withIdentifiers:
        requests.map(\.identifier).filter { $0.hasPrefix(previous) })
    }
    center.getDeliveredNotifications { notifications in
      self.center.removeDeliveredNotifications(withIdentifiers:
        notifications.map { $0.request.identifier }.filter { $0.hasPrefix(previous) })
    }
  }

  static func request(count: Int, chinese: Bool, identifier: String) -> UNNotificationRequest? {
    guard count > 0, count <= Int(UInt32.max) else { return nil }
    let content = UNMutableNotificationContent()
    content.title = chinese ? "Pebble · 新邮件" : "Pebble · New mail"
    content.body = chinese ? "收到 \(count) 封新邮件。" : "\(count) new message\(count == 1 ? "" : "s")."
    return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
  }

  static func testRequest(chinese: Bool, identifier: String) -> UNNotificationRequest {
    let content = UNMutableNotificationContent()
    content.title = chinese ? "Pebble · 测试通知" : "Pebble · Test notification"
    content.body = chinese ? "这是一条本地通知测试。" : "This is a local notification test."
    return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
  }

  private func show(_ arguments: Any?, test: Bool = false, result: @escaping FlutterResult) {
    guard let prefix,
      let args = arguments as? [String: Any],
      let chinese = args["chinese"] as? Bool
    else { result(false); return }
    let request: UNNotificationRequest
    if test {
      request = Self.testRequest(chinese: chinese, identifier: prefix + "test." + UUID().uuidString)
    } else {
      guard let count = args["count"] as? Int,
        let mail = Self.request(count: count, chinese: chinese, identifier: prefix + UUID().uuidString)
      else { result(false); return }
      request = mail
    }
    let generation = self.generation
    center.getNotificationSettings { settings in
      DispatchQueue.main.async {
        guard generation == self.generation,
          settings.authorizationStatus == .authorized else { result(false); return }
        self.center.add(request) { error in
          DispatchQueue.main.async {
            guard generation == self.generation else {
              // Disabling can race with an already submitted request.
              self.center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
              self.center.removeDeliveredNotifications(withIdentifiers: [request.identifier])
              result(false)
              return
            }
            result(error == nil)
          }
        }
      }
    }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    DispatchQueue.main.async {
      if notification.request.trigger is UNPushNotificationTrigger {
        self.onForegroundRemoteNotification?(notification.request.content.userInfo)
      }
      guard let prefix = self.prefix,
        notification.request.identifier.hasPrefix(prefix) else { completionHandler([]); return }
      completionHandler([.banner, .list])
    }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void) {
    DispatchQueue.main.async {
      self.onNotificationResponse?(response)
      completionHandler()
    }
  }
}
