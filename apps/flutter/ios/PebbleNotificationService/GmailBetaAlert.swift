import Foundation
import CoreFoundation
import CryptoKit
import UserNotifications

/// App Group state holds opaque account labels, a small dedupe ring and an
/// update marker. No OAuth token, email address, sender or subject is written.
enum GmailBetaAlertState {
    private static var prefs: UserDefaults? { UserDefaults(suiteName: PebbleMobileShared.appGroupId) }
    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format:"%02x",$0) }.joined()
    }
    static func slot(_ id: String) -> String { hash(Data("pebble-gmail-beta-account-v1\u{0}\(id)".utf8)) }
    static func scope(_ root: URL) -> String? {
        let r=root.resolvingSymlinksInPath()
        let id=r.appendingPathComponent("profile-id")
        let db=r.appendingPathComponent("db/pebble.db")
        guard db.resolvingSymlinksInPath().path==db.path,
              let attrs=try? FileManager.default.attributesOfItem(atPath:db.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular else {return nil}
        if let size=(try? FileManager.default.attributesOfItem(atPath:id.path))?[.size] as? NSNumber,
           id.resolvingSymlinksInPath().path==id.path, (1...256).contains(size.intValue),
           let bytes=try? Data(contentsOf:id),bytes.count==size.intValue {
            return hash(Data(r.path.utf8)+Data([0])+bytes)
        }
        guard let inode=attrs[.systemFileNumber] as? NSNumber, let created=attrs[.creationDate] as? Date else {return nil}
        return hash(Data("\(r.path)\u{0}\(inode)\u{0}\(created.timeIntervalSince1970)".utf8))
    }
    private static func key(_ scope:String,_ slot:String,_ kind:String)->String {
        "pebble.gmail.beta.local-alert.v1.\(scope).\(slot).\(kind)"
    }
    static func allowsHeaders(_ scope:String,_ slot:String)->Bool {prefs?.bool(forKey:key(scope,slot,"headers"))==true}
    static func setHeaders(_ scope:String,_ slot:String,_ on:Bool) {prefs?.set(on,forKey:key(scope,slot,"headers"))}
    static func enabled(_ scope:String,_ slot:String)->Bool {prefs?.bool(forKey:key(scope,slot,"linked"))==true}
    static func setEnabled(_ scope:String,_ slot:String,_ on:Bool) {
        let k=key(scope,slot,"linked")
        prefs?.set(on,forKey:k)
    }
    static func explicitlyRemoved(_ scope:String,_ slot:String)->Bool {
        (prefs?.object(forKey:key(scope,slot,"linked")) as? Bool)==false
    }
    private static let seenLock=NSLock()
    static func firstDelivery(_ scope:String,_ slot:String,_ id:String,defaults:UserDefaults? = nil)->Bool {
        let prefs=defaults ?? Self.prefs
        seenLock.lock();defer {seenLock.unlock()}
        let k=key(scope,slot,"seen")
        var values=prefs?.stringArray(forKey:k) ?? []
        let digest=hash(Data(id.utf8))
        guard !values.contains(digest) else {return false}
        values=Array((values+[digest]).suffix(16))
        prefs?.set(values,forKey:k)
        return true
    }
    // File replacement is atomic across app/extension processes. Any new
    // push or foreground badge write invalidates an older async calculation.
    static func markBadge(_ root:URL)->String? {
        let id=UUID().uuidString
        let path=root.appendingPathComponent(".pebble-gmail-badge-epoch")
        do {try Data(id.utf8).write(to:path,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication]);return id}
        catch {return nil}
    }
    static func latest(_ id:String,_ root:URL)->Bool {
        let path=root.appendingPathComponent(".pebble-gmail-badge-epoch")
        guard let attrs=try? FileManager.default.attributesOfItem(atPath:path.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              (attrs[.size] as? NSNumber)?.intValue==36 else {return false}
        return (try? String(contentsOf:path,encoding:.utf8))==id
    }
}

