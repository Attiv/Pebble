import Darwin
import Foundation
import SQLite3

/// Explicit first-run setup in the App Group only. Reads and upgrades never
/// create a store. Publish a complete database directory without replacing
/// anything, including when recovering an interrupted setup.
enum FirstRunProfile {
  private static let fm = FileManager.default
  private static let pendingName = ".pebble-first-run-v1"
  private static let systemEntries: Set<String> = [
    ".com.apple.mobile_container_manager.metadata.plist", "Library", "SystemData",
  ]

  private static func entries(_ dir: URL) throws -> Set<String> {
    Set(try fm.contentsOfDirectory(atPath: dir.path))
  }

  private static func missing(_ error: Error) -> Bool {
    let e = error as NSError
    return e.domain == NSCocoaErrorDomain &&
      [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(e.code)
  }

  private static func matchingIDs(_ root: URL, _ pending: URL) -> Bool {
    let a = try? fm.attributesOfItem(atPath: root.appendingPathComponent("profile-id").path)
    let b = try? fm.attributesOfItem(atPath: pending.appendingPathComponent("profile-id").path)
    guard let inode = a?[.systemFileNumber] as? NSNumber,
      let device = a?[.systemNumber] as? NSNumber,
      a?[.type] as? FileAttributeType == .typeRegular,
      b?[.type] as? FileAttributeType == .typeRegular else { return false }
    return inode == b?[.systemFileNumber] as? NSNumber && device == b?[.systemNumber] as? NSNumber
  }

  private static func intactPending(_ stage: URL) throws -> Bool {
    func type(_ url: URL) throws -> FileAttributeType? {
      try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
    }
    let id = stage.appendingPathComponent("profile-id")
    let dir = stage.appendingPathComponent("db")
    let file = dir.appendingPathComponent("pebble.db")
    guard try type(stage) == .typeDirectory, try entries(stage) == ["profile-id", "db"],
      try type(id) == .typeRegular,
      try (fm.attributesOfItem(atPath: id.path)[.size] as? NSNumber)?.intValue == 36,
      UUID(uuidString: try String(contentsOf: id, encoding: .utf8)) != nil,
      try type(dir) == .typeDirectory, try entries(dir) == ["pebble.db"],
      try type(file) == .typeRegular else { return false }
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    let check = "SELECT user_version FROM pragma_user_version WHERE NOT EXISTS (SELECT 1 FROM accounts)"
    return sqlite3_prepare_v2(db, check, -1, &statement, nil) == SQLITE_OK &&
      sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) == 20
  }

  static func available(group: URL, legacy: URL) -> Bool {
    do {
      do { if !(try entries(legacy)).isEmpty { return false } }
      catch { if !missing(error) { return false } }
      let extra = try entries(group).subtracting(systemEntries)
      if extra.isEmpty { return true }
      let p = group.appendingPathComponent(pendingName, isDirectory: true)
      guard extra == [pendingName] || (extra == [pendingName, "profile-id"] && matchingIDs(group, p))
      else { return false }
      return try intactPending(p)
    } catch { return false } // Missing entitlement, protected/partial profile, or other IO failure.
  }

  // macOS/iOS atomic no-replace rename, including for a directory.
  private static func publish(_ source: URL, to destination: URL) throws {
    guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
  }

  static func create(group: URL, legacy: URL, schema: String) throws {
    guard available(group: group, legacy: legacy) else { throw CocoaError(.fileWriteFileExists) }
    let p = group.appendingPathComponent(pendingName, isDirectory: true)
    if !(try entries(group)).contains(pendingName) {
      let scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                               appropriateFor: group, create: true)
      defer { try? fm.removeItem(at: scratch) }
      let stage = scratch.appendingPathComponent("profile", isDirectory: true)
      let dbDir = stage.appendingPathComponent("db", isDirectory: true)
      try fm.createDirectory(at: dbDir, withIntermediateDirectories: true)
      let id = UUID().uuidString.lowercased()
      try Data(id.utf8).write(to: stage.appendingPathComponent("profile-id"), options: .withoutOverwriting)
      let file = dbDir.appendingPathComponent("pebble.db")
      var db: OpaquePointer?
      guard sqlite3_open(file.path, &db) == SQLITE_OK else {
        sqlite3_close(db); throw CocoaError(.fileWriteUnknown)
      }
      let sql = "BEGIN;\n" + schema + "\nPRAGMA user_version = 20;\nCOMMIT;"
      let rc = sqlite3_exec(db, sql, nil, nil, nil)
      let close = sqlite3_close(db)
      guard rc == SQLITE_OK, close == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
      try publish(stage, to: p)
    }
    guard available(group: group, legacy: legacy) else { throw CocoaError(.fileWriteFileExists) }
    if !matchingIDs(group, p) {
      try fm.linkItem(at: p.appendingPathComponent("profile-id"), to: group.appendingPathComponent("profile-id"))
    }
    try publish(p.appendingPathComponent("db", isDirectory: true),
                to: group.appendingPathComponent("db", isDirectory: true))
    // Only our now-redundant link and empty staging folder remain.
    try? fm.removeItem(at: p.appendingPathComponent("profile-id"))
    _ = rmdir(p.path)
  }
}
