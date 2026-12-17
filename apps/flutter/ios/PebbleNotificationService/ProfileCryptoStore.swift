import Foundation
import SQLite3
import CryptoKit

struct WakeupError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

final class SqliteDb {
    private var handle: OpaquePointer?
    private final class QueryDeadline {
        let uptime:UInt64
        init(_ ms:UInt64) { uptime=DispatchTime.now().uptimeNanoseconds+ms*1_000_000 }
    }
    private var deadline:QueryDeadline?

    init(path: String, readOnly: Bool = false, busyMilliseconds: Int32 = 5000,
         maxQueryMilliseconds:UInt64? = nil) throws {
        var db: OpaquePointer?
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            let text = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db { sqlite3_close(db) }
            throw WakeupError("Existing profile database could not be opened: \(text)")
        }
        handle = db
        sqlite3_busy_timeout(db, busyMilliseconds)
        if let maxQueryMilliseconds {
            let limit=QueryDeadline(maxQueryMilliseconds);deadline=limit
            sqlite3_progress_handler(db,2048,{ raw in
                guard let raw else{return 1}
                let stop=Unmanaged<QueryDeadline>.fromOpaque(raw).takeUnretainedValue()
                return DispatchTime.now().uptimeNanoseconds>=stop.uptime ? 1 : 0
            },Unmanaged.passUnretained(limit).toOpaque())
        }
        do {
            try exec("PRAGMA foreign_keys = ON")
            if !readOnly { try exec("PRAGMA synchronous = NORMAL") }
        } catch {
            sqlite3_close(db);handle=nil;throw error
        }
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    func exec(_ sql: String) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw WakeupError("SQL prepare failed: \(lastError())")
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw WakeupError("SQL step failed: \(lastError())")
        }
    }

    /// Runs a query; bindings are bound in order (String, Int, Data or nil).
    func query(_ sql: String, _ bindings: [Any?]) throws -> [[Any?]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw WakeupError("SQL prepare failed: \(lastError())")
        }
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, bindings)
        var rows: [[Any?]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw WakeupError("SQL step failed: \(lastError())")
            }
            var row: [Any?] = []
            for i in 0..<sqlite3_column_count(stmt) {
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER:
                    row.append(Int(sqlite3_column_int64(stmt, i)))
                case SQLITE_TEXT:
                    row.append(String(cString: sqlite3_column_text(stmt, i)))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(stmt, i))
                    if let bytes = sqlite3_column_blob(stmt, i), count > 0 {
                        row.append(Data(bytes: bytes, count: count))
                    } else {
                        row.append(Data())
                    }
                default:
                    row.append(nil)
                }
            }
            rows.append(row)
        }
        return rows
    }

    func run(_ sql: String, _ bindings: [Any?]) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw WakeupError("SQL prepare failed: \(lastError())")
        }
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, bindings)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw WakeupError("SQL step failed: \(lastError())")
        }
    }

    private func bind(_ stmt: OpaquePointer?, _ bindings: [Any?]) throws {
        for (index, value) in bindings.enumerated() {
            let position = Int32(index + 1)
            let rc: Int32
            switch value {
            case nil:
                rc = sqlite3_bind_null(stmt, position)
            case let text as String:
                rc = sqlite3_bind_text(stmt, position, text, -1, SQLITE_TRANSIENT)
            case let number as Int:
                rc = sqlite3_bind_int64(stmt, position, Int64(number))
            case let data as Data:
                rc = data.withUnsafeBytes { buffer in
                    sqlite3_bind_blob(stmt, position, buffer.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
                }
            default:
                rc = SQLITE_MISUSE
            }
            guard rc == SQLITE_OK else {
                throw WakeupError("SQL bind failed: \(lastError())")
            }
        }
    }

    private func lastError() -> String {
        guard let handle else { return "database closed" }
        return String(cString: sqlite3_errmsg(handle))
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Crypto (CRYPTO_FORMAT.md envelope + legacy AES-GCM)

enum PebbleCrypto {
    static func fromKeyHex(_ hex: String) throws -> SymmetricKey {
        guard let bytes = hexDecode(hex), bytes.count == 32 else {
            throw WakeupError("Invalid profile key")
        }
        return SymmetricKey(data: Data(bytes))
    }

    static func hexDecode(_ hex: String) -> [UInt8]? {
        guard hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    /// decrypt_for: v1 envelope when the magic header is present (any
    /// failure is final), legacy nonce-prefixed form otherwise.
    static func decryptFor(key: SymmetricKey, purpose: String, recordId: String, data: Data) throws -> Data {
        let bytes = [UInt8](data)
        let magic: [UInt8] = [0x50, 0x45, 0x42, 0x42, 0x4C, 0x45, 0x00] // "PEBBLE\0"
        if bytes.count >= magic.count, Array(bytes[0..<magic.count]) == magic {
            guard bytes.count >= 8, bytes[7] == 1 else {
                throw WakeupError("Unsupported encrypted data version")
            }
            guard bytes.count > 8 + 12 + 16 else {
                throw WakeupError("Encrypted data is too short")
            }
            let header = Array(bytes[0..<8])
            let nonce = Array(bytes[8..<20])
            let sealed = Array(bytes[20...])
            let aad = header + contextAad(purpose: purpose, recordId: recordId)
            return try openGcm(key: key, nonce: nonce, sealed: sealed, aad: aad)
        }
        guard bytes.count > 12 + 16 else {
            throw WakeupError("Encrypted data is too short")
        }
        let nonce = Array(bytes[0..<12])
        let sealed = Array(bytes[12...])
        return try openGcm(key: key, nonce: nonce, sealed: sealed, aad: [])
    }

    static func encryptFor(key: SymmetricKey, purpose: String, recordId: String, data: Data) throws -> Data {
        let header: [UInt8] = [80,69,66,66,76,69,0,1]
        let box = try AES.GCM.seal(data, using: key, authenticating: Data(header + contextAad(purpose: purpose, recordId: recordId)))
        guard let sealed = box.combined else { throw WakeupError("Cannot protect credential") }
        return Data(header) + sealed
    }
    private static func contextAad(purpose: String, recordId: String) -> [UInt8] {
        var aad: [UInt8] = []
        aad.append(contentsOf: [UInt8]("pebble.crypto.context.v1".utf8))
        aad.append(0)
        let purposeBytes = [UInt8](purpose.utf8)
        let recordBytes = [UInt8](recordId.utf8)
        aad.append(contentsOf: u64be(purposeBytes.count))
        aad.append(contentsOf: purposeBytes)
        aad.append(contentsOf: u64be(recordBytes.count))
        aad.append(contentsOf: recordBytes)
        return aad
    }

    private static func u64be(_ value: Int) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> (56 - 8 * $0)) }
    }

    private static func openGcm(key: SymmetricKey, nonce: [UInt8], sealed: [UInt8], aad: [UInt8]) throws -> Data {
        guard sealed.count >= 16 else {
            throw WakeupError("Encrypted data is too short")
        }
        let ciphertext = Array(sealed[0..<(sealed.count - 16)])
        let tag = Array(sealed[(sealed.count - 16)...])
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: Data(nonce)),
                ciphertext: ciphertext,
                tag: tag)
            return try AES.GCM.open(box, using: key, authenticating: Data(aad))
        } catch {
            throw WakeupError("Encrypted data could not be decrypted")
        }
    }
}

