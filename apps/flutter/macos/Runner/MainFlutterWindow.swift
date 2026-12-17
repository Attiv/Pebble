import Cocoa
import FlutterMacOS
import Network
import Security

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  private var attachmentExportPending = false
  private var attachmentImportPending = false
  private var attachmentShare: AttachmentShare?
  private var editingDirectory: URL?
  private var editingDirectoryScoped = false
  private var editingPanelPending = false
  private var mailNotifications: MailNotifications?
  private var loginItems: LoginItemSettings?
  private var statusItem: NSStatusItem?
  private var keepRunningInBackground = true
  private var networkAvailability: NetworkAvailability?
  private var startupVisibilityPending = true
  private var windowChannel: FlutterMethodChannel?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.delegate = self
    setupStatusItem()
    // The storyboard menu ships without a Close item, so Cmd+W did nothing.
    DispatchQueue.main.async { [weak self] in self?.installCloseMenuItem() }

    RegisterGeneratedPlugins(registry: flutterViewController)
    networkAvailability = NetworkAvailability()
    FlutterEventChannel(name: "com.vitta.pebble/network",
      binaryMessenger: flutterViewController.engine.binaryMessenger).setStreamHandler(networkAvailability)
    loginItems = LoginItemSettings(channel: FlutterMethodChannel(
      name: "com.vitta.pebble/login-items",
      binaryMessenger: flutterViewController.engine.binaryMessenger))
    MailtoIntake.register(with: flutterViewController.registrar(forPlugin: "PebbleMailto"))
    mailNotifications = MailNotifications(channel: FlutterMethodChannel(
      name: "com.vitta.pebble/mail-notifications",
      binaryMessenger: flutterViewController.engine.binaryMessenger))

    let windowChannel = FlutterMethodChannel(
      name: "com.vitta.pebble/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    self.windowChannel = windowChannel
    windowChannel.setMethodCallHandler { [weak self] call, result in
      if call.method == "setTrayMenuLabels" {
        guard let self,
          let args = call.arguments as? [String: Any],
          let show = args["show"] as? String,
          let hide = args["hide"] as? String,
          let quit = args["quit"] as? String,
          [show, hide, quit].allSatisfy({ !$0.isEmpty && $0.count <= 256 }) else {
          result(FlutterError(code: "tray_invalid_labels", message: "Tray labels are invalid", details: nil))
          return
        }
        self.updateTrayMenuLabels(show: show, hide: hide, quit: quit)
        result(nil)
        return
      }
      if call.method == "setKeepRunningInBackground" {
        guard let self, let enabled = call.arguments as? Bool else {
          result(FlutterError(code: "tray_invalid_state", message: "Background setting is invalid", details: nil))
          return
        }
        self.keepRunningInBackground = enabled
        if !enabled && !self.startupVisibilityPending { self.makeKeyAndOrderFront(nil) }
        result(true)
        return
      }
      if call.method == "canStartHiddenToTray" {
        result(self?.canStartHiddenToTray == true)
        return
      }
      if call.method == "completeStartupVisibility" {
        guard let self, let hidden = call.arguments as? Bool else {
          result(FlutterError(code: "window_invalid_state", message: "Startup visibility is invalid", details: nil))
          return
        }
        result(self.completeStartupVisibility(hidden: hidden))
        return
      }
      if call.method == "setTrayAttention" {
        guard let self, let active = call.arguments as? Bool else {
          result(FlutterError(code: "tray_invalid_state", message: "Tray attention is invalid", details: nil))
          return
        }
        self.setTrayAttention(active)
        result(nil)
        return
      }
      if call.method == "getWindowGeometry" {
        result(self?.windowGeometryMap())
        return
      }
      if call.method == "getWindowDisplays" {
        result(NSScreen.screens.map { screen in
          MainFlutterWindow.displayMap(screen)
        })
        return
      }
      if call.method == "setWindowGeometry" {
        guard let self, let args = call.arguments as? [String: Any],
          let x = args["x"] as? NSNumber, let y = args["y"] as? NSNumber,
          let width = args["width"] as? NSNumber,
          let height = args["height"] as? NSNumber else {
          result(FlutterError(code: "window_invalid_geometry", message: "Window geometry is invalid", details: nil))
          return
        }
        self.applyWindowGeometry(
          x: x.doubleValue, y: y.doubleValue,
          width: width.doubleValue, height: height.doubleValue,
          maximized: args["maximized"] as? Bool == true)
        result(true)
        return
      }
      guard call.method == "syncTitlebarTheme",
        let theme = call.arguments as? String,
        theme == "dark" || theme == "light" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let self else {
        result(FlutterError(code: "window_unavailable", message: "Window appearance is unavailable", details: nil))
        return
      }
      self.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
      self.backgroundColor = theme == "dark"
        ? NSColor(calibratedWhite: 0.118, alpha: 1)
        : NSColor(calibratedWhite: 0.973, alpha: 1)
      result(nil)
    }

    let channel = FlutterMethodChannel(
      name: "com.vitta.pebble/profile", binaryMessenger: flutterViewController.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "authorizeProfileEditing" {
        guard let self else { result(false); return }
        self.authorizeProfileEditing(call, result: result)
        return
      }
      if call.method == "restoreProfileEditing" {
        guard let self else { result(false); return }
        self.restoreProfileEditing(call, result: result)
        return
      }
      if call.method == "releaseProfileEditing" {
        if let args = call.arguments as? [String: Any], args["profileDirectory"] is String {
          UserDefaults.standard.removeObject(forKey: "pebble.profileEditingBookmark")
        }
        if let self, let args = call.arguments as? [String: Any],
          let path = args["profileDirectory"] as? String,
          self.editingDirectory?.resolvingSymlinksInPath().path == URL(fileURLWithPath: path).resolvingSymlinksInPath().path {
          if self.editingDirectoryScoped { self.editingDirectory?.stopAccessingSecurityScopedResource() }
          self.editingDirectory = nil
          self.editingDirectoryScoped = false
        }
        result(nil)
        return
      }
      if call.method == "setUnreadCount", let count = call.arguments as? Int, count >= 0 {
        NSApplication.shared.dockTile.badgeLabel = count == 0 ? nil : String(count)
        result(nil)
        return
      }
      if call.method == "getMasterDekHex" {
        do {
          result(try Self.masterDekHex())
        } catch {
          result(FlutterError(code: "key_unavailable", message: "Secure profile access is unavailable", details: nil))
        }
        return
      }
      guard call.method == "getProfileDirectory" else {
        result(FlutterMethodNotImplemented)
        return
      }
      // The Flutter sandbox home differs from the legacy desktop app's home.
      guard let home = getpwuid(getuid())?.pointee.pw_dir else {
        result(FlutterError(code: "profile_unavailable", message: "Existing profile is unavailable", details: nil))
        return
      }
      result(URL(fileURLWithPath: String(cString: home))
        .appendingPathComponent("Library/Application Support/com.qingj01.pebble").path)
    }

    let attachmentChannel = FlutterMethodChannel(
      name: "com.vitta.pebble/attachments",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    attachmentChannel.setMethodCallHandler { [weak self] call, result in
      if call.method == "pickComposeAttachment" {
        guard let self else { result(nil); return }
        self.pickComposeAttachment(result)
        return
      }
      if call.method == "openCalendarInvitation" || call.method == "openAttachment" {
        guard let self else { result(false); return }
        self.openLocalDocument(call, calendar: call.method == "openCalendarInvitation", result: result)
        return
      }
      guard call.method == "saveAttachment" || call.method == "shareAttachment" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let self else {
        result(FlutterError(code: "attachment_unavailable", message: "Attachment could not be saved", details: nil))
        return
      }
      self.exportAttachment(call, result: result)
    }

    super.awakeFromNib()
    // A missing Dart entrypoint or stalled preference read must leave a reachable window.
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
      _ = self?.completeStartupVisibility(hidden: false)
    }
  }

  private var canStartHiddenToTray: Bool {
    statusItem?.button != nil && statusItem?.isVisible == true
  }

  @discardableResult func completeStartupVisibility(hidden: Bool) -> Bool {
    guard startupVisibilityPending else { return true }
    startupVisibilityPending = false
    if hidden && canStartHiddenToTray {
      orderOut(nil)
      return true
    }
    makeKeyAndOrderFront(nil)
    return !hidden
  }

  func showForExternalActivation() {
    startupVisibilityPending = false
    makeKeyAndOrderFront(nil)
  }

  /// Cmd+W hides the window instead of quitting; Pebble keeps running
  /// in the background (2026-12-08).
  ///
  /// The bundled MainMenu.xib has no Close item, so the shortcut was dead.
  /// Menu key equivalents are matched before the Flutter view sees the key,
  /// so this works even while a text field has focus. Hiding keeps the app
  /// running for sync and notifications; quit stays on Cmd+Q and the tray.
  private func installCloseMenuItem() {
    guard let mainMenu = NSApp.mainMenu else { return }
    if let settings = mainMenu.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "," }) {
      settings.target = self
      settings.action = #selector(openSettingsFromMenu)
    }
    let item = NSMenuItem(
      title: Self.closeMenuTitle,
      action: #selector(closeFromMenu),
      keyEquivalent: "w")
    item.target = self
    // Prefer the Window menu; fall back to the application menu.
    let host = mainMenu.items.first { menu in
      menu.submenu?.items.contains { $0.title == "Minimize" } == true
    }?.submenu ?? mainMenu.items.first?.submenu
    guard let host else { return }
    // Never install twice (awakeFromNib can run more than once for restored windows).
    if host.items.contains(where: { $0.title == Self.closeMenuTitle }) { return }
    if let minimize = host.items.firstIndex(where: { $0.title == "Minimize" }) {
      host.insertItem(item, at: minimize + 1)
    } else {
      host.addItem(item)
    }
  }

  private static let closeMenuTitle = "Hide Pebble"

  @objc private func openSettingsFromMenu() {
    showForExternalActivation()
    windowChannel?.invokeMethod("openSettings", arguments: nil)
  }

  @objc private func closeFromMenu() {
    // Never terminate here: the window goes away, Pebble keeps running.
    startupVisibilityPending = false
    orderOut(nil)
  }

  /// When no menu item claims Cmd+W, NSWindow's own key-equivalent
  /// handling performs a close, which reaches windowShouldClose and can
  /// terminate the app. Intercept it so Cmd+W always just hides the
  /// window and Pebble keeps running in the background.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    // AppKit can consume Command-period as Cancel before Flutter gets a key event.
    if event.type == .keyDown,
      mods.intersection([.command, .shift, .option, .control]) == .command,
      event.charactersIgnoringModifiers == "." || event.keyCode == 47 {
      if !event.isARepeat { openSettingsFromMenu() }
      return true
    }
    if event.type == .keyDown,
      mods.contains(.command), !mods.contains(.shift),
      !mods.contains(.option), !mods.contains(.control),
      event.charactersIgnoringModifiers == "w" {
      startupVisibilityPending = false
      orderOut(nil)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  private func setupStatusItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    item.button?.title = "Pebble"
    let menu = NSMenu()
    menu.addItem(NSMenuItem(title: "Show Window", action: #selector(showFromTray), keyEquivalent: ""))
    menu.addItem(NSMenuItem(title: "Hide Window", action: #selector(hideToTray), keyEquivalent: ""))
    menu.addItem(.separator())
    menu.addItem(NSMenuItem(title: "Quit Pebble", action: #selector(quitFromTray), keyEquivalent: "q"))
    for menuItem in menu.items { menuItem.target = self }
    item.menu = menu
    statusItem = item
  }

  private func updateTrayMenuLabels(show: String, hide: String, quit: String) {
    guard let items = statusItem?.menu?.items, items.count >= 4 else { return }
    items[0].title = show
    items[1].title = hide
    items[3].title = quit
  }

  @objc private func showFromTray() {
    setTrayAttention(false)
    showForExternalActivation()
    NSApp.activate(ignoringOtherApps: true)
  }

  func windowDidBecomeKey(_ notification: Notification) {
    setTrayAttention(false)
  }

  func windowDidMove(_ notification: Notification) {
    windowChannel?.invokeMethod("windowGeometryChanged", arguments: windowGeometryMap())
  }

  func windowDidResize(_ notification: Notification) {
    windowChannel?.invokeMethod("windowGeometryChanged", arguments: windowGeometryMap())
  }

  // Window geometry crosses the channel in physical pixels with a top-left
  // origin, matching the legacy client's window-state contract; AppKit
  // frames are points with a bottom-left origin.
  private func windowGeometryMap() -> [String: Any] {
    let scale = (screen ?? NSScreen.main)?.backingScaleFactor ?? 1
    let primaryHeight = NSScreen.screens.first?.frame.height ?? frame.height
    let current = frame
    return [
      "x": Int((current.origin.x * scale).rounded()),
      "y": Int(((primaryHeight - current.origin.y - current.height) * scale).rounded()),
      "width": Int((current.width * scale).rounded()),
      "height": Int((current.height * scale).rounded()),
      "maximized": isZoomed,
    ]
  }

  static func displayMap(_ screen: NSScreen) -> [String: Any] {
    let scale = screen.backingScaleFactor
    let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
    let rect = screen.frame
    return [
      "x": Int((rect.origin.x * scale).rounded()),
      "y": Int(((primaryHeight - rect.origin.y - rect.height) * scale).rounded()),
      "width": Int((rect.width * scale).rounded()),
      "height": Int((rect.height * scale).rounded()),
      "maximized": false,
    ]
  }

  private func applyWindowGeometry(x: Double, y: Double, width: Double, height: Double, maximized: Bool) {
    let scale = (screen ?? NSScreen.main)?.backingScaleFactor ?? 1
    let primaryHeight = NSScreen.screens.first?.frame.height ?? frame.height
    let w = max(width / scale, 200)
    let h = max(height / scale, 120)
    let rect = NSRect(x: x / scale, y: primaryHeight - y / scale - h, width: w, height: h)
    if isZoomed { zoom(nil) }
    setFrame(rect, display: true)
    if maximized { zoom(nil) }
  }

  private func setTrayAttention(_ active: Bool) {
    if active && NSApp.isActive && isVisible && isKeyWindow { return }
    guard let button = statusItem?.button else { return }
    if active {
      let indicator = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
        NSColor.systemRed.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
        return true
      }
      indicator.isTemplate = false
      indicator.accessibilityDescription = "New mail"
      button.image = indicator
      button.imagePosition = .imageLeading
      button.toolTip = "Pebble - New mail"
    } else {
      button.image = nil
      button.toolTip = "Pebble"
    }
  }

  @objc private func hideToTray() {
    startupVisibilityPending = false
    orderOut(nil)
  }

  @objc private func quitFromTray() {
    NSApplication.shared.terminate(nil)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    startupVisibilityPending = false
    if keepRunningInBackground {
      orderOut(nil)
    } else {
      NSApplication.shared.terminate(nil)
    }
    return false
  }

  static func canOpenAttachmentFilename(_ filename: String) -> Bool {
    return !filename.hasPrefix(".") && !filename.contains("/") && !filename.contains("\\") &&
      !filename.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
      ["pdf", "txt", "md", "csv", "json", "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp"]
        .contains((filename as NSString).pathExtension.lowercased())
  }

  private func openLocalDocument(_ call: FlutterMethodCall, calendar: Bool, result: @escaping FlutterResult) {
    let failure = FlutterError(code: calendar ? "calendar_unavailable" : "attachment_unavailable",
      message: calendar ? "Calendar invitation is unavailable" : "Attachment could not be opened", details: nil)
    guard !attachmentImportPending, !attachmentExportPending, attachmentShare == nil,
      let args = call.arguments as? [String: Any], let filename = args["filename"] as? String,
      (calendar ? filename == "invitation.ics" : Self.canOpenAttachmentFilename(filename)),
      let bytes = args["bytes"] as? FlutterStandardTypedData,
      (!calendar || !bytes.data.isEmpty), bytes.data.count <= (calendar ? 2 : 25) * 1024 * 1024 else {
      result(failure)
      return
    }
    attachmentExportPending = true
    defer { attachmentExportPending = false }
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("pebble-\(calendar ? "calendar" : "open")-\(UUID().uuidString)", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let file = directory.appendingPathComponent(filename)
      try bytes.data.write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      guard NSWorkspace.shared.open(file) else { throw CocoaError(.fileReadUnknown) }
      // Startup also prunes expired generated copies after a crash.
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15 * 60) {
        try? FileManager.default.removeItem(at: directory)
      }
      result(true)
    } catch {
      try? FileManager.default.removeItem(at: directory)
      result(failure)
    }
  }

  private func pickComposeAttachment(_ result: @escaping FlutterResult) {
    guard !attachmentImportPending, !attachmentExportPending else {
      result(FlutterError(code: "attachment_busy", message: "Finish the current file action first", details: nil))
      return
    }
    attachmentImportPending = true
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.beginSheetModal(for: self) { [weak self] response in
      guard response == .OK, let url = panel.url else {
        self?.attachmentImportPending = false
        result(nil)
        return
      }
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
        DispatchQueue.main.async {
          self?.attachmentImportPending = false
          result(outcome)
        }
      }
    }
  }

  /// Reads (or creates) the profile DEK in the login keychain,
  /// mirroring the keyring store the Rust core used (service
  /// com.pebble.email, account master-dek, hex string value).
  private static func masterDekHex() throws -> String {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "com.pebble.email",
      kSecAttrAccount as String: "master-dek",
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecSuccess, let data = item as? Data,
      let hex = String(data: data, encoding: .utf8), hex.count == 64 {
      return hex
    }
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw CocoaError(.fileWriteUnknown)
    }
    let hex = bytes.map { String(format: "%02x", $0) }.joined()
    let attrs: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "com.pebble.email",
      kSecAttrAccount as String: "master-dek",
      kSecValueData as String: Data(hex.utf8),
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
    ]
    guard SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess else {
      throw CocoaError(.fileWriteUnknown)
    }
    return hex
  }

  private func authorizeProfileEditing(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard !editingPanelPending,
      let args = call.arguments as? [String: Any],
      let path = args["profileDirectory"] as? String, path.hasPrefix("/") else {
      result(FlutterError(code: "profile_unavailable", message: "Profile editing is unavailable", details: nil))
      return
    }
    let expected = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
    guard FileManager.default.fileExists(atPath: expected.appendingPathComponent("db/pebble.db").path) else {
      result(FlutterError(code: "profile_unavailable", message: "Existing profile is unavailable", details: nil))
      return
    }
    if editingDirectory?.path == expected.path { result(true); return }
    editingPanelPending = true
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = false
    panel.directoryURL = expected
    panel.message = "Choose this Pebble profile folder to allow editing. Close the other Pebble client first."
    panel.prompt = "Allow Editing"
    panel.beginSheetModal(for: self) { [weak self] response in
      guard let self else { result(false); return }
      self.editingPanelPending = false
      guard response == .OK, let selected = panel.url else { result(false); return }
      guard selected.resolvingSymlinksInPath().path == expected.path else {
        result(FlutterError(code: "profile_mismatch", message: "Choose the current Pebble profile folder", details: nil))
        return
      }
      if self.editingDirectoryScoped { self.editingDirectory?.stopAccessingSecurityScopedResource() }
      self.editingDirectoryScoped = selected.startAccessingSecurityScopedResource()
      self.editingDirectory = selected
      if let data = try? selected.bookmarkData(
        options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
        UserDefaults.standard.set(data, forKey: "pebble.profileEditingBookmark")
      }
      result(true)
    }
  }

  private func restoreProfileEditing(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
      let path = args["profileDirectory"] as? String, path.hasPrefix("/") else {
      result(false)
      return
    }
    let expected = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
    guard FileManager.default.fileExists(atPath: expected.appendingPathComponent("db/pebble.db").path) else {
      result(false)
      return
    }
    if editingDirectory?.resolvingSymlinksInPath().path == expected.path { result(true); return }
    guard let data = UserDefaults.standard.data(forKey: "pebble.profileEditingBookmark") else {
      result(false)
      return
    }
    var stale = false
    guard let resolved = try? URL(
      resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil,
      bookmarkDataIsStale: &stale) else {
      result(false)
      return
    }
    guard resolved.resolvingSymlinksInPath().path == expected.path else {
      result(false)
      return
    }
    if editingDirectoryScoped { editingDirectory?.stopAccessingSecurityScopedResource() }
    editingDirectoryScoped = resolved.startAccessingSecurityScopedResource()
    editingDirectory = resolved
    if stale, let fresh = try? resolved.bookmarkData(
      options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
      UserDefaults.standard.set(fresh, forKey: "pebble.profileEditingBookmark")
    }
    result(true)
  }

  deinit {
    if editingDirectoryScoped { editingDirectory?.stopAccessingSecurityScopedResource() }
  }

  private func exportAttachment(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let sharing = call.method == "shareAttachment"
    guard !attachmentExportPending, !attachmentImportPending,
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
    if sharing {
      guard let view = contentView else {
        result(FlutterError(code: "attachment_unavailable", message: "Attachment could not be shared", details: nil))
        return
      }
      attachmentExportPending = true
      let share = AttachmentShare { [weak self] outcome in
        self?.attachmentExportPending = false
        self?.attachmentShare = nil
        result(outcome)
      }
      attachmentShare = share
      share.present(filename: filename, data: bytes.data, from: view)
      return
    }
    guard let profile = args["profileDirectory"] as? String, profile.hasPrefix("/") else {
      result(FlutterError(code: "attachment_unavailable", message: "Attachment could not be saved", details: nil))
      return
    }
    attachmentExportPending = true
    let panel = NSSavePanel()
    panel.nameFieldStringValue = filename
    panel.canCreateDirectories = true
    panel.isExtensionHidden = false
    panel.beginSheetModal(for: self) { [weak self] response in
      guard response == .OK, let destination = panel.url else {
        self?.attachmentExportPending = false
        result(false)
        return
      }
      guard !Self.isProtectedAttachmentDestination(destination, profileDirectory: profile) else {
        self?.attachmentExportPending = false
        result(FlutterError(code: "protected_destination", message: "Choose a destination outside the profile", details: nil))
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        let outcome: Any
        do {
          try bytes.data.write(to: destination, options: .atomic)
          outcome = true
        } catch {
          outcome = FlutterError(code: "attachment_unavailable", message: "Attachment could not be saved", details: nil)
        }
        DispatchQueue.main.async {
          self?.attachmentExportPending = false
          result(outcome)
        }
      }
    }
  }

  static func isProtectedAttachmentDestination(_ destination: URL, profileDirectory: String) -> Bool {
    // A new target does not exist yet, so resolve its existing parent first.
    let target = destination.deletingLastPathComponent().standardizedFileURL
      .resolvingSymlinksInPath().appendingPathComponent(destination.lastPathComponent)
      .resolvingSymlinksInPath().path
    let profile = URL(fileURLWithPath: profileDirectory, isDirectory: true)
      .standardizedFileURL.resolvingSymlinksInPath().path
    // Conservatively cover case-insensitive macOS volumes as well as symlinks.
    return profile == "/" || target.caseInsensitiveCompare(profile) == .orderedSame
      || target.lowercased().hasPrefix(profile.lowercased() + "/")
  }
}