struct GmailBetaAlertSignal {
    let slot:String
    let id:String
    static func validSlot(_ x:String)->Bool {
        x.utf8.count==64 && x.utf8.allSatisfy { (48...57).contains($0)||(97...102).contains($0) }
    }
    init?(_ raw:Any?) {
        guard let v=raw as? [String:Any],Set(v.keys)==Set(["v","slot","message"]),
              v["v"] as? Int==1,let slot=v["slot"] as? String,Self.validSlot(slot),
              let id=v["message"] as? String,(1...128).contains(id.utf8.count),
              id.utf8.allSatisfy({ (48...57).contains($0)||(65...90).contains($0)||(97...122).contains($0)||$0==45||$0==95 })
        else {return nil}
        self.slot=slot;self.id=id
    }
}

struct GmailBetaDisplay {
    let from:String
    let subject:String
    static func normalize(_ raw:Any?) -> String? {
        guard let s=raw as? String, s.utf16.count<=4096 else {return nil}
        let safe=s.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) || [0x200E,0x200F,0x202A,0x202B,0x202C,0x202D,0x202E,0x2066,0x2067,0x2068,0x2069].contains(Int(scalar.value))
            ? " " : String(scalar)
        }.joined()
        let text=String(safe.split(whereSeparator:{$0.isWhitespace}).joined(separator:" ").prefix(160))
        return text.isEmpty ? nil : text
    }
    static func parse(_ v:[String:Any],id:String)->Self? {
        guard v["id"] as? String==id,let labels = v["labelIds"] as? [String],labels.contains("INBOX"),
              !labels.contains(where:{["DRAFT","SPAM","TRASH"].contains($0)}),
              let payload=v["payload"] as? [String:Any],let headers=payload["headers"] as? [[String:Any]], headers.count<=12 else {return nil}
        func one(_ name:String)->String? {
            let hits=headers.filter {($0["name"] as? String)?.lowercased()==name}
            guard hits.count==1 else {return nil}
            return normalize(hits[0]["value"])
        }
        guard let from=one("from"),let subject=one("subject") else{return nil}
        return Self(from:from,subject:subject)
    }
}

