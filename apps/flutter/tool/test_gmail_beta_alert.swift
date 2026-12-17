import Foundation
import SQLite3

private struct MockError: Error {}
private actor Probe {
    var actions:[String]=[]
    var current:[String:Int]
    var isWrong=false
    var authFailure=false
    var partialFailure=false
    init(_ values:[String:Int]) {current=values}
    func update(_ values:[String:Int]) {current=values}
    func lock() {authFailure=true}
    func wrong(_ enabled:Bool) {isWrong=enabled}
    func partial(_ enabled:Bool) {partialFailure=enabled}
    func seen()->[String] {actions}
    func response(_ req:URLRequest) async throws -> [String:Any] {
        guard let u=req.url, let p=URLComponents(url:u,resolvingAgainstBaseURL:false),
              u.scheme=="https",req.httpShouldHandleCookies==false else {throw MockError()}
        actions.append(u.path)
        if u.host=="oauth2.googleapis.com" {
            assert(req.httpMethod=="POST");return ["access_token":"fixture-a"]
        }
        assert(u.host=="www.googleapis.com");assert(req.httpMethod=="GET")
        if authFailure {throw MockError()}
        let token=req.value(forHTTPHeaderField:"Authorization") ?? ""
        let a=token=="Bearer fixture-a"
        switch u.path {
        case _ where u.path.hasSuffix("/profile"):
            return ["emailAddress":isWrong && a ? "wrong@example.invalid" :
                (a ? "a@example.invalid" : "b@example.invalid")]
        case _ where u.path.hasSuffix("/labels/INBOX"):
            if partialFailure && !a {throw MockError()}
            assert(p.queryItems==[URLQueryItem(name:"fields",value:"id,messagesUnread")])
            return ["id":"INBOX","messagesUnread":current[token] ?? -1]
        case _ where u.path.hasSuffix("/messages/opaque-113"):
            let q=p.queryItems ?? []
            assert(q.filter{$0.name=="metadataHeaders"}.map{$0.value ?? ""}==["From","Subject"])
            assert(q.contains(URLQueryItem(name:"format",value:"metadata")))
            assert(q.contains(URLQueryItem(name:"fields",value:"id,labelIds,payload(headers(name,value))")))
            assert(a)
            return ["id":"opaque-113","labelIds":["INBOX"],"payload":["headers":[
                ["name":"From","value":"Fixture Sender\r\n <test@example.invalid>"],
                ["name":"Subject","value":"Synthetic subject"]]]]
        default:throw MockError()
        }
    }
}

