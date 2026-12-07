import Foundation
import CryptoKit
import SQLite3

/// Pure-Swift background wakeup sync for the notification service
/// extension; replaces the Rust `pebble-nse` library (crates/pebble-nse)
/// with the same contract and semantics:
///
/// - The shared profile database is opened only after the profile
///   writer lease (`.pebble-client.lock`, flock) is held, so a running
///   main client is never raced.
/// - Up to 5 recent inbox messages are fetched per wakeup, stored into
///   the shared WAL SQLite database and flagged in `search_pending`
///   for the main app to index on its next launch.
/// - Global mail rules are evaluated exactly like the Rust rule engine
///   (crates/pebble-rules); MarkRead/Archive suppress the notification
///   candidate, the newest remaining candidate fills the result.
///
/// Deviations from the Rust implementation: message rows keep a NULL
/// thread_id (as the Rust NSE did); the Gmail fetch reads `format=raw`
/// and parses MIME locally instead of the provider's JSON mapping;
/// IMAP/POP3 run over POSIX sockets with SecureTransport for TLS and
/// STARTTLS. Proxy settings stored in auth blobs are ignored.

struct WakeupSyncResult {
    var ok: Bool
    var shouldNotify: Bool
    var accountId: String
    var messageId: String?
    var senderName: String?
    var senderAddress: String?
    var subject: String?
    var snippet: String?
    var newCount: Int
    var totalUnread: Int
    var error: String?

    static func failure(accountId: String, _ message: String) -> WakeupSyncResult {
        WakeupSyncResult(
            ok: false, shouldNotify: false, accountId: accountId,
            messageId: nil, senderName: nil, senderAddress: nil,
            subject: nil, snippet: nil, newCount: 0, totalUnread: 0,
            error: message)
    }
}

struct WakeupError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private let maxFetchMessages = 5
private let authDataPurpose = "accounts.auth_data"

// MARK: - Profile writer lease (flock on .pebble-client.lock)

private final class WriterLease {
    private var fd: Int32 = -1

    static func acquire(profileDir: String) throws -> WriterLease {
        let lease = WriterLease()
        let path = (profileDir as NSString).appendingPathComponent(".pebble-client.lock")
        // Create the file first (it is never deleted), then flock it.
        let created = open(path, O_CREAT | O_RDWR, 0o644)
        guard created >= 0 else {
            throw WakeupError("Background push sync could not acquire the profile writer lease")
        }
        if flock(created, LOCK_EX | LOCK_NB) != 0 {
            close(created)
            throw WakeupError("Background push sync could not acquire the profile writer lease")
        }
        lease.fd = created
        return lease
    }

    deinit {
        if fd >= 0 {
            flock(fd, LOCK_UN)
            close(fd)
        }
    }
}

// MARK: - Minimal SQLite wrapper

private final class SqliteDb {
    private var handle: OpaquePointer?

    init(path: String) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            let text = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db { sqlite3_close(db) }
            throw WakeupError("Existing profile database could not be opened: \(text)")
        }
        handle = db
        sqlite3_busy_timeout(db, 5000)
        try exec("PRAGMA foreign_keys = ON")
        try exec("PRAGMA synchronous = NORMAL")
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

