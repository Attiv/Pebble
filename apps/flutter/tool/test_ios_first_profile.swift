// Host-only regression test: compile this and ios/Runner/FirstRunProfile.swift
// with swiftc on macOS, then run the binary with FINAL_SCHEMA.sql as its argument.
import Foundation
import SQLite3

@main
struct FirstRunProfileChecks {
  enum Failure: Error { case check(String) }
  static func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure.check(message) }
  }
  static func main() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: base, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: base) }
    let group = base.appendingPathComponent("group", isDirectory: true)
    let old = base.appendingPathComponent("legacy", isDirectory: true)
    try fm.createDirectory(at: group.appendingPathComponent("Library"), withIntermediateDirectories: true)
    let schema = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
    try require(FirstRunProfile.available(group: group, legacy: old), "fresh group must offer setup")
    try require(!fm.fileExists(atPath: group.appendingPathComponent("db").path), "probe must be read-only")
    do {
      try FirstRunProfile.create(group: group, legacy: old, schema: "INVALID SQL")
      throw Failure.check("bad schema unexpectedly succeeded")
    } catch is CocoaError { }
    try require(FirstRunProfile.available(group: group, legacy: old), "failed schema must leave clean group")
    try fm.createDirectory(at: old.appendingPathComponent("db"), withIntermediateDirectories: true)
    try require(!FirstRunProfile.available(group: group, legacy: old), "partial legacy profile must be protected")
    try fm.removeItem(at: old)
    try FirstRunProfile.create(group: group, legacy: old, schema: schema)
    let idFile = group.appendingPathComponent("profile-id")
    let id = try String(contentsOf: idFile, encoding: .utf8)
    try require(UUID(uuidString: id) != nil, "invalid profile identity")
    let file = group.appendingPathComponent("db/pebble.db")
    var db: OpaquePointer?
    try require(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, "database missing")
    defer { sqlite3_close(db) }
    func scalar(_ sql: String) throws -> Int {
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      try require(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, "cannot open schema")
      try require(sqlite3_step(stmt) == SQLITE_ROW, "missing row")
      return Int(sqlite3_column_int(stmt, 0))
    }
    try require(try scalar("PRAGMA user_version") == 20, "incorrect user_version")
    try require(try scalar("SELECT count(*) FROM accounts") == 0, "mailbox not initially empty")
    try require(!FirstRunProfile.available(group: group, legacy: old), "established db exposed setup")
    do {
      try FirstRunProfile.create(group: group, legacy: old, schema: schema)
      throw Failure.check("existing profile replaced")
    } catch is CocoaError { }
    try require(try String(contentsOf: idFile, encoding: .utf8) == id, "identity changed")

    // Recreate the recoverable interruption after identity publication, before db publication.
    let interrupted = base.appendingPathComponent("interrupted")
    let stage = interrupted.appendingPathComponent(".pebble-first-run-v1")
    try fm.createDirectory(at: stage, withIntermediateDirectories: true)
    try fm.copyItem(at: group.appendingPathComponent("db"), to: stage.appendingPathComponent("db"))
    try fm.copyItem(at: idFile, to: stage.appendingPathComponent("profile-id"))
    try fm.linkItem(at: stage.appendingPathComponent("profile-id"), to: interrupted.appendingPathComponent("profile-id"))
    try require(FirstRunProfile.available(group: interrupted, legacy: old), "owned interruption not recoverable")
    try FirstRunProfile.create(group: interrupted, legacy: old, schema: schema)
    try require(fm.fileExists(atPath: interrupted.appendingPathComponent("db/pebble.db").path), "resume failed")
    let foreign = base.appendingPathComponent("foreign")
    try fm.createDirectory(at: foreign, withIntermediateDirectories: false)
    try fm.createSymbolicLink(at: foreign.appendingPathComponent(".pebble-first-run-v1"),
                              withDestinationURL: group)
    try require(!FirstRunProfile.available(group: foreign, legacy: old), "linked staging data must be refused")
    let damaged = base.appendingPathComponent("damaged")
    try fm.createDirectory(at: damaged, withIntermediateDirectories: false)
    try Data(id.utf8).write(to: damaged.appendingPathComponent("profile-id"))
    try require(!FirstRunProfile.available(group: damaged, legacy: old), "partial current profile not protected")
    print("PASS: first run, read-only probe, transaction failure, version, empty mailbox, legacy/partial protection, no overwrite, interrupted setup recovery")
  }
}