final class AttachmentShare: NSObject, NSSharingServicePickerDelegate, NSSharingServiceDelegate {
  private var result: FlutterResult?
  private var directory: URL?
  private var picker: NSSharingServicePicker?
  private var service: NSSharingService?

  init(result: @escaping FlutterResult) {
    self.result = result
  }

  func present(filename: String, data: Data, from view: NSView) {
    do {
      let file = try prepareFile(filename: filename, data: data)
      let picker = NSSharingServicePicker(items: [file])
      self.picker = picker
      picker.delegate = self
      picker.show(relativeTo: NSRect(x: view.bounds.midX, y: view.bounds.minY, width: 1, height: 1),
        of: view, preferredEdge: .maxY)
    } catch {
      finish(FlutterError(code: "attachment_unavailable", message: "Attachment could not be shared", details: nil))
    }
  }

  func prepareFile(filename: String, data: Data) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("pebble-share-\(UUID().uuidString)", isDirectory: true)
    self.directory = directory
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    let file = directory.appendingPathComponent(filename)
    try data.write(to: file, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    return file
  }

  func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
    if service == nil { finish(false) }
  }

  func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker,
    delegateFor sharingService: NSSharingService) -> NSSharingServiceDelegate? {
    service = sharingService
    return self
  }

  func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
    finish(true)
  }

  func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
    let error = error as NSError
    if error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError {
      finish(false)
    } else {
      finish(FlutterError(code: "attachment_unavailable", message: "Attachment could not be shared", details: nil))
    }
  }

  private func finish(_ outcome: Any) {
    guard let result else { return }
    self.result = nil
    picker?.delegate = nil
    picker = nil
    service?.delegate = nil
    service = nil
    if let directory { try? FileManager.default.removeItem(at: directory) }
    directory = nil
    result(outcome)
  }

  deinit {
    if let directory { try? FileManager.default.removeItem(at: directory) }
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