@main struct GmailBetaAlertTests {
    static func main() async throws {
        let a=GmailBetaAlertState.slot("fixture-a"),b=GmailBetaAlertState.slot("fixture-b")
        let envelope=GmailBetaAlertSignal(["v":1,"slot":a,"message":"opaque-113"])!
        assert(GmailBetaAlertSignal(["v":1,"slot":a,"message":"a/b"])==nil)
        assert(GmailBetaAlertSignal(["v":1,"slot":a,"message":"a","title":"cannot spoof"])==nil)
        assert(GmailBetaAlert.inboxCount(["id":"SENT","messagesUnread":1])==nil)
        assert(GmailBetaAlert.inboxCount(["id":"INBOX","messagesUnread":true])==nil)
        assert(GmailBetaAlert.inboxCount(["id":"INBOX","messagesUnread":1.5])==nil)
        assert(GmailBetaAlert.inboxCount(["id":"INBOX","messagesUnread":0])==0)
        assert(GmailBetaDisplay.parse(["id":"opaque-113","labelIds":["SPAM","INBOX"]],id:"opaque-113")==nil)
        assert(GmailBetaDisplay.parse(["id":"other","labelIds":["INBOX"]],id:"opaque-113")==nil)
        assert(GmailBetaDisplay.normalize("a\u{202E}b\n c")=="a b c")
        let scope=UUID().uuidString
        let suite="PebbleSyntheticGmailPreview-"+scope
        let prefs=UserDefaults(suiteName:suite)!
        defer {prefs.removePersistentDomain(forName:suite)}
        assert(GmailBetaAlertState.firstDelivery(scope,a,envelope.id,defaults:prefs))
        assert(!GmailBetaAlertState.firstDelivery(scope,a,envelope.id,defaults:prefs))
        assert(GmailBetaAlertState.firstDelivery(scope,b,envelope.id,defaults:prefs))
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("Pebble-Gmail-test-"+scope)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer{try? FileManager.default.removeItem(at:dir)}
        let old=GmailBetaAlertState.markBadge(dir)!,new=GmailBetaAlertState.markBadge(dir)!
        assert(!GmailBetaAlertState.latest(old,dir));assert(GmailBetaAlertState.latest(new,dir))
        let first=GmailBetaAlert.Mailbox(slot:a,email:"a@example.invalid",access:"expired-fixture",refresh:"fixture-refresh",expiry:0)
        let second=GmailBetaAlert.Mailbox(slot:b,email:"b@example.invalid",access:"fixture-b",refresh:nil,expiry:Date().timeIntervalSince1970+3000)
        // Simulate the actual encrypted App Group profile and prove the
        // extension scopes to one Gmail and never holds a write transaction.
        let dbDir=dir.appendingPathComponent("db")
        try FileManager.default.createDirectory(at:dbDir,withIntermediateDirectories:false)
        let path=dbDir.appendingPathComponent("pebble.db").path
        var sqlite:OpaquePointer?
        assert(sqlite3_open(path,&sqlite)==SQLITE_OK)
        assert(sqlite3_close(sqlite)==SQLITE_OK)
        let dek=String(repeating:"c",count:64)
        let profileKey=try PebbleCrypto.fromKeyHex(dek)
        let client="123-fixture.apps.googleusercontent.com"
        func seed() throws {
            let db=try SqliteDb(path:path)
            try db.exec("CREATE TABLE accounts(id TEXT,email TEXT,provider TEXT,auth_data BLOB)")
            try db.exec("CREATE TABLE folders(id TEXT,account_id TEXT,role TEXT,name TEXT)")
            try db.exec("CREATE TABLE messages(id TEXT,account_id TEXT,is_read INTEGER,is_draft INTEGER,is_deleted INTEGER)")
            try db.exec("CREATE TABLE message_folders(message_id TEXT,folder_id TEXT)")
            let plain=try JSONSerialization.data(withJSONObject:["oauth_client_id":client,"access_token":"fixture-a","expires_at":Date().timeIntervalSince1970+3600])
            let enc=try PebbleCrypto.encryptFor(key:profileKey,purpose:"accounts.auth_data",recordId:"fixture-a",data:plain)
            try db.run("INSERT INTO accounts VALUES ('fixture-a','a@example.invalid','gmail',?),('fixture-extra','extra@example.invalid','gmail',NULL),('fixture-imap','imap@example.invalid','imap',NULL)",[enc])
            for (id,acct,role) in [("b-in","fixture-extra","inbox"),("b-sent","fixture-extra","sent"),
                 ("b-archive","fixture-extra","archive"),("i-in","fixture-imap","inbox"),
                 ("i-spam","fixture-imap","spam"),("i-draft","fixture-imap","drafts"),
                 ("deleted","fixture-imap","inbox"),("read","fixture-imap","inbox")] {
                try db.run("INSERT INTO folders VALUES (?,?,?,?)",[id,acct,role,role])
                try db.run("INSERT INTO messages VALUES (?,?,?,?,?)",[id,acct,id=="read" ? 1 : 0,id=="i-draft" ? 1 : 0,id=="deleted" ? 1 : 0])
                try db.run("INSERT INTO message_folders VALUES (?,?)",[id,id])
            }
        }
        try seed()
        let local=try GmailBetaAlert.snapshot(dir,envelope,dek,client:client)
        assert(local.target.email=="a@example.invalid" && local.localOther==2)
        do { _=try GmailBetaAlert.snapshot(dir,envelope,dek,client:"other.fixture"); assertionFailure("wrong client accepted") }
        catch {}
        let writer=try SqliteDb(path:path,busyMilliseconds:100)
        try writer.exec("BEGIN EXCLUSIVE");try writer.exec("ROLLBACK")
        let snapshot=GmailBetaAlert.Snapshot(scope:scope,target:first,mailboxes:[first,second],localOther:4)
        let google=Probe(["Bearer fixture-a":3,"Bearer fixture-b":2])
        let get:GmailBetaAlert.Transport = {try await google.response($0)}
        let display=await GmailBetaAlert.resolve(snapshot,signal:envelope,client:client,preview:true,badge:true,get:get)
        assert(display.display?.subject=="Synthetic subject")
        assert(display.display?.from=="Fixture Sender <test@example.invalid>")
        assert(display.badge==9)
        let before=(await google.seen()).filter{$0.contains("/messages/")}.count
        await google.update(["Bearer fixture-a":0,"Bearer fixture-b":0])
        let off=await GmailBetaAlert.resolve(snapshot,signal:envelope,client:client,preview:false,badge:true,get:get)
        let after=(await google.seen()).filter{$0.contains("/messages/")}.count
        assert(off.display==nil && off.badge==4 && before==after)
        await google.partial(true)
        let partial=await GmailBetaAlert.resolve(snapshot,signal:envelope,client:client,preview:false,badge:true,get:get)
        assert(partial.badge==nil,"a failed mailbox must not clear or corrupt the app badge")
        await google.wrong(true)
        let wrong=await GmailBetaAlert.resolve(snapshot,signal:envelope,client:client,preview:true,badge:true,get:get)
        assert(wrong.display==nil && wrong.badge==nil)
        await google.wrong(false)
        await google.lock()
        let locked=await GmailBetaAlert.resolve(snapshot,signal:envelope,client:client,preview:true,badge:true,get:get)
        assert(locked.display==nil && locked.badge==nil)
        print("Gmail preview fixtures: payload validation, exact account, metadata-only, opt-out, invalid credentials, dedupe, generation, badge sum and cleared unread passed")
    }
}