private enum PebbleCrypto {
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

// MARK: - Message model

private struct MailAddress {
    var name: String?
    var address: String
}

private struct ParsedMail {
    var messageIdHeader: String?
    var inReplyTo: String?
    var referencesHeader: String?
    var subject: String = ""
    var snippet: String = ""
    var fromAddress: String = ""
    var fromName: String = ""
    var toList: [MailAddress] = []
    var ccList: [MailAddress] = []
    var bccList: [MailAddress] = []
    var bodyText: String = ""
    var bodyHtml: String = ""
    var hasAttachments: Bool = false
    var date: Int = 0
}

private struct WakeupMessage {
    var id: String
    var accountId: String
    var remoteId: String
    var parsed: ParsedMail
    var isRead: Bool
}

private func newUuid() -> String { UUID().uuidString.lowercased() }

private func nowSeconds() -> Int { Int(Date().timeIntervalSince1970) }

// MARK: - Snippet (port of pebble-core snippet.rs via snippet.dart)

private func makeSnippet(_ text: String) -> String {
    let normalized = text
        .components(separatedBy: CharacterSet.whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
    if normalized.count > 200 {
        return String(normalized.prefix(200)) + "..."
    }
    return normalized
}

private func stripHtmlForSnippet(_ html: String) -> String {
    var cleaned = html
    for tag in ["<style", "<script"] {
        let closeTag = "</" + String(tag.dropFirst())
        var output = ""
        var rest = cleaned[...]
        while let start = rest.lowercased().range(of: tag) {
            output += rest[..<start.lowerBound]
            let tail = rest[start.lowerBound...]
            if let end = tail.lowercased().range(of: closeTag) {
                let after = tail[end.upperBound...]
                if let gt = after.firstIndex(of: ">") {
                    rest = after[after.index(after: gt)...]
                } else {
                    rest = tail[end.upperBound...]
                }
            } else {
                rest = ""
                break
            }
        }
        output += rest
        cleaned = output
    }
    var result = ""
    var inTag = false
    for ch in cleaned {
        if ch == "<" {
            inTag = true
        } else if ch == ">" {
            inTag = false
            result.append(" ")
        } else if !inTag {
            result.append(ch)
        }
    }
    return result
        .replacingOccurrences(of: "&amp;", with: "&")
        .replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&#39;", with: "'")
        .replacingOccurrences(of: "&nbsp;", with: " ")
}

private func buildSnippet(bodyText: String, bodyHtml: String) -> String {
    let clean = stripHtmlForSnippet(bodyText)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if clean.isEmpty, !bodyHtml.isEmpty {
        return makeSnippet(stripHtmlForSnippet(bodyHtml))
    }
    return makeSnippet(clean)
}

// MARK: - MIME parsing (compact; mirrors the fields parse_raw_email fills)

private func stringEncoding(forCharset charset: String?) -> String.Encoding {
    guard let charset, !charset.isEmpty else { return .utf8 }
    let cfEncoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
    if cfEncoding == kCFStringEncodingInvalidId { return .utf8 }
    return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
}

private func decodeBytes(_ data: Data, charset: String?) -> String {
    let encoding = stringEncoding(forCharset: charset)
    if let text = String(data: data, encoding: encoding) { return text }
    return String(decoding: data, as: UTF8.self)
}

private func decodeEncodedWord(charset: String, encoding: String, text: String) -> String {
    let bytes: Data?
    if encoding.uppercased() == "B" {
        bytes = Data(base64Encoded: text)
    } else {
        // Q-encoding: '_' is a space, =XX is a hex byte.
        var out: [UInt8] = []
        let raw = [UInt8](text.utf8)
        var i = 0
        while i < raw.count {
            if raw[i] == 0x5F { // '_'
                out.append(0x20)
                i += 1
            } else if raw[i] == 0x3D, i + 2 < raw.count,
                      let hi = hexValue(raw[i + 1]), let lo = hexValue(raw[i + 2]) {
                out.append(UInt8(hi * 16 + lo))
                i += 3
            } else {
                out.append(raw[i])
                i += 1
            }
        }
        bytes = Data(out)
    }
    guard let bytes else { return text }
    return decodeBytes(bytes, charset: charset)
}

private func hexValue(_ byte: UInt8) -> Int? {
    switch byte {
    case 0x30...0x39: return Int(byte - 0x30)
    case 0x41...0x46: return Int(byte - 0x41) + 10
    case 0x61...0x66: return Int(byte - 0x61) + 10
    default: return nil
    }
}

private func decode2047(_ value: String) -> String {
    guard value.contains("=?") else { return value }
    var result = ""
    var rest = Substring(value)
    while let start = rest.range(of: "=?") {
        result += rest[..<start.lowerBound]
        let tail = rest[start.lowerBound...]
        guard let end = tail.range(of: "?=", range: tail.index(tail.startIndex, offsetBy: 2)..<tail.endIndex) else {
            result += tail
            rest = ""
            break
        }
        let word = tail[tail.startIndex..<end.upperBound]
        let inner = word.dropFirst(2).dropLast(2)
        let parts = inner.split(separator: "?", maxSplits: 2, omittingEmptySubsequences: false)
        if parts.count == 3 {
            result += decodeEncodedWord(
                charset: String(parts[0]), encoding: String(parts[1]), text: String(parts[2]))
        } else {
            result += word
        }
        rest = tail[end.upperBound...]
        // Whitespace between adjacent encoded words is dropped (RFC 2047).
        if rest.hasPrefix(" ") || rest.hasPrefix("\t") {
            let trimmed = rest.drop(while: { $0 == " " || $0 == "\t" })
            if !trimmed.hasPrefix("=?") {
                result += " "
            }
            rest = trimmed
        }
    }
    result += rest
    return result
}

private func splitHeaderBody(_ data: Data) -> (headers: String, body: Data) {
    let bytes = [UInt8](data)
    func findSeparator(_ separator: [UInt8]) -> Int? {
        guard bytes.count >= separator.count else { return nil }
        for i in 0...(bytes.count - separator.count) {
            if Array(bytes[i..<(i + separator.count)]) == separator { return i }
        }
        return nil
    }
    if let at = findSeparator([0x0D, 0x0A, 0x0D, 0x0A]) {
        return (decodeBytes(Data(bytes[0..<at]), charset: nil),
                Data(bytes[(at + 4)...]))
    }
    if let at = findSeparator([0x0A, 0x0A]) {
        return (decodeBytes(Data(bytes[0..<at]), charset: nil),
                Data(bytes[(at + 2)...]))
    }
    return (decodeBytes(data, charset: nil), Data())
}

private func parseHeaders(_ text: String) -> [(name: String, value: String)] {
    var headers: [(String, String)] = []
    for rawLine in text.components(separatedBy: "\n") {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.hasPrefix(" ") || line.hasPrefix("\t") {
            if !headers.isEmpty {
                headers[headers.count - 1].1 += " " + line.trimmingCharacters(in: .whitespaces)
            }
            continue
        }
        guard let colon = line.firstIndex(of: ":") else { continue }
        let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        headers.append((name, value))
    }
    return headers
}

private func headerValue(_ headers: [(name: String, value: String)], _ name: String) -> String? {
    headers.first(where: { $0.name == name })?.value
}

private func parseContentType(_ value: String?) -> (type: String, params: [String: String]) {
    guard let value else { return ("text/plain", [:]) }
    let segments = value.split(separator: ";", omittingEmptySubsequences: false)
    let type = (segments.first.map { String($0) } ?? "text/plain")
        .trimmingCharacters(in: .whitespaces).lowercased()
    var params: [String: String] = [:]
    for segment in segments.dropFirst() {
        guard let eq = segment.firstIndex(of: "=") else { continue }
        let key = segment[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
        var val = segment[segment.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
            val = String(val.dropFirst().dropLast())
        }
        params[key] = val
    }
    return (type.isEmpty ? "text/plain" : type, params)
}

private func decodeTransfer(_ data: Data, encoding: String?) -> Data {
    switch (encoding ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
    case "base64":
        let text = String(decoding: data, as: UTF8.self)
            .components(separatedBy: CharacterSet.whitespacesAndNewlines).joined()
        return Data(base64Encoded: text) ?? Data()
    case "quoted-printable":
        let raw = [UInt8](data)
        var out: [UInt8] = []
        var i = 0
        while i < raw.count {
            if raw[i] == 0x3D { // '='
                if i + 2 < raw.count, let hi = hexValue(raw[i + 1]), let lo = hexValue(raw[i + 2]) {
                    out.append(UInt8(hi * 16 + lo))
                    i += 3
                } else if i + 2 < raw.count, raw[i + 1] == 0x0D, raw[i + 2] == 0x0A {
                    i += 3 // soft break
                } else if i + 1 < raw.count, raw[i + 1] == 0x0A {
                    i += 2 // soft break
                } else {
                    i += 1
                }
            } else {
                out.append(raw[i])
                i += 1
            }
        }
        return Data(out)
    default:
        return data
    }
}

private func splitAddressList(_ value: String) -> [String] {
    var parts: [String] = []
    var current = ""
    var inQuotes = false
    var angleDepth = 0
    for ch in value {
        if ch == "\"" { inQuotes.toggle() }
        if !inQuotes {
            if ch == "<" { angleDepth += 1 }
            if ch == ">" { angleDepth = max(0, angleDepth - 1) }
            if ch == "," && angleDepth == 0 {
                parts.append(current)
                current = ""
                continue
            }
        }
        current.append(ch)
    }
    if !current.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(current) }
    return parts
}

private func parseAddresses(_ value: String?) -> [MailAddress] {
    guard let value else { return [] }
    return splitAddressList(value).compactMap { token in
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let open = trimmed.firstIndex(of: "<"), let close = trimmed.firstIndex(of: ">"), open < close {
            let address = String(trimmed[trimmed.index(after: open)..<close])
                .trimmingCharacters(in: .whitespaces)
            var name = trimmed[..<open].trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("\"") && name.hasSuffix("\"") && name.count >= 2 {
                name = String(name.dropFirst().dropLast())
            }
            let decoded = decode2047(name)
            return MailAddress(name: decoded.isEmpty ? nil : decoded, address: address)
        }
        return MailAddress(name: nil, address: trimmed)
    }
}

private func parseDateHeader(_ value: String?) -> Int {
    guard var text = value else { return 0 }
    // Strip comments, then normalize named zones the formatter rejects.
    while let open = text.firstIndex(of: "("), let close = text.firstIndex(of: ")"), open < close {
        text.removeSubrange(open...close)
    }
    for zone in ["GMT", "UTC", "UT", "Z"] {
        text = text.replacingOccurrences(of: " \(zone)", with: " +0000")
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    for format in [
        "EEE, dd MMM yyyy HH:mm:ss Z",
        "dd MMM yyyy HH:mm:ss Z",
        "EEE, dd MMM yy HH:mm:ss Z",
        "dd MMM yy HH:mm:ss Z",
        "EEE, dd MMM yyyy HH:mm Z",
        "dd MMM yyyy HH:mm Z",
    ] {
        formatter.dateFormat = format
        if let date = formatter.date(from: text.trimmingCharacters(in: .whitespaces)) {
            return Int(date.timeIntervalSince1970)
        }
    }
    return 0
}

private final class MimeAccumulator {
    var textPlain: String?
    var html: String?
    var hasAttachments = false
}

private func walkMime(data: Data, headers: [(name: String, value: String)], into acc: MimeAccumulator) {
    let (contentType, params) = parseContentType(headerValue(headers, "content-type"))
    let disposition = (headerValue(headers, "content-disposition") ?? "").lowercased()
    let (_, body) = splitHeaderBody(data)
    if contentType.hasPrefix("multipart/") {
        guard let boundary = params["boundary"], !boundary.isEmpty else { return }
        let delimiter = "--" + boundary
        let text = String(decoding: body, as: UTF8.self)
        for chunk in text.components(separatedBy: delimiter).dropFirst() {
            if chunk.hasPrefix("--") { break } // closing delimiter
            var part = chunk
            if part.hasPrefix("\r\n") { part = String(part.dropFirst(2)) }
            else if part.hasPrefix("\n") { part = String(part.dropFirst()) }
            if part.hasSuffix("\r\n") { part = String(part.dropLast(2)) }
            else if part.hasSuffix("\n") { part = String(part.dropLast()) }
            let (partHeaders, _) = splitHeaderBody(Data(part.utf8))
            walkMime(data: Data(part.utf8), headers: parseHeaders(partHeaders), into: acc)
        }
        return
    }
    let isAttachment = disposition.hasPrefix("attachment")
        || params["filename"] != nil || params["name"] != nil
    if contentType == "message/rfc822" && !isAttachment {
        let (innerHeaders, _) = splitHeaderBody(body)
        walkMime(data: body, headers: parseHeaders(innerHeaders), into: acc)
        return
    }
    if isAttachment {
        acc.hasAttachments = true
        return
    }
    let decoded = decodeTransfer(body, encoding: headerValue(headers, "content-transfer-encoding"))
    if contentType == "text/plain" {
        if acc.textPlain == nil {
            acc.textPlain = decodeBytes(decoded, charset: params["charset"])
        }
    } else if contentType == "text/html" {
        if acc.html == nil {
            acc.html = decodeBytes(decoded, charset: params["charset"])
        }
    } else if contentType != "text/plain" {
        acc.hasAttachments = true
    }
}

private func parseRawEmail(_ data: Data) -> ParsedMail {
    let (headerText, _) = splitHeaderBody(data)
    let headers = parseHeaders(headerText)
    var mail = ParsedMail()
    mail.messageIdHeader = headerValue(headers, "message-id")
    mail.inReplyTo = headerValue(headers, "in-reply-to")
    mail.referencesHeader = headerValue(headers, "references")
    mail.subject = decode2047(headerValue(headers, "subject") ?? "")
    let from = parseAddresses(headerValue(headers, "from"))
    if let first = from.first {
        mail.fromAddress = first.address
        mail.fromName = first.name ?? ""
    }
    mail.toList = parseAddresses(headerValue(headers, "to"))
    mail.ccList = parseAddresses(headerValue(headers, "cc"))
    mail.bccList = parseAddresses(headerValue(headers, "bcc"))
    mail.date = parseDateHeader(headerValue(headers, "date"))
    let acc = MimeAccumulator()
    walkMime(data: data, headers: headers, into: acc)
    mail.bodyText = acc.textPlain ?? ""
    mail.bodyHtml = acc.html ?? ""
    mail.hasAttachments = acc.hasAttachments
    mail.snippet = buildSnippet(bodyText: mail.bodyText, bodyHtml: mail.bodyHtml)
    return mail
}

// MARK: - Rules (port of crates/pebble-rules)

private enum RuleAction {
    case addLabel(String)
    case moveToFolder(String)
    case markRead
    case archive
    case setKanbanColumn(String)
}

private struct RuleCondition {
    var field: String
    var op: String
    var value: String
}

private struct ParsedRule {
    var priority: Int
    var isOr: Bool
    var conditions: [RuleCondition]
    var actions: [RuleAction]
}

private func parseRuleRows(_ rows: [[Any?]]) -> [ParsedRule] {
    var rules: [ParsedRule] = []
    for row in rows {
        guard row.count >= 3,
              let conditionsText = row[0] as? String,
              let actionsText = row[1] as? String,
              let priority = row[2] as? Int,
              let condObj = (try? JSONSerialization.jsonObject(
                  with: Data(conditionsText.utf8))) as? [String: Any],
              let opText = condObj["operator"] as? String,
              opText == "and" || opText == "or",
              let condList = condObj["conditions"] as? [[String: Any]]
        else { continue }
        var conditions: [RuleCondition] = []
        var valid = true
        for item in condList {
            guard let field = item["field"] as? String,
                  ["from", "to", "subject", "body", "has_attachment", "domain"].contains(field),
                  let op = item["op"] as? String,
                  ["contains", "not_contains", "equals", "starts_with", "ends_with"].contains(op),
                  let value = item["value"] as? String
            else { valid = false; break }
            conditions.append(RuleCondition(field: field, op: op, value: value))
        }
        if !valid { continue }
        guard let actList = (try? JSONSerialization.jsonObject(
            with: Data(actionsText.utf8))) as? [[String: Any]] else { continue }
        var actions: [RuleAction] = []
        for item in actList {
            guard let type = item["type"] as? String else { valid = false; break }
            switch type {
            case "MarkRead":
                actions.append(.markRead)
            case "Archive":
                actions.append(.archive)
            case "AddLabel":
                guard let value = item["value"] as? String else { valid = false; break }
                actions.append(.addLabel(value))
            case "MoveToFolder":
                guard let value = item["value"] as? String else { valid = false; break }
                actions.append(.moveToFolder(value))
            case "SetKanbanColumn":
                guard let value = (item["value"] as? String)?.lowercased(),
                      ["todo", "waiting", "done"].contains(value)
                else { valid = false; break }
                actions.append(.setKanbanColumn(value))
            default:
                valid = false
            }
            if !valid { break }
        }
        if !valid { continue }
        rules.append(ParsedRule(
            priority: priority, isOr: opText == "or",
            conditions: conditions, actions: actions))
    }
    return rules.sorted { $0.priority < $1.priority }
}

private func matchOp(_ fieldValue: String, _ op: String, _ value: String) -> Bool {
    let fv = fieldValue.lowercased()
    let v = value.lowercased()
    switch op {
    case "contains": return fv.contains(v)
    case "not_contains": return !fv.contains(v)
    case "equals": return fv == v
    case "starts_with": return fv.hasPrefix(v)
    case "ends_with": return fv.hasSuffix(v)
    default: return false
    }
}

private func evaluateCondition(_ msg: ParsedMail, _ condition: RuleCondition) -> Bool {
    switch condition.field {
    case "from":
        return matchOp(msg.fromAddress, condition.op, condition.value)
    case "to":
        if condition.op == "not_contains" {
            return msg.toList.allSatisfy { matchOp($0.address, condition.op, condition.value) }
        }
        return msg.toList.contains { matchOp($0.address, condition.op, condition.value) }
    case "subject":
        return matchOp(msg.subject, condition.op, condition.value)
    case "body":
        return matchOp(msg.bodyText, condition.op, condition.value)
    case "has_attachment":
        return msg.hasAttachments == (condition.value.lowercased() == "true")
    case "domain":
        let parts = msg.fromAddress.split(separator: "@", omittingEmptySubsequences: false)
        let domain = parts.count > 1 ? String(parts[1]) : ""
        return matchOp(domain, condition.op, condition.value)
    default:
        return false
    }
}

private func evaluateRules(_ rules: [ParsedRule], _ msg: ParsedMail) -> [RuleAction] {
    var actions: [RuleAction] = []
    for rule in rules {
        let matched = rule.isOr
            ? rule.conditions.contains { evaluateCondition(msg, $0) }
            : rule.conditions.allSatisfy { evaluateCondition(msg, $0) }
        if matched { actions.append(contentsOf: rule.actions) }
    }
    return actions
}

// MARK: - Store operations + summarize (port of store_and_summarize_messages)

private func jsonAddressList(_ list: [MailAddress]) -> String {
    let objects: [[String: Any]] = list.map { address in
        var dict: [String: Any] = ["address": address.address]
        dict["name"] = address.name ?? NSNull()
        return dict
    }
    guard let data = try? JSONSerialization.data(withJSONObject: objects),
          let text = String(data: data, encoding: .utf8) else { return "[]" }
    return text
}

private func storeFolderByRole(_ db: SqliteDb, _ accountId: String, _ role: String) throws -> (id: String, remoteId: String)? {
    let rows = try db.query(
        "SELECT id, remote_id FROM folders WHERE account_id = ? AND role = ? LIMIT 1",
        [accountId, role])
    guard let row = rows.first, let id = row[0] as? String, let remoteId = row[1] as? String else {
        return nil
    }
    return (id, remoteId)
}

private func ensureInboxFolder(_ db: SqliteDb, _ accountId: String, _ provider: String) throws -> (id: String, remoteId: String) {
    if let inbox = try storeFolderByRole(db, accountId, "inbox") { return inbox }
    let remoteId = provider == "outlook" ? "inbox" : "INBOX"
    let id = newUuid()
    do {
        try db.run(
            "INSERT INTO folders (id, account_id, remote_id, name, folder_type, role, parent_id, color, is_system, sort_order) VALUES (?, ?, ?, 'INBOX', 'folder', 'inbox', NULL, NULL, 1, 0)",
            [id, accountId, remoteId])
        return (id, remoteId)
    } catch {
        let rows = try db.query(
            "SELECT id, remote_id FROM folders WHERE account_id = ? AND remote_id = ? LIMIT 1",
            [accountId, remoteId])
        guard let row = rows.first, let found = row[0] as? String else { throw error }
        return (found, remoteId)
    }
}

private func storeHasMessage(_ db: SqliteDb, _ accountId: String, _ remoteId: String) throws -> Bool {
    let rows = try db.query(
        "SELECT COUNT(*) FROM messages WHERE account_id = ? AND remote_id = ? AND is_deleted = 0",
        [accountId, remoteId])
    return (rows.first?.first as? Int ?? 0) > 0
}

private func storeMaxRemoteId(_ db: SqliteDb, _ accountId: String, _ folderId: String) throws -> Int? {
    let rows = try db.query(
        "SELECT MAX(CAST(m.remote_id AS INTEGER)) FROM messages m JOIN message_folders mf ON m.id = mf.message_id WHERE m.account_id = ? AND mf.folder_id = ? AND m.is_deleted = 0",
        [accountId, folderId])
    return rows.first?.first as? Int
}

private func storeInsertMessage(_ db: SqliteDb, _ msg: WakeupMessage, _ folderId: String) throws {
    let p = msg.parsed
    let now = nowSeconds()
    try db.run(
        "INSERT INTO messages (id, account_id, remote_id, message_id_header, in_reply_to, references_header, thread_id, subject, snippet, from_address, from_name, to_list, cc_list, bcc_list, body_text, body_html_raw, has_attachments, is_read, is_starred, is_draft, date, remote_version, is_deleted, deleted_at, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, ?, NULL, 0, NULL, ?, ?)",
        [msg.id, msg.accountId, msg.remoteId, p.messageIdHeader, p.inReplyTo,
         p.referencesHeader, p.subject, p.snippet, p.fromAddress, p.fromName,
         jsonAddressList(p.toList), jsonAddressList(p.ccList), jsonAddressList(p.bccList),
         p.bodyText, p.bodyHtml, p.hasAttachments ? 1 : 0, msg.isRead ? 1 : 0,
         p.date, now, now])
    try db.run(
        "INSERT INTO message_folders (message_id, folder_id) VALUES (?, ?)",
        [msg.id, folderId])
}

private func storeAddLabel(_ db: SqliteDb, _ messageId: String, _ name: String) throws {
    let rows = try db.query("SELECT id FROM labels WHERE name = ?", [name])
    let labelId: String
    if let existing = rows.first?.first as? String {
        labelId = existing
    } else {
        labelId = newUuid()
        try db.run(
            "INSERT INTO labels (id, name, color, is_system) VALUES (?, ?, '#808080', 0)",
            [labelId, name])
    }
    try db.run(
        "INSERT OR IGNORE INTO message_labels (message_id, label_id) VALUES (?, ?)",
        [messageId, labelId])
}

private func storeAndSummarize(
    _ db: SqliteDb, accountId: String, inboxFolderId: String,
    messages: [WakeupMessage]
) throws -> WakeupSyncResult {
    let ruleRows = try db.query(
        "SELECT conditions, actions, priority FROM rules WHERE is_enabled != 0 ORDER BY priority ASC",
        [])
    let rules = parseRuleRows(ruleRows)
    var insertedIds: [String] = []
    var candidates: [WakeupMessage] = []
    for var msg in messages {
        if try storeHasMessage(db, accountId, msg.remoteId) { continue }
        let actions = evaluateRules(rules, msg.parsed)
        var targetFolder = inboxFolderId
        var suppressed = msg.isRead
        for action in actions {
            switch action {
            case .markRead:
                msg.isRead = true
                suppressed = true
            case .archive:
                suppressed = true
                if let archive = try storeFolderByRole(db, accountId, "archive") {
                    targetFolder = archive.id
                }
            case .moveToFolder(let folderId):
                targetFolder = folderId
            case .addLabel, .setKanbanColumn:
                break
            }
        }
        try storeInsertMessage(db, msg, targetFolder)
        insertedIds.append(msg.id)
        let now = nowSeconds()
        for action in actions {
            switch action {
            case .addLabel(let label):
                try? storeAddLabel(db, msg.id, label)
            case .setKanbanColumn(let column):
                try? db.run(
                    "INSERT INTO kanban_cards (message_id, column_name, position, created_at, updated_at) VALUES (?, ?, 0, ?, ?) ON CONFLICT(message_id) DO UPDATE SET column_name = excluded.column_name, position = excluded.position, updated_at = excluded.updated_at",
                    [msg.id, column, now, now])
            case .markRead, .archive, .moveToFolder:
                break
            }
        }
        if !suppressed { candidates.append(msg) }
    }
    if !insertedIds.isEmpty {
        let now = nowSeconds()
        for id in insertedIds {
            try db.run(
                "INSERT INTO search_pending (message_id, operation, created_at) VALUES (?, 'index', ?) ON CONFLICT(message_id) DO UPDATE SET operation = excluded.operation, created_at = MAX(excluded.created_at, search_pending.created_at + 1)",
                [id, now])
        }
    }
    let unreadRows = try db.query(
        "SELECT COUNT(*) FROM messages m WHERE m.is_read = 0 AND m.is_deleted = 0 AND NOT EXISTS (SELECT 1 FROM message_folders mf JOIN folders f ON f.id = mf.folder_id WHERE mf.message_id = m.id AND f.role IN ('trash', 'spam', 'drafts'))",
        [])
    let totalUnread = unreadRows.first?.first as? Int ?? 0
    let newest = candidates.sorted { $0.parsed.date > $1.parsed.date }.first
    return WakeupSyncResult(
        ok: true,
        shouldNotify: newest != nil,
        accountId: accountId,
        messageId: newest?.id,
        senderName: newest.map {
            $0.parsed.fromName.trimmingCharacters(in: .whitespaces).isEmpty
                ? $0.parsed.fromAddress : $0.parsed.fromName
        },
        senderAddress: newest?.parsed.fromAddress,
        subject: newest?.parsed.subject,
        snippet: newest?.parsed.snippet,
        newCount: candidates.count,
        totalUnread: totalUnread,
        error: nil)
}

// MARK: - Socket transport (POSIX + SecureTransport)

private func nseSSLRead(connection: SSLConnectionRef, data: UnsafeMutableRawPointer, dataLength: UnsafeMutablePointer<Int>) -> OSStatus {
    let fd = Int32(Int(bitPattern: connection))
    let requested = dataLength.pointee
    let received = recv(fd, data, requested, 0)
    if received > 0 {
        dataLength.pointee = received
        return received == requested ? errSecSuccess : errSSLWouldBlock
    }
    dataLength.pointee = 0
    if received == 0 { return errSSLClosedGraceful }
    if errno == EAGAIN || errno == EWOULDBLOCK { return errSSLWouldBlock }
    return errSecIO
}

private func nseSSLWrite(connection: SSLConnectionRef, data: UnsafeRawPointer, dataLength: UnsafeMutablePointer<Int>) -> OSStatus {
    let fd = Int32(Int(bitPattern: connection))
    let requested = dataLength.pointee
    let sent = send(fd, data, requested, 0)
    if sent > 0 {
        dataLength.pointee = sent
        return sent == requested ? errSecSuccess : errSSLWouldBlock
    }
    dataLength.pointee = 0
    if errno == EAGAIN || errno == EWOULDBLOCK { return errSSLWouldBlock }
    return errSecIO
}

private final class MailSocket {
    private var fd: Int32 = -1
    private var ssl: SSLContext?
    private var buffer = Data()
    private let timeoutSeconds = 20

    func connect(host: String, port: UInt16, useTls: Bool, serverName: String, acceptInvalidCerts: Bool) throws {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let addresses = result else {
            throw WakeupError("Could not resolve \(host)")
        }
        defer { freeaddrinfo(addresses) }
        var connected: Int32 = -1
        var current: UnsafeMutablePointer<addrinfo>? = addresses
        while let info = current {
            let candidate = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if candidate >= 0 {
                var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
                setsockopt(candidate, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(candidate, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                if Darwin.connect(candidate, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    connected = candidate
                    break
                }
                Darwin.close(candidate)
            }
            current = info.pointee.ai_next
        }
        guard connected >= 0 else {
            throw WakeupError("Could not connect to \(host):\(port)")
        }
        fd = connected
        if useTls {
            try startTls(serverName: serverName, acceptInvalidCerts: acceptInvalidCerts)
        }
    }

    func startTls(serverName: String, acceptInvalidCerts: Bool) throws {
        guard let context = SSLCreateContext(nil, .clientSide, .streamType) else {
            throw WakeupError("TLS context could not be created")
        }
        SSLSetIOFuncs(context, nseSSLRead, nseSSLWrite)
        SSLSetConnection(context, UnsafeRawPointer(bitPattern: Int(fd)))
        SSLSetPeerDomainName(context, serverName, serverName.count)
        if acceptInvalidCerts {
            SSLSetSessionOption(context, .breakOnServerAuth, true)
        }
        var status = SSLHandshake(context)
        while status == errSSLWouldBlock {
            status = SSLHandshake(context)
        }
        if acceptInvalidCerts && status == errSSLPeerAuthCompleted {
            status = errSecSuccess
        }
        guard status == errSecSuccess else {
            throw WakeupError("TLS handshake failed (\(status))")
        }
        ssl = context
        buffer.removeAll()
    }

    func close() {
        if let ssl { SSLClose(ssl) }
        ssl = nil
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }

    func writeLine(_ line: String) throws {
        try write(Data((line + "\r\n").utf8))
    }

    func write(_ data: Data) throws {
        if let ssl {
            var offset = 0
            while offset < data.count {
                var processed = 0
                let status = data.withUnsafeBytes { buffer -> OSStatus in
                    SSLWrite(ssl, buffer.baseAddress! + offset, data.count - offset, &processed)
                }
                offset += processed
                if status == errSecSuccess { continue }
                if status == errSSLWouldBlock && processed > 0 { continue }
                throw WakeupError("Socket write failed (\(status))")
            }
            return
        }
        var offset = 0
        while offset < data.count {
            let sent = data.withUnsafeBytes { buffer in
                send(fd, buffer.baseAddress! + offset, data.count - offset, 0)
            }
            if sent <= 0 { throw WakeupError("Socket write failed") }
            offset += sent
        }
    }

    private func fill() throws {
        var chunk = [UInt8](repeating: 0, count: 8192)
        if let ssl {
            var processed = 0
            var status = SSLRead(ssl, &chunk, chunk.count, &processed)
            var retries = 0
            while status == errSSLWouldBlock && processed == 0 && retries < 50 {
                status = SSLRead(ssl, &chunk, chunk.count, &processed)
                retries += 1
            }
            if processed > 0 {
                buffer.append(contentsOf: chunk[0..<processed])
                return
            }
            throw WakeupError("Socket read failed (\(status))")
        }
        let received = recv(fd, &chunk, chunk.count, 0)
        if received <= 0 { throw WakeupError("Socket read failed") }
        buffer.append(contentsOf: chunk[0..<received])
    }

    func readLine() throws -> String {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                var text = String(decoding: lineData, as: UTF8.self)
                if text.hasSuffix("\r") { text = String(text.dropLast()) }
                return text
            }
            try fill()
        }
    }

    func readBytes(_ count: Int) throws -> Data {
        while buffer.count < count {
            try fill()
        }
        let data = buffer.prefix(count)
        buffer.removeSubrange(buffer.startIndex..<buffer.startIndex + count)
        return Data(data)
    }
}

// MARK: - IMAP (subset: login/XOAUTH2, ID, SELECT, UID SEARCH, UID FETCH)

private func imapQuoted(_ value: String) -> String {
    "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

private final class ImapConnection {
    let socket = MailSocket()
    private var tagCounter = 0

    private func nextTag() -> String {
        tagCounter += 1
        return "P\(tagCounter)"
    }

    func readGreeting() throws {
        let line = try socket.readLine()
        guard line.hasPrefix("* OK") else {
            throw WakeupError("Unexpected IMAP greeting: \(line)")
        }
    }

    private func literalSuffix(_ line: String) -> Int? {
        guard line.hasSuffix("}"), let open = line.lastIndex(of: "{") else { return nil }
        return Int(line[line.index(after: open)..<line.index(before: line.endIndex)])
    }

    /// Sends a tagged command; returns untagged lines and literals.
    @discardableResult
    func command(_ body: String, authenticate: Bool = false) throws -> (lines: [String], literals: [Data]) {
        let tag = nextTag()
        try socket.writeLine("\(tag) \(body)")
        var lines: [String] = []
        var literals: [Data] = []
        while true {
            var line = try socket.readLine()
            if let size = literalSuffix(line) {
                literals.append(try socket.readBytes(size))
                line += try socket.readLine()
            }
            if line.hasPrefix("+") && authenticate {
                try socket.writeLine("")
                continue
            }
            if line.hasPrefix("\(tag) ") {
                if line.hasPrefix("\(tag) OK") { return (lines, literals) }
                throw WakeupError("IMAP command rejected: \(line)")
            }
            lines.append(line)
        }
    }
}

private func resolveSecurity(_ node: [String: Any]) -> String {
    if let security = node["security"] as? String { return security.lowercased() }
    if let useTls = node["use_tls"] as? Bool { return useTls ? "tls" : "plain" }
    return "tls"
}

private func fetchRecentImap(
    _ db: SqliteDb, accountId: String,
    inbox: (id: String, remoteId: String), authBytes: Data
) throws -> [WakeupMessage] {
    guard let blob = (try? JSONSerialization.jsonObject(with: authBytes)) as? [String: Any],
          let node = blob["imap"] as? [String: Any],
          let host = node["host"] as? String,
          let port = node["port"] as? Int,
          let username = node["username"] as? String
    else {
        throw WakeupError("Invalid IMAP auth blob")
    }
    let password = node["password"] as? String ?? ""
    let security = resolveSecurity(node)
    let acceptInvalid = node["accept_invalid_certs"] as? Bool ?? false
    let connection = ImapConnection()
    defer { connection.socket.close() }
    try connection.socket.connect(
        host: host, port: UInt16(port), useTls: security == "tls",
        serverName: host, acceptInvalidCerts: acceptInvalid)
    try connection.readGreeting()
    if security == "starttls" {
        try connection.command("STARTTLS")
        try connection.socket.startTls(serverName: host, acceptInvalidCerts: acceptInvalid)
    }
    if password.hasPrefix("eyJ") {
        let authText = "user=\(username)\u{01}auth=Bearer \(password)\u{01}\u{01}"
        try connection.command(
            "AUTHENTICATE XOAUTH2 \(Data(authText.utf8).base64EncodedString())",
            authenticate: true)
    } else {
        try connection.command("LOGIN \(imapQuoted(username)) \(imapQuoted(password))")
    }
    if host.contains("163.com") || host.contains("qq.com") {
        try? connection.command("ID (\"name\" \"Pebble\" \"version\" \"1.0\" \"vendor\" \"vitta\")")
    }
    try connection.command("SELECT \(imapQuoted(inbox.remoteId))")
    let since = try storeMaxRemoteId(db, accountId, inbox.id)
    let searchBody = since.map { "UID SEARCH UID \($0 + 1):*" } ?? "UID SEARCH ALL"
    let (searchLines, _) = try connection.command(searchBody)
    var uids: [Int] = []
    for line in searchLines where line.hasPrefix("* SEARCH") {
        uids = line.dropFirst("* SEARCH".count)
            .split(separator: " ").compactMap { Int($0) }
    }
    var messages: [WakeupMessage] = []
    for uid in uids.suffix(maxFetchMessages) {
        let remoteId = String(uid)
        if try storeHasMessage(db, accountId, remoteId) { continue }
        let (_, literals) = try connection.command("UID FETCH \(uid) (RFC822)")
        guard let raw = literals.first else { continue }
        let parsed = parseRawEmail(raw)
        messages.append(WakeupMessage(
            id: newUuid(), accountId: accountId, remoteId: remoteId,
            parsed: parsed, isRead: false))
    }
    _ = try? connection.command("LOGOUT")
    return messages
}

// MARK: - POP3 (UIDL + RETR of the newest unknown messages; never DELE)

private final class Pop3Connection {
    let socket = MailSocket()

    func expectOk() throws -> String {
        let line = try socket.readLine()
        guard line.hasPrefix("+OK") else {
            throw WakeupError("POP3 rejected: \(line)")
        }
        return line
    }

    func command(_ body: String) throws -> String {
        try socket.writeLine(body)
        return try expectOk()
    }

    func multiline() throws -> [String] {
        var lines: [String] = []
        while true {
            let line = try socket.readLine()
            if line == "." { return lines }
            lines.append(line.hasPrefix(".") ? String(line.dropFirst()) : line)
        }
    }
}

private func fetchRecentPop3(
    _ db: SqliteDb, accountId: String, authBytes: Data
) throws -> [WakeupMessage] {
    guard let node = (try? JSONSerialization.jsonObject(with: authBytes)) as? [String: Any],
          let host = node["host"] as? String,
          let port = node["port"] as? Int,
          let username = node["username"] as? String,
          let password = node["password"] as? String
    else {
        throw WakeupError("Invalid POP3 auth blob")
    }
    let security = resolveSecurity(node)
    let acceptInvalid = node["accept_invalid_certs"] as? Bool ?? false
    let connection = Pop3Connection()
    defer { connection.socket.close() }
    try connection.socket.connect(
        host: host, port: UInt16(port), useTls: security == "tls",
        serverName: host, acceptInvalidCerts: acceptInvalid)
    _ = try connection.expectOk()
    if security == "starttls" {
        _ = try connection.command("STLS")
        try connection.socket.startTls(serverName: host, acceptInvalidCerts: acceptInvalid)
    }
    _ = try connection.command("USER \(username)")
    _ = try connection.command("PASS \(password)")
    _ = try connection.command("UIDL")
    var refs: [(number: Int, uid: String)] = []
    for line in try connection.multiline() {
        let parts = line.split(separator: " ", maxSplits: 1)
        if parts.count == 2, let number = Int(parts[0]) {
            refs.append((number, String(parts[1])))
        }
    }
    var messages: [WakeupMessage] = []
    for ref in refs.reversed() {
        if messages.count >= maxFetchMessages { break }
        if try storeHasMessage(db, accountId, ref.uid) { continue }
        _ = try connection.command("RETR \(ref.number)")
        let lines = try connection.multiline()
        let raw = Data(lines.joined(separator: "\r\n").utf8) + Data("\r\n".utf8)
        let parsed = parseRawEmail(raw)
        messages.append(WakeupMessage(
            id: newUuid(), accountId: accountId, remoteId: ref.uid,
            parsed: parsed, isRead: false))
    }
    try? connection.socket.writeLine("QUIT")
    return messages
}

// MARK: - HTTPS JSON helpers + OAuth providers

private func httpJson(_ request: URLRequest) throws -> [String: Any] {
    var request = request
    request.timeoutInterval = 20
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 25
    let session = URLSession(configuration: config)
    let semaphore = DispatchSemaphore(value: 0)
    var outcome: Result<(Data, Int), WakeupError>?
    session.dataTask(with: request) { data, response, error in
        if let error {
            outcome = .failure(WakeupError("Network error: \(error.localizedDescription)"))
        } else if let data, let http = response as? HTTPURLResponse {
            outcome = .success((data, http.statusCode))
        } else {
            outcome = .failure(WakeupError("Network error: empty response"))
        }
        semaphore.signal()
    }.resume()
    guard semaphore.wait(timeout: .now() + 30) == .success, let outcome else {
        throw WakeupError("Network request timed out")
    }
    let (data, status) = try outcome.get()
    guard (200..<300).contains(status) else {
        throw WakeupError("Provider returned status \(status)")
    }
    guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        throw WakeupError("Provider returned an unreadable response")
    }
    return json
}

private func bearerRequest(_ url: URL, _ token: String) -> URLRequest {
    var request = URLRequest(url: url)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    return request
}

private func oauthToken(_ authBytes: Data) throws -> String {
    guard let blob = (try? JSONSerialization.jsonObject(with: authBytes)) as? [String: Any],
          let token = blob["access_token"] as? String, !token.isEmpty
    else {
        throw WakeupError("Invalid OAuth auth blob")
    }
    return token
}

private func fetchRecentGmail(
    _ db: SqliteDb, accountId: String, authBytes: Data
) throws -> [WakeupMessage] {
    let token = try oauthToken(authBytes)
    var components = URLComponents(string: "https://www.googleapis.com/gmail/v1/users/me/messages")!
    components.queryItems = [
        URLQueryItem(name: "labelIds", value: "INBOX"),
        URLQueryItem(name: "maxResults", value: String(maxFetchMessages)),
    ]
    let list = try httpJson(bearerRequest(components.url!, token))
    let refs = (list["messages"] as? [[String: Any]]) ?? []
    var messages: [WakeupMessage] = []
    for ref in refs {
        guard let remoteId = ref["id"] as? String else { continue }
        if try storeHasMessage(db, accountId, remoteId) { continue }
        var messageComponents = URLComponents(string: "https://www.googleapis.com/gmail/v1/users/me/messages/\(remoteId)")!
        messageComponents.queryItems = [URLQueryItem(name: "format", value: "raw")]
        guard let payload = try? httpJson(bearerRequest(messageComponents.url!, token)),
              let encoded = payload["raw"] as? String else { continue }
        var base64 = encoded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let raw = Data(base64Encoded: base64) else { continue }
        let parsed = parseRawEmail(raw)
        messages.append(WakeupMessage(
            id: newUuid(), accountId: accountId, remoteId: remoteId,
            parsed: parsed, isRead: false))
    }
    return messages
}

private func graphAddresses(_ value: Any?) -> [MailAddress] {
    guard let list = value as? [[String: Any]] else { return [] }
    return list.compactMap { entry in
        guard let email = entry["emailAddress"] as? [String: Any],
              let address = email["address"] as? String else { return nil }
        return MailAddress(name: email["name"] as? String, address: address)
    }
}

private func fetchRecentOutlook(
    _ db: SqliteDb, accountId: String,
    inbox: (id: String, remoteId: String), authBytes: Data
) throws -> [WakeupMessage] {
    let token = try oauthToken(authBytes)
    var components = URLComponents()
    components.scheme = "https"
    components.host = "graph.microsoft.com"
    components.path = "/v1.0/me/mailFolders/\(inbox.remoteId)/messages"
    components.queryItems = [
        URLQueryItem(name: "$top", value: String(maxFetchMessages)),
        URLQueryItem(name: "$orderby", value: "receivedDateTime desc"),
        URLQueryItem(name: "$select", value: "id,subject,bodyPreview,body,from,toRecipients,ccRecipients,bccRecipients,receivedDateTime,hasAttachments,isRead,internetMessageId"),
    ]
    let page = try httpJson(bearerRequest(components.url!, token))
    let entries = (page["value"] as? [[String: Any]]) ?? []
    let iso = ISO8601DateFormatter()
    let isoFractional = ISO8601DateFormatter()
    isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var messages: [WakeupMessage] = []
    for entry in entries {
        guard let remoteId = entry["id"] as? String else { continue }
        if try storeHasMessage(db, accountId, remoteId) { continue }
        var parsed = ParsedMail()
        parsed.messageIdHeader = entry["internetMessageId"] as? String
        parsed.subject = entry["subject"] as? String ?? ""
        let from = graphAddresses([entry["from"] as? [String: Any] ?? [:]])
        if let first = from.first {
            parsed.fromAddress = first.address
            parsed.fromName = first.name ?? ""
        }
        parsed.toList = graphAddresses(entry["toRecipients"])
        parsed.ccList = graphAddresses(entry["ccRecipients"])
        parsed.bccList = graphAddresses(entry["bccRecipients"])
        if let body = entry["body"] as? [String: Any],
           let content = body["content"] as? String {
            if (body["contentType"] as? String)?.lowercased() == "html" {
                parsed.bodyHtml = content
                parsed.bodyText = stripHtmlForSnippet(content)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                parsed.bodyText = content
            }
        }
        let preview = entry["bodyPreview"] as? String ?? ""
        parsed.snippet = preview.isEmpty
            ? buildSnippet(bodyText: parsed.bodyText, bodyHtml: parsed.bodyHtml)
            : preview
        parsed.hasAttachments = entry["hasAttachments"] as? Bool ?? false
        if let stamp = entry["receivedDateTime"] as? String,
           let date = iso.date(from: stamp) ?? isoFractional.date(from: stamp) {
            parsed.date = Int(date.timeIntervalSince1970)
        }
        messages.append(WakeupMessage(
            id: newUuid(), accountId: accountId, remoteId: remoteId,
            parsed: parsed, isRead: entry["isRead"] as? Bool ?? false))
    }
    return messages
}

// MARK: - Entry point (port of sync_wakeup_mail)

enum PebbleWakeupSync {
    static func handlePush(
        dataDir: String, dekHex: String, accountId: String, cursorHint: String?
    ) -> WakeupSyncResult {
        do {
            return try run(dataDir: dataDir, dekHex: dekHex, accountId: accountId)
        } catch let error as WakeupError {
            return .failure(accountId: accountId, error.message)
        } catch {
            return .failure(accountId: accountId, String(describing: error))
        }
    }

    private static func run(dataDir: String, dekHex: String, accountId: String) throws -> WakeupSyncResult {
        let dbPath = (dataDir as NSString)
            .appendingPathComponent("db/pebble.db")
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw WakeupError("Pebble database not found at \(dbPath)")
        }
        let lease = try WriterLease.acquire(profileDir: dataDir)
        defer { _ = lease }
        let db = try SqliteDb(path: dbPath)
        let key = try PebbleCrypto.fromKeyHex(dekHex)
        let accountRows = try db.query(
            "SELECT provider FROM accounts WHERE id = ?", [accountId])
        guard let provider = accountRows.first?.first as? String else {
            throw WakeupError("Account \(accountId) not found")
        }
        let inbox = try ensureInboxFolder(db, accountId, provider)
        let authRows = try db.query(
            "SELECT auth_data FROM accounts WHERE id = ?", [accountId])
        guard let authBlob = authRows.first?.first as? Data else {
            throw WakeupError("No stored auth_data for account \(accountId)")
        }
        let authBytes = try PebbleCrypto.decryptFor(
            key: key, purpose: authDataPurpose, recordId: accountId, data: authBlob)
        let fetched: [WakeupMessage]
        switch provider {
        case "imap":
            fetched = try fetchRecentImap(db, accountId: accountId, inbox: inbox, authBytes: authBytes)
        case "gmail":
            fetched = try fetchRecentGmail(db, accountId: accountId, authBytes: authBytes)
        case "outlook":
            fetched = try fetchRecentOutlook(db, accountId: accountId, inbox: inbox, authBytes: authBytes)
        case "pop3":
            fetched = try fetchRecentPop3(db, accountId: accountId, authBytes: authBytes)
        default:
            throw WakeupError("Unsupported provider \(provider)")
        }
        return try storeAndSummarize(db, accountId: accountId, inboxFolderId: inbox.id, messages: fetched)
    }
}
