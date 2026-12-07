import Cocoa
import FlutterMacOS
import ServiceManagement
import Testing
import UserNotifications
@testable import pebble

struct RunnerTests {

  @MainActor @Test func missingStartupTrayShowsTheWindowAndIgnoresLateHiding() {
    let window = MainFlutterWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
      styleMask: [.titled], backing: .buffered, defer: true)
    defer { window.orderOut(nil) }
    #expect(!window.completeStartupVisibility(hidden: true))
    #expect(window.isVisible)
    #expect(window.completeStartupVisibility(hidden: true))
    #expect(window.isVisible)
  }

  @MainActor @Test func externalWindowActivationWinsOverLateStartupHiding() {
    let window = MainFlutterWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
      styleMask: [.titled], backing: .buffered, defer: true)
    defer { window.orderOut(nil) }
    window.showForExternalActivation()
    #expect(window.completeStartupVisibility(hidden: true))
    #expect(window.isVisible)
  }

  @Test func attachmentOpenPolicyRejectsProgramsWebContentAndPaths() {
    for name in ["report.PDF", "项目.txt", "photo.heic", "data.json"] {
      #expect(MainFlutterWindow.canOpenAttachmentFilename(name))
    }
    for name in ["", "pdf", ".pdf", "../a.pdf", "a/b.pdf", "a\\b.pdf", "bad\n.pdf",
      "run.command", "run.sh", "app.apk", "app.exe", "run.desktop", "page.html", "image.svg", "archive.zip", "report.pdf.exe"] {
      #expect(!MainFlutterWindow.canOpenAttachmentFilename(name))
    }
  }

  @Test func loginItemStatusDistinguishesApprovalFromEnabled() {
    if #available(macOS 13.0, *) {
      #expect(LoginItemSettings.statusName(.notRegistered) == "notRegistered")
      #expect(LoginItemSettings.statusName(.enabled) == "enabled")
      #expect(LoginItemSettings.statusName(.requiresApproval) == "requiresApproval")
      #expect(LoginItemSettings.statusName(.requiresApproval) != "enabled")
      #expect(LoginItemSettings.statusName(.notFound) == "notFound")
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


  @MainActor @Test func attachmentShareStagesPrivateBytesAndCleansUpEachOutcomeOnce() throws {
    for outcome in ["shared", "cancelled", "failed"] {
      var outcomes = [Any?]()
      let share = AttachmentShare { outcomes.append($0) }
      let data = Data("Synthetic attachment".utf8)
      let file = try share.prepareFile(filename: "fixture.txt", data: data)
      let directory = file.deletingLastPathComponent()
      #expect(try Data(contentsOf: file) == data)
      #expect(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
      #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
      let picker = NSSharingServicePicker(items: [file])
      let service = NSSharingService(title: "Fixture", image: NSImage(), alternateImage: nil, handler: {})
      if outcome == "shared" {
        share.sharingService(service, didShareItems: [file])
        #expect(outcomes.first! as? Bool == true)
      } else if outcome == "cancelled" {
        share.sharingServicePicker(picker, didChoose: nil)
        #expect(outcomes.first! as? Bool == false)
      } else {
        share.sharingService(service, didFailToShareItems: [file], error: CocoaError(.fileReadUnknown))
        #expect(outcomes.first! is FlutterError)
      }
      share.sharingServicePicker(picker, didChoose: nil)
      #expect(outcomes.count == 1)
      #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
  }

  @MainActor @Test func unfinishedAttachmentShareStagingIsRemovedOnRelease() throws {
    var share: AttachmentShare? = AttachmentShare { _ in }
    let file = try share!.prepareFile(filename: "fixture.txt", data: Data())
    share = nil
    #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
  }

  @Test func attachmentExportCannotOverwriteTheProfile() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let profile = directory.appendingPathComponent("profile")
    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: profile)
    for target in [profile, profile.appendingPathComponent("db/pebble.db"), alias.appendingPathComponent("copy.txt"),
      directory.appendingPathComponent("PROFILE/db/pebble.db")] {
      #expect(MainFlutterWindow.isProtectedAttachmentDestination(target, profileDirectory: profile.path))
    }
    #expect(!MainFlutterWindow.isProtectedAttachmentDestination(
      directory.appendingPathComponent("profile-other/report.pdf"), profileDirectory: profile.path))
  }

}
