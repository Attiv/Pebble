import Cocoa
import FlutterMacOS
import ServiceManagement

@main
class AppDelegate: FlutterAppDelegate {
  /// Pebble is a tray app: losing the window (Cmd+W hide, close) must
  /// never terminate it. Quit stays on Cmd+Q and the tray menu.
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  /// Cmd+W now hides the window and leaves Pebble running in the tray, so a
  /// Dock click has to bring it back (2026-12-08).
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag, let window = mainFlutterWindow as? MainFlutterWindow {
      window.showForExternalActivation()
      NSApp.activate(ignoringOtherApps: true)
    }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}

final class LoginItemSettings {
  private var changing = false

  init(channel: FlutterMethodChannel) {
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "login_item_unavailable", message: "Login items are unavailable", details: nil))
        return
      }
      self.handle(call, result: result)
    }
  }

  @available(macOS 13.0, *)
  static func statusName(_ status: SMAppService.Status) -> String {
    switch status {
    case .notRegistered: return "notRegistered"
    case .enabled: return "enabled"
    case .requiresApproval: return "requiresApproval"
    case .notFound: return "notFound"
    @unknown default: return "unknown"
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard ["getLoginItemStatus", "setLoginItemEnabled", "openLoginItemsSettings"].contains(call.method) else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard #available(macOS 13.0, *) else {
      if call.method == "getLoginItemStatus" { result("unsupported") }
      else { result(FlutterError(code: "login_item_unavailable", message: "Login items are unavailable", details: nil)) }
      return
    }
    let service = SMAppService.mainApp
    if call.method == "getLoginItemStatus" {
      result(Self.statusName(service.status))
      return
    }
    if call.method == "openLoginItemsSettings" {
      SMAppService.openSystemSettingsLoginItems()
      result(nil)
      return
    }
    guard !changing, let enabled = call.arguments as? Bool else {
      result(FlutterError(code: "login_item_busy", message: "Refresh login item settings and retry", details: nil))
      return
    }
    let status = service.status
    guard status == .notRegistered || status == .enabled || status == .requiresApproval else {
      result(FlutterError(code: "login_item_unavailable", message: "Refresh login item settings and retry", details: nil))
      return
    }
    if (enabled && (status == .enabled || status == .requiresApproval)) ||
      (!enabled && status == .notRegistered) {
      result(Self.statusName(status))
      return
    }
    changing = true
    if enabled {
      defer { changing = false }
      do {
        try service.register()
        result(Self.statusName(service.status))
      } catch {
        result(FlutterError(code: "login_item_unavailable", message: "Refresh login item settings and retry", details: nil))
      }
    } else {
      service.unregister { error in
        DispatchQueue.main.async {
          self.changing = false
          if error != nil {
            result(FlutterError(code: "login_item_unavailable", message: "Refresh login item settings and retry", details: nil))
          } else {
            result(Self.statusName(service.status))
          }
        }
      }
    }
  }
}

final class MailtoIntake: NSObject, FlutterPlugin, FlutterAppLifecycleDelegate {
  private let channel: FlutterMethodChannel
  private var pending: [String] = []

  private init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "com.vitta.pebble/mailto", binaryMessenger: registrar.messenger)
    let intake = MailtoIntake(channel: channel)
    registrar.addMethodCallDelegate(intake, channel: channel)
    registrar.addApplicationDelegate(intake)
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

  func handleOpen(_ urls: [URL]) -> Bool {
    var handled = false
    for url in urls.prefix(16) where url.scheme?.lowercased() == "mailto" {
      handled = true
      let value = url.absoluteString
      if value.utf8.count <= 64 * 1024, pending.count < 16, !pending.contains(value) {
        pending.append(value)
      }
    }
    if handled {
      channel.invokeMethod("pendingMailto", arguments: nil)
      if let window = (NSApp.delegate as? FlutterAppDelegate)?.mainFlutterWindow {
        if let pebbleWindow = window as? MainFlutterWindow {
          pebbleWindow.showForExternalActivation()
        } else {
          window.makeKeyAndOrderFront(nil)
        }
      }
      NSApp.activate(ignoringOtherApps: true)
    }
    return handled
  }
}
