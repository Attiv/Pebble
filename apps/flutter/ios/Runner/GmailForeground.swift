import Foundation
import CryptoKit

/// This is a receive capability, not an editing session: no key, token or
/// authorization header ever crosses the bridge. No Gmail write endpoint exists.
final class GmailForeground {
    enum Failure: String, Error { case invalid, denied, reconnect, unavailable, network }
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var once: [String:String] = [:]
    typealias Transport = (URLRequest) async throws -> (Data,Int)
    private let transport: Transport
    private let readKey: () -> String?
    private let clientPrefix: () -> String?
    init(defaults:UserDefaults = .standard, transport:Transport?=nil,
         readKey:@escaping ()->String? = { PebbleMobileShared.readDekHex() },
         clientPrefix:@escaping ()->String? = { Bundle.main.object(forInfoDictionaryKey:"PebbleGoogleClientPrefix") as? String }) {
        self.defaults=defaults; self.transport=transport ?? Self.fetch
        self.readKey=readKey; self.clientPrefix=clientPrefix
    }
    private func digest(_ value: Data) -> String {
        SHA256.hash(data: value).map { String(format:"%02x", $0) }.joined()
    }
    private func scope(_ dir: URL, _ id: String) throws -> (SqliteDb,String) {
        let profile = dir.resolvingSymlinksInPath()
        let dbURL = profile.appendingPathComponent("db/pebble.db")
        guard dbURL.resolvingSymlinksInPath().path == dbURL.path, !id.isEmpty, id.count < 256 else { throw Failure.invalid }
        let db = try SqliteDb(path: dbURL.path,readOnly:true)
        guard let row = try db.query("SELECT lower(email),coalesce(oauth_subject,''),created_at FROM accounts WHERE id=? AND provider='gmail' AND length(auth_data)>0", [id]).first,
              let email = row[0] as? String, !email.isEmpty else { throw Failure.reconnect }
        let identity: String
        if let bytes = try? Data(contentsOf: profile.appendingPathComponent("profile-id")), bytes.count > 0 && bytes.count < 256 {
            identity = digest(bytes)
        } else {
            let attrs = try FileManager.default.attributesOfItem(atPath:dbURL.path)
            guard let inode = attrs[.systemFileNumber] as? NSNumber else { throw Failure.invalid }
            identity = "legacy:\(inode)"
        }
        let parts:[String] = [profile.path,identity,id,email,row[1] as? String ?? "",String(row[2] as? Int ?? 0)]
        return (db, prefix(profile)+digest(try JSONEncoder().encode(parts)))
    }
    private func prefix(_ dir:URL)->String { "pebble.receive.gmail.v1."+digest(Data(dir.resolvingSymlinksInPath().path.utf8))+"." }
    func lockProfile(_ dir:URL) {
        let p=prefix(dir); lock.lock(); defer {lock.unlock()}
        let index=p+"index"
        for key in defaults.stringArray(forKey:index) ?? [] where key.hasPrefix(p) {defaults.removeObject(forKey:key)}
        defaults.removeObject(forKey:index)
        once=once.filter { !$0.key.hasPrefix(p) }
    }
    func mode(_ dir:URL, _ id:String) throws -> Bool {
        let (_, tag) = try scope(dir,id)
        return defaults.bool(forKey:tag)
    }
    func choose(_ dir:URL, _ id:String, _ mode:String) throws -> String {
        let (_, tag) = try scope(dir,id)
        lock.lock(); defer { lock.unlock() }
        switch mode {
        case "always":
            let index=prefix(dir)+"index"; var keys=Set(defaults.stringArray(forKey:index) ?? []); keys.insert(tag)
            defaults.set(Array(keys),forKey:index); defaults.set(true,forKey:tag); return ""
        case "off": defaults.removeObject(forKey:tag); once.removeValue(forKey:tag); return ""
        case "once": let ticket=UUID().uuidString; once[tag]=ticket; return ticket
        default: throw Failure.invalid
        }
    }
    func finish(_ dir:URL,_ id:String,_ ticket:String) {
        guard !ticket.isEmpty, let (_,tag)=try? scope(dir,id) else { return }
        lock.lock(); defer { lock.unlock() }
        if once[tag] == ticket { once.removeValue(forKey:tag) }
    }
    private func granted(_ tag:String,_ ticket:String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return defaults.bool(forKey:tag) || (!ticket.isEmpty && once[tag]==ticket)
    }
    static func gmailReadURL(_ value:String) -> URL? {
        guard let c=URLComponents(string:value), c.scheme=="https", c.host=="www.googleapis.com",
              c.port==nil, c.user==nil, c.password==nil, c.fragment==nil,
              c.percentEncodedPath.range(of:#"^/gmail/v1/users/me/(profile|labels|history|messages(/[A-Za-z0-9_-]+(/attachments/[A-Za-z0-9_-]+)?)?)$"#, options:.regularExpression) != nil,
              c.queryItems?.allSatisfy({ ["labelIds","maxResults","format","pageToken","startHistoryId"].contains($0.name) }) ?? true
        else { return nil }
        return c.url
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task:URLSessionTask, willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    private static func fetch(_ request:URLRequest) async throws -> (Data,Int) {
        let config=URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies=false; config.urlCredentialStorage=nil; config.timeoutIntervalForRequest=18
        let session=URLSession(configuration:config,delegate:NoRedirect(),delegateQueue:nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (body, response)=try await session.data(for:request)
            guard let status=(response as? HTTPURLResponse)?.statusCode else { throw Failure.network }
            return (body,status)
        } catch { throw Failure.network }
    }
    @MainActor func get(_ dir:URL,_ id:String,_ ticket:String,_ target:String) async throws -> (Data,Int) {
        guard let url=Self.gmailReadURL(target) else { throw Failure.invalid }
        try Task.checkCancellation()
        // The native connection (including WAL handles) must not span an await.
        let (tag, raw): (String, Data) = try {
            let (db, tag) = try scope(dir,id)
            guard granted(tag,ticket), let raw=try db.query("SELECT auth_data FROM accounts WHERE id=? AND provider='gmail'",[id]).first?.first as? Data else { throw Failure.denied }
            return (tag,raw)
        }()
        func verify() throws {
            try Task.checkCancellation()
            guard granted(tag,ticket), let (_,current)=try? scope(dir,id), current==tag else { throw Failure.denied }
        }
        try verify()
        guard let hex=readKey() else { throw Failure.unavailable }
        let key=try PebbleCrypto.fromKeyHex(hex)
        let data=try PebbleCrypto.decryptFor(key:key,purpose:"accounts.auth_data",recordId:id,data:raw)
        guard var auth=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let client=clientPrefix(),
              client.range(of:#"^[0-9]+-[a-z0-9]+$"#,options:.regularExpression) != nil,
              auth["oauth_client_id"] as? String == client+".apps.googleusercontent.com",
              var access=auth["access_token"] as? String, !access.isEmpty else { throw Failure.reconnect }
        func refresh() async throws {
            guard let rt=auth["refresh_token"] as? String, !rt.isEmpty else { throw Failure.reconnect }
            try verify()
            var req=URLRequest(url:URL(string:"https://oauth2.googleapis.com/token")!)
            req.httpMethod="POST"; req.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
            let unreserved=CharacterSet(charactersIn:"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            func escape(_ s:String)->String { s.addingPercentEncoding(withAllowedCharacters:unreserved) ?? "" }
            req.httpBody=Data("grant_type=refresh_token&client_id=\(escape(client)).apps.googleusercontent.com&refresh_token=\(escape(rt))".utf8)
            let (bytes,code)=try await transport(req)
            if [400,401,403].contains(code) { throw Failure.reconnect }
            guard code==200, let updated=try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],
                  let token=updated["access_token"] as? String, !token.isEmpty else { throw Failure.network }
            try verify()
            access=token; auth["access_token"]=token
            auth["expires_at"]=Int(Date().timeIntervalSince1970)+(updated["expires_in"] as? Int ?? 3600)
            if let rotated=updated["refresh_token"] as? String,!rotated.isEmpty { auth["refresh_token"]=rotated }
            let protected=try PebbleCrypto.encryptFor(key:key,purpose:"accounts.auth_data",recordId:id,data:try JSONSerialization.data(withJSONObject:auth))
            // The caller holds the profile writer lease. Never overwrite a replacement credential.
            try SqliteDb(path:dir.appendingPathComponent("db/pebble.db").path).run("UPDATE accounts SET auth_data=? WHERE id=? AND auth_data=?", [protected,id,raw])
        }
        var didRefresh=false
        if let expiry=auth["expires_at"] as? Int, expiry<=Int(Date().timeIntervalSince1970)+60 { try await refresh(); didRefresh=true }
        func read() async throws -> (Data,Int) {
            try verify()
            var request=URLRequest(url:url); request.setValue("Bearer "+access,forHTTPHeaderField:"Authorization")
            return try await transport(request)
        }
        var fetched=try await read()
        if fetched.1==401 && !didRefresh { try await refresh(); fetched=try await read() }
        try verify()
        if fetched.1==401 { throw Failure.reconnect }
        // Do not put diagnostic bodies (which might include account data) into Dart logs.
        return ((200..<300).contains(fetched.1) ? fetched.0 : Data(),fetched.1)
    }
}