/// This path has no SQLite connection/transaction live during network waits.
/// The local grant is isolated by profile, provider and exact account hash;
/// the Google credential is separately checked against users/me before use.
enum GmailBetaAlert {
    struct Mailbox {
        let slot:String;let email:String;let access:String;let refresh:String?;let expiry:Double
    }
    struct Snapshot {
        let scope:String;let target:Mailbox; let mailboxes:[Mailbox];let localOther:Int
    }
    struct Result {var display:GmailBetaDisplay?;var badge:Int?;var verified=false}
    typealias Transport=(URLRequest) async throws -> [String:Any]
    private struct Offline: Error {}
    private final class NoRedirect:NSObject,URLSessionTaskDelegate {
        func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void) {completionHandler(nil)}
    }
    static func transport(_ request:URLRequest) async throws -> [String:Any] {
        let c=URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies=false;c.urlCredentialStorage=nil;c.urlCache=nil
        c.timeoutIntervalForRequest=4;c.timeoutIntervalForResource=5
        let session=URLSession(configuration:c,delegate:NoRedirect(),delegateQueue:nil)
        defer {session.invalidateAndCancel()}
        let (bytes,response)=try await session.bytes(for:request)
        guard (response as? HTTPURLResponse)?.statusCode==200 else{throw Offline()}
        var data=Data()
        for try await b in bytes {guard data.count<32_768 else {throw Offline()};data.append(b)}
        guard let v=try JSONSerialization.jsonObject(with:data) as? [String:Any] else{throw Offline()}
        return v
    }
    static func snapshot(_ root:URL,_ signal:GmailBetaAlertSignal,_ dek:String,client:String) throws -> Snapshot {
        guard let scope=GmailBetaAlertState.scope(root) else {throw Offline()}
        let dir=root.resolvingSymlinksInPath()
        let db=try SqliteDb(path:dir.appendingPathComponent("db/pebble.db").path,readOnly:true,busyMilliseconds:125,maxQueryMilliseconds:350)
        let key=try PebbleCrypto.fromKeyHex(dek)
        let cached=try db.query("SELECT id,email,provider FROM accounts ORDER BY id LIMIT 65",[])
        guard cached.count<=64 else {throw Offline()}
        let candidates=cached.compactMap { row -> (String,String,String)? in
            guard let id=row[0] as? String,let email=row[1] as? String,row[2] as? String=="gmail" else{return nil}
            return (id,email,GmailBetaAlertState.slot(id))
        }.filter { $0.2==signal.slot || GmailBetaAlertState.enabled(scope,$0.2) }
        guard candidates.count<=3,candidates.contains(where:{$0.2==signal.slot}) else {throw Offline()}
        var boxes:[Mailbox]=[]
        for (id,email,slot) in candidates {
            do {
                guard let blob=try db.query("SELECT auth_data FROM accounts WHERE id=? AND provider='gmail'",[id]).first?.first as? Data, blob.count<=65536,
                      let auth=try JSONSerialization.jsonObject(with:PebbleCrypto.decryptFor(key:key,purpose:"accounts.auth_data",recordId:id,data:blob)) as? [String:Any],
                      auth["oauth_client_id"] as? String==client,
                      let access=auth["access_token"] as? String,(1...8192).contains(access.utf8.count)
                else {continue}
                let refresh=(auth["refresh_token"] as? String).flatMap{ (1...8192).contains($0.utf8.count) ? $0 : nil }
                let expiry=(auth["expires_at"] as? NSNumber)?.doubleValue ?? 0
                boxes.append(Mailbox(slot:slot,email:email,access:access,refresh:refresh,expiry:expiry))
            } catch {continue}
        }
        guard let target=boxes.first(where:{$0.slot==signal.slot}) else {throw Offline()}
        // Only add known local, filed mail for other accounts. Gmail Inbox
        // totals obtained from Google REPLACE, not increment, their local counts.
        let bindings=candidates.map{$0.0}
        let placeholders=bindings.map{_ in "?"}.joined(separator:",")
        let sql="""
          SELECT COUNT(*) FROM messages m WHERE m.is_read=0 AND m.is_draft=0 AND m.is_deleted=0
          AND m.account_id NOT IN (\(placeholders))
          AND EXISTS (SELECT 1 FROM message_folders mf JOIN folders f ON f.id=mf.folder_id
            WHERE mf.message_id=m.id AND f.account_id=m.account_id
              AND (NOT EXISTS (SELECT 1 FROM accounts ac WHERE ac.id=m.account_id AND ac.provider='gmail')
                   OR f.role='inbox'))
          AND NOT EXISTS (SELECT 1 FROM message_folders mf JOIN folders f ON f.id=mf.folder_id
            WHERE mf.message_id=m.id AND f.account_id=m.account_id AND (f.role IN ('trash','spam','drafts')
              OR f.name IN ('Calendar','Contacts','Tasks','Notes','Journal','日历','联系人','任务','日记','注释','便笺')
              OR f.name LIKE 'Calendar/%' OR f.name LIKE '日历/%'))
          """
        let count=(try? db.query(sql,bindings.map{$0 as Any?}).first?.first as? Int) ?? nil
        return Snapshot(scope:scope,target:target,mailboxes:boxes,
                        localOther:boxes.count==candidates.count ? count ?? -1 : -1)
    }
    private static let base="https://www.googleapis.com/gmail/v1/users/me"
    private static func call(_ path:String,_ token:String,_ query:[URLQueryItem] = [],_ get:Transport) async throws -> [String:Any] {
        var u=URLComponents(string:base+path)!
        u.queryItems=query.isEmpty ? nil : query
        var request=URLRequest(url:u.url!)
        request.httpShouldHandleCookies=false
        request.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        return try await get(request)
    }
    private static func getAccess(_ box:Mailbox,client:String,_ get:Transport) async throws -> String {
        if box.expiry>Date().timeIntervalSince1970+20 {return box.access}
        guard let refresh=box.refresh else {throw Offline()}
        var request=URLRequest(url:URL(string:"https://oauth2.googleapis.com/token")!)
        request.httpMethod="POST"
        request.httpShouldHandleCookies=false
        let allowed=CharacterSet(charactersIn:"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let fields=[("grant_type","refresh_token"),("client_id",client),("refresh_token",refresh)]
        request.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
        request.httpBody=Data(fields.map{"\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters:allowed) ?? "")"}.joined(separator:"&").utf8)
        let response=try await get(request)
        guard let value=response["access_token"] as? String,(1...8192).contains(value.utf8.count) else {throw Offline()}
        // The extension never saves or swaps credentials. Only the containing
        // app owns the account's token store and any rotation/reconnect UI.
        return value
    }
    private static func verified(_ box:Mailbox,client:String,_ get:Transport) async throws -> String {
        let token=try await getAccess(box,client:client,get)
        let who=try await call("/profile",token,[URLQueryItem(name:"fields",value:"emailAddress")],get)
        guard let email=who["emailAddress"] as? String,email.lowercased()==box.email.lowercased() else {throw Offline()}
        return token
    }
    static func inboxCount(_ v:[String:Any])->Int? {
        guard v["id"] as? String=="INBOX", let raw=v["messagesUnread"] as? NSNumber,
              CFGetTypeID(raw) != CFBooleanGetTypeID(),raw.doubleValue==Double(raw.intValue),
              (0...10_000_000).contains(raw.intValue) else {return nil}
        return raw.intValue
    }
    private static func count(_ token:String,_ get:Transport) async -> Int? {
        let v=try? await call("/labels/INBOX",token,[URLQueryItem(name:"fields",value:"id,messagesUnread")],get)
        return v.flatMap{inboxCount($0)}
    }
    private static func badges(_ data:Snapshot,_ targetToken:String,client:String,_ get: @escaping Transport) async -> Int? {
        guard data.localOther>=0 else {return nil}
        return await withTaskGroup(of:Int?.self,returning:Int?.self) { group in
            for item in data.mailboxes {
                group.addTask {
                    let token=item.slot==data.target.slot ? targetToken : (try? await verified(item,client:client,get))
                    guard let token else{return nil}
                    return await count(token,get)
                }
            }
            var sum=data.localOther
            for await c in group {guard let c else {group.cancelAll();return nil};sum+=c}
            return sum
        }
    }
    private static func headers(_ token:String,_ signal:GmailBetaAlertSignal,_ get:Transport) async -> GmailBetaDisplay? {
        let q=[URLQueryItem(name:"format",value:"metadata"),URLQueryItem(name:"metadataHeaders",value:"From"),
               URLQueryItem(name:"metadataHeaders",value:"Subject"),URLQueryItem(name:"fields",value:"id,labelIds,payload(headers(name,value))")]
        guard let json=try? await call("/messages/"+signal.id,token,q,get) else{return nil}
        return GmailBetaDisplay.parse(json,id:signal.id)
    }
    static func resolve(_ data:Snapshot,signal:GmailBetaAlertSignal,client:String,preview:Bool,badge:Bool,
                        get:@escaping Transport = {try await transport($0)}) async -> Result {
        guard preview || badge, let token=try? await verified(data.target,client:client,get) else{return Result()}
        async let display=preview ? headers(token,signal,get) : nil
        async let count=badge ? badges(data,token,client:client,get) : nil
        return await Result(display:display,badge:count,verified:true)
    }
}
