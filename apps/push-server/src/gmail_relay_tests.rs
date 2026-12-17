use super::*;
use crate::{db::PushPlatform, gmail_google::SCOPE};
use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::service::service_fn;
use hyper_util::rt::TokioIo;
use serde_json::json;
use std::{
    convert::Infallible,
    io::Write,
    process::{Command, Stdio},
    sync::atomic::{AtomicBool, AtomicI64, Ordering},
};
struct Signing {
    path: std::path::PathBuf,
    n: String,
}
impl Signing {
    fn new() -> Self {
        use std::os::unix::fs::DirBuilderExt;
        let dir = std::env::temp_dir().join(format!("pebble-synthetic-{}", uuid::Uuid::new_v4()));
        std::fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let path = dir.join("fixture.pem");
        assert!(Command::new("openssl")
            .args([
                "genpkey",
                "-algorithm",
                "RSA",
                "-pkeyopt",
                "rsa_keygen_bits:2048",
                "-out"
            ])
            .arg(&path)
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success());
        let v = Command::new("openssl")
            .args(["rsa", "-in"])
            .arg(&path)
            .args(["-noout", "-modulus"])
            .output()
            .unwrap();
        assert!(v.status.success());
        let n = String::from_utf8(v.stdout).unwrap();
        let n = B64.encode(hex::decode(n.trim().split_once('=').unwrap().1).unwrap());
        Self { path, n }
    }
    fn jwt(&self, v: Value) -> String {
        let h = B64.encode(br#"{"kid":"fixture","alg":"RS256"}"#);
        let b = B64.encode(serde_json::to_vec(&v).unwrap());
        let msg = format!("{h}.{b}");
        let mut c = Command::new("openssl")
            .args(["dgst", "-sha256", "-sign"])
            .arg(&self.path)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        c.stdin.take().unwrap().write_all(msg.as_bytes()).unwrap();
        let out = c.wait_with_output().unwrap();
        assert!(out.status.success());
        format!("{msg}.{}", B64.encode(out.stdout))
    }
}
impl Drop for Signing {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(self.path.parent().unwrap());
    }
}
struct Mock {
    mail: AtomicI64,
    calls: AtomicI64,
    refresh: AtomicI64,
    expired: AtomicBool,
    unauthorized: AtomicBool,
    stops: AtomicI64,
    revoked: AtomicBool,
    history_pages: AtomicI64,
}
async fn boot_google(n: String, m: Arc<Mock>) -> (String, tokio::task::JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let h = tokio::spawn(async move {
        while let Ok((s, _)) = listener.accept().await {
            let n = n.clone();
            let m = m.clone();
            tokio::spawn(async move {
                let svc = service_fn(move |r: hyper::Request<hyper::body::Incoming>| {
                    let m = m.clone();
                    let n = n.clone();
                    async move {
                        let uri = r.uri().clone();
                        let method = r.method().to_string();
                        let body = r.into_body().collect().await.unwrap().to_bytes();
                        let mut status = 200;
                        let v = match (method.as_str(), uri.path()) {
                            ("GET", "/keys") => {
                                json!({"keys":[{"kid":"fixture","alg":"RS256","kty":"RSA","use":"sig","e":"AQAB","n":n}]})
                            }
                            ("POST", "/token") => {
                                let form = String::from_utf8(body.to_vec()).unwrap();
                                if form.contains("grant_type=refresh_token") {
                                    m.refresh.fetch_add(1, Ordering::Relaxed);
                                }
                                if m.revoked.load(Ordering::Relaxed) {
                                    status = 400;
                                    json!({"error":"invalid_grant"})
                                } else {
                                    json!({"scope":SCOPE,"access_token":"test-only-a","refresh_token":"test-only-r","expires_in":3600})
                                }
                            }
                            ("GET", "/gmail/profile") => {
                                assert_eq!(uri.query(),Some("fields=emailAddress"));
                                json!({"emailAddress":"synthetic@example.invalid"})
                            }
                            ("POST", "/gmail/stop") => {
                                m.stops.fetch_add(1, Ordering::Relaxed);
                                json!({})
                            }
                            ("POST", "/gmail/watch") => {
                                let q: Value = serde_json::from_slice(&body).unwrap();
                                assert_eq!(q["labelIds"], json!(["INBOX"]));
                                assert_eq!(q["labelFilterBehavior"], "include");
                                m.calls.fetch_add(1, Ordering::Relaxed);
                                json!({"historyId":m.mail.load(Ordering::Relaxed).to_string(),"expiration":((now()+7*86400)*1000).to_string()})
                            }
                            ("GET", "/gmail/history") => {
                                let q =
                                    reqwest::Url::parse(&format!("http://localhost{uri}")).unwrap();
                                let pairs = q.query_pairs().collect::<HashMap<_, _>>();
                                assert_eq!(pairs["historyTypes"], "messageAdded");
                                assert_eq!(pairs["labelId"], "INBOX");
                                assert!(!pairs["fields"].contains("payload"));
                                let start = pairs["startHistoryId"].parse::<i64>().unwrap();
                                let high = m.mail.load(Ordering::Relaxed);
                                if m.unauthorized.swap(false, Ordering::Relaxed) {
                                    status = 401;
                                    json!({})
                                } else if m.expired.swap(false, Ordering::Relaxed) {
                                    status = 404;
                                    json!({})
                                } else if high == 102
                                    && start < 102
                                    && !pairs.contains_key("pageToken")
                                {
                                    json!({"historyId":"102","history":[{"id":"101","labelsAdded":[]}],"nextPageToken":"second"})
                                } else {
                                    if pairs.contains_key("pageToken") {
                                        m.history_pages.fetch_add(1, Ordering::Relaxed);
                                    }
                                    let flags = if high == 103 {
                                        json!(["SENT"])
                                    } else {
                                        json!(["INBOX", "UNREAD"])
                                    };
                                    json!({"historyId":high.to_string(),"history":if high>start{vec![json!({"id":high.to_string(),"messagesAdded":[{"message":{"id":"sample","labelIds":flags}}]})]}else{vec![]}})
                                }
                            }
                            _ => {
                                status = 500;
                                json!({"error":"unexpected fixture endpoint"})
                            }
                        };
                        Ok::<_, Infallible>(
                            hyper::Response::builder()
                                .status(status)
                                .body(Full::new(Bytes::from(v.to_string())))
                                .unwrap(),
                        )
                    }
                });
                let _ = hyper::server::conn::http1::Builder::new()
                    .serve_connection(TokioIo::new(s), svc)
                    .await;
            });
        }
    });
    (url, h)
}
#[tokio::test]
async fn pure_metadata_grant_to_verified_event_to_alert_no_body_or_old_mail() {
    let signing = Signing::new();
    let m = Arc::new(Mock {
        mail: 100.into(),
        calls: 0.into(),
        refresh: 0.into(),
        expired: false.into(),
        unauthorized: false.into(),
        stops: 0.into(),
        revoked: false.into(),
        history_pages: 0.into(),
    });
    let (base, server) = boot_google(signing.n.clone(), m.clone()).await;
    let bind = |d: &str| {
        hex::encode(Sha256::digest(
            format!("pebble-pilot-v1\0{d}\0account").as_bytes(),
        ))
    };
    let cfg = Config {
        pilot: bind("first"),
        invite_bindings: vec![],
        additional_test_pilot: Some(bind("other")),
        origin: "https://example.invalid".into(),
        topic: "projects/demo/topics/mail".into(),
        subscription: "projects/demo/subscriptions/mail".into(),
        signer: "push@demo.iam.gserviceaccount.com".into(),
        signer_sub: "1234567890".into(),
        client: "fake-web-client".into(),
        secret: "fixture-only".into(),
    };
    let mut vector = cfg.clone();
    vector.pilot = "c7d2ed929fb5d2a54878c2a8b0e26fd09ab136ad6e115c4f834dc6559b36db0d".into();
    assert!(vector.permits("synthetic", "gmail"));
    assert!(!vector.permits("synthetic", "another"));
    assert!(!cfg.permits("first", "wrong"));
    assert!(!cfg.permits("third", "account"));
    let mut claims = json!({"aud":cfg.audience(),"iss":"https://accounts.google.com","sub":cfg.signer_sub,"email":cfg.signer,"email_verified":true,"iat":now(),"exp":now()+300});
    let jwt = signing.jwt(claims.clone());
    let bad_claims: Vec<String> = [
        ("sub", json!("different")),
        ("iss", json!("https://not-google.invalid")),
        ("email_verified", json!(false)),
        ("exp", json!(now() - 2)),
        ("email", json!("other@example.invalid")),
    ]
    .into_iter()
    .map(|(k, v)| {
        let mut x = claims.clone();
        x[k] = v;
        signing.jwt(x)
    })
    .collect();

    claims["aud"] = json!("https://wrong.invalid");
    let wrong = signing.jwt(claims);
    let g = Google::new(cfg.clone()).unwrap().fixture(&base);
    let dbpath = signing.path.parent().unwrap().join("fixture.sqlite");
    let open = || {
        Arc::new(
            PushDb::open(
                &dbpath,
                pebble_crypto::CryptoService::from_key_hex(&"11".repeat(32)).unwrap(),
            )
            .unwrap(),
        )
    };
    let db = open();
    db.gmail_setup().unwrap();
    for d in ["first", "other"] {
        db.register_device(d, PushPlatform::Ios, "unit-token", "com.vitta.pebble", None)
            .unwrap();
        if d == "other" {
            db.upsert_watch(
                d,
                "account",
                "gmail",
                "synthetic@example.invalid",
                Some("8"),
                None,
            )
            .unwrap();
        }
    }
    assert!(db.gmail_email("first", "account").is_none());
    let mut sink = PushDispatcher::new(None, None).unwrap();
    sink.gmail_fixture = Some(Mutex::new(Vec::new()));
    let relay = GmailRelay {
        beta: None,
        google: g,
        db: db.clone(),
        dispatcher: Arc::new(sink),
        links: Mutex::default(),
        access: Mutex::default(),
        upstream: Mutex::new(()),
        wake: Notify::new(),
    };
    let (flow, url) = relay
        .start("first", "account", Some("synthetic@example.invalid"))
        .await
        .unwrap();
    let u = reqwest::Url::parse(&url).unwrap();
    let params = u.query_pairs().collect::<HashMap<_, _>>();
    assert_eq!(params["scope"], SCOPE);
    assert_eq!(params["code_challenge_method"], "S256");
    assert!(db.gmail_email("first", "account").is_none());
    let answer = relay
        .callback(&params["state"], "synthetic-google-code")
        .await
        .unwrap();
    assert!(relay.callback(&params["state"], "replay").await.is_err());
    assert!(relay
        .finish("other", "account", &flow, &answer)
        .await
        .is_err());
    assert_eq!(m.calls.load(Ordering::Relaxed), 0);
    relay
        .finish("first", "account", &flow, &answer)
        .await
        .unwrap();
    assert!(!db.gmail_enabled("other", "account"));
    assert!(relay
        .finish("first", "account", &flow, &answer)
        .await
        .is_err());
    let body = |h: &str| {
        serde_json::to_vec(&json!({"subscription":relay.google.cfg.subscription,"message":{"messageId":"id","data":STANDARD.encode(json!({"emailAddress":"synthetic@example.invalid","historyId":h}).to_string())}})).unwrap()
    };
    for invalid in &bad_claims {
        assert!(relay.webhook(invalid, &body("800")).await.is_err());
    }
    let mut wrong_sub: Value = serde_json::from_slice(&body("800")).unwrap();
    wrong_sub["subscription"] = json!("projects/else/subscriptions/other");
    assert!(relay
        .webhook(&jwt, &serde_json::to_vec(&wrong_sub).unwrap())
        .await
        .is_err());
    assert!(relay.webhook(&wrong, &body("500")).await.is_err());
    assert!(relay.webhook("unsigned", &body("500")).await.is_err());
    relay.webhook(&jwt, &body("100")).await.unwrap();
    assert!(db.gmail_grant_due(now()).unwrap().is_empty()); // Google's immediate enrollment notification
    m.mail.store(102, Ordering::Relaxed);
    relay.webhook(&jwt, &body("102")).await.unwrap();
    relay.webhook(&jwt, &body("101")).await.unwrap();
    let grant = db.gmail_grant_due(now()).unwrap().pop().unwrap();
    assert_eq!(grant.pending, "102");
    relay.process(&grant).await.unwrap();
    let payloads = relay
        .dispatcher
        .gmail_fixture
        .as_ref()
        .unwrap()
        .lock()
        .await;
    assert_eq!(payloads.len(), 1);
    assert_eq!(payloads[0]["pebble"]["cursor"], "102");
    assert!(!payloads[0].to_string().contains("example.invalid"));
    drop(payloads);
    assert_eq!(m.history_pages.load(Ordering::Relaxed), 1);
    relay.webhook(&jwt, &body("102")).await.unwrap();
    assert!(db.gmail_grant_due(now()).unwrap().is_empty());
    m.mail.store(103, Ordering::Relaxed);
    relay.webhook(&jwt, &body("103")).await.unwrap();
    let grant = db.gmail_grant_due(now()).unwrap().pop().unwrap();
    relay.process(&grant).await.unwrap();
    assert_eq!(
        relay
            .dispatcher
            .gmail_fixture
            .as_ref()
            .unwrap()
            .lock()
            .await
            .len(),
        1
    );
    m.mail.store(109, Ordering::Relaxed);
    m.expired.store(true, Ordering::Relaxed);
    relay.webhook(&jwt, &body("109")).await.unwrap();
    let grant = db.gmail_grant_due(now()).unwrap().pop().unwrap();
    relay.process(&grant).await.unwrap();
    assert_eq!(m.calls.load(Ordering::Relaxed), 2);
    assert_eq!(
        relay
            .dispatcher
            .gmail_fixture
            .as_ref()
            .unwrap()
            .lock()
            .await
            .len(),
        1
    );
    // Fresh database handle + empty process memory read the encrypted offline grant and persistent cursor.
    let second = GmailRelay {
        beta: None,
        google: Google::new(cfg.clone()).unwrap().fixture(&base),
        db: open(),
        dispatcher: Arc::new(PushDispatcher::new(None, None).unwrap()),
        links: Mutex::default(),
        access: Mutex::default(),
        upstream: Mutex::new(()),
        wake: Notify::new(),
    };
    m.mail.store(113, Ordering::Relaxed);
    relay.webhook(&jwt, &body("113")).await.unwrap();
    let observed = db.gmail_grant_due(now()).unwrap().pop().unwrap();
    assert_eq!(observed.cursor, "109");
    second.process_due(now()).await; // No APNs service configured in restarted fixture: do not mark event sent.
    assert_eq!(db.gmail_grant_due(now() + 130).unwrap()[0].cursor, "109");
    db.gmail_defer(&observed.revision, now());
    relay.process_due(now()).await;
    assert_eq!(db.gmail_grant_due(now() + 700).unwrap()[0].cursor, "113");
    assert_eq!(
        relay
            .dispatcher
            .gmail_fixture
            .as_ref()
            .unwrap()
            .lock()
            .await
            .len(),
        2
    );
    // Daily renewal doesn't replace the last delivered cursor; an early access-token 401 is not a revoked refresh grant.
    let stamp = now();
    db.gmail_renew(&observed.revision, stamp + 4 * 86400, stamp - 86401)
        .unwrap();
    db.gmail_defer(&observed.revision, stamp);
    m.unauthorized.store(true, Ordering::Relaxed);
    relay.process_due(stamp).await;
    assert!(db.gmail_enabled("first", "account"));
    assert_eq!(m.calls.load(Ordering::Relaxed), 3);
    db.gmail_defer(&observed.revision, now());
    let old_refresh = m.refresh.load(Ordering::Relaxed);
    relay.process_due(now()).await;
    assert!(m.refresh.load(Ordering::Relaxed) > old_refresh);
    assert_eq!(
        relay
            .dispatcher
            .gmail_fixture
            .as_ref()
            .unwrap()
            .lock()
            .await
            .len(),
        2
    );
    // A second device needs independent consent. Removing the first cannot stop the shared mailbox upstream.
    let (other, auth) = relay.start("other", "account", None).await.unwrap();
    let u = reqwest::Url::parse(&auth).unwrap();
    let p = u.query_pairs().collect::<HashMap<_, _>>();
    let pc = relay.callback(&p["state"], "second-grant").await.unwrap();
    relay.finish("other", "account", &other, &pc).await.unwrap();
    relay.remove("first", "account").await.unwrap();
    assert_eq!(m.stops.load(Ordering::Relaxed), 0);
    assert!(db.gmail_enabled("other", "account"));
    relay.remove("other", "account").await.unwrap();
    assert_eq!(m.stops.load(Ordering::Relaxed), 1);
    relay.webhook(&jwt, &body("111")).await.unwrap();
    assert!(db.gmail_grant_due(now() + 900000).unwrap().is_empty());
    // A revoked offline grant is cleared only on Google's explicit invalid_grant, unlike an access-token 401.
    let (f, link) = relay
        .start("first", "account", Some("synthetic@example.invalid"))
        .await
        .unwrap();
    let url = reqwest::Url::parse(&link).unwrap();
    let x = url.query_pairs().collect::<HashMap<_, _>>();
    let p = relay.callback(&x["state"], "third").await.unwrap();
    relay.finish("first", "account", &f, &p).await.unwrap();
    let (r, _) = db.gmail_bound("first", "account").unwrap();
    db.gmail_defer(&r, now());
    m.revoked.store(true, Ordering::Relaxed);
    relay.process_due(now()).await;
    assert!(!db.gmail_enabled("first", "account"));
    server.abort();
}

/// Inbound alert eligibility is based on delivery into *the recipient's* Inbox.
/// The synthetic provider knows From, but Pebble's field mask must never request it.
#[tokio::test]
async fn recipient_inbox_not_sender_service_decides_alert() {
    const CASES: [(&str, &[&str], bool); 7] = [
        ("sender@sender-gmail.invalid", &["INBOX", "UNREAD"], true),
        ("sender@sender-qq.invalid", &["INBOX"], true),
        (
            "sender@company.invalid",
            &["INBOX", "CATEGORY_UPDATES"],
            true,
        ),
        ("synthetic@owner.invalid", &["SENT", "INBOX"], true),
        ("synthetic@owner.invalid", &["SENT"], false),
        ("sender@company.invalid", &["IMPORTANT"], false),
        ("sender@sender-qq.invalid", &["SPAM"], false),
    ];
    let fixture = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", fixture.local_addr().unwrap());
    let server = tokio::spawn(async move {
        while let Ok((stream, _)) = fixture.accept().await {
            tokio::spawn(async move {
                let svc = service_fn(|r: hyper::Request<hyper::body::Incoming>| async move {
                    assert_eq!(r.method(), hyper::Method::GET);
                    let u = reqwest::Url::parse(&format!("http://localhost{}", r.uri())).unwrap();
                    let q = u.query_pairs().collect::<HashMap<_, _>>();
                    let response = if u.path() == "/gmail/history" {
                        assert_eq!(q["labelId"], "INBOX");
                        assert_eq!(q["historyTypes"], "messageAdded");
                        assert_eq!(q["fields"],"historyId,nextPageToken,history(id,messagesAdded(message(id,labelIds)))");
                        let start = q["startHistoryId"].parse::<usize>().unwrap();
                        let id = format!("fixture{start}");
                        // Default Gmail history can return only an id. Even here, From/headers/body must not be requested.
                        json!({"historyId":(start+1).to_string(),"history":[{"id":(start+1).to_string(),"messagesAdded":[{"message":{"id":id}}]}]})
                    } else {
                        let seq = u
                            .path()
                            .strip_prefix("/gmail/messages/fixture")
                            .unwrap()
                            .parse::<usize>()
                            .unwrap();
                        assert_eq!(q["format"], "minimal");
                        assert_eq!(q["fields"], "id,labelIds");
                        let (_private_sender, labels, _) = CASES[seq - 1];
                        json!({"id":format!("fixture{seq}"),"labelIds":labels})
                    };
                    Ok::<_, Infallible>(hyper::Response::new(Full::new(Bytes::from(
                        response.to_string(),
                    ))))
                });
                let _ = hyper::server::conn::http1::Builder::new()
                    .serve_connection(TokioIo::new(stream), svc)
                    .await;
            });
        }
    });
    let cfg = Config {
        origin: "https://example.invalid".into(),
        topic: "projects/demo/topics/mail".into(),
        subscription: "projects/demo/subscriptions/mail".into(),
        signer: "test@demo.iam.gserviceaccount.com".into(),
        signer_sub: "123456789".into(),
        pilot: "0".repeat(64),
        invite_bindings: vec![],
        additional_test_pilot: None,
        client: "test-only".into(),
        secret: "synthetic".into(),
    };
    let g = Google::new(cfg).unwrap().fixture(&url);
    for (i, (_, _, want)) in CASES.iter().enumerate() {
        let start = i as u64 + 1;
        assert_eq!(
            g.history("synthetic-access", start).await.unwrap(),
            (start + 1, *want)
        );
    }
    server.abort();
}

#[tokio::test]
async fn three_identity_bound_invites_deny_everything_else_before_consent() {
    let names = [
        "once@example.invalid",
        "twice@example.invalid",
        "third@example.invalid",
    ];
    let digest_for = |account: &str, email: &str| {
        hex::encode(Sha256::digest(
            format!("pebble-invite-v2\0first\0{account}\0{email}").as_bytes(),
        ))
    };
    let digits = names
        .iter()
        .enumerate()
        .map(|(i, email)| digest_for(&format!("account-{i}"), email))
        .collect::<Vec<_>>();
    let list = crate::gmail_google::parse_invite_bindings(&digits.join("\n")).unwrap();
    assert_eq!(list.len(), 3);
    let reference = hex::encode(Sha256::digest(
        b"pebble-invite-v2\0synthetic\0gmail\0abc@example.invalid",
    ));
    assert_eq!(
        reference,
        "92e7b3c965467ae8474d04c5531c048ff53930083a1e7f12207d275272c5b0d7"
    );
    assert!(crate::gmail_google::parse_invite_bindings("").is_err());
    assert!(crate::gmail_google::parse_invite_bindings(" * ").is_err());
    assert!(
        crate::gmail_google::parse_invite_bindings(&format!("{}\n{}", digits[0], digits[0]))
            .is_err()
    );
    assert!(crate::gmail_google::parse_invite_bindings(&format!(
        "{}\n{}",
        digits.join("\n"),
        "a".repeat(64)
    ))
    .is_err());
    let g = Google::new(Config {
        origin: "https://example.invalid".into(),
        topic: "projects/fixture/topics/mail".into(),
        subscription: "projects/fixture/subscriptions/mail".into(),
        signer: "push@fixture.iam.gserviceaccount.com".into(),
        signer_sub: "13843844".into(),
        pilot: String::new(),
        invite_bindings: list,
        additional_test_pilot: None,
        client: "fixture-only".into(),
        secret: "fixture-only".into(),
    })
    .unwrap();
    let db = Arc::new(
        PushDb::open_in_memory(
            pebble_crypto::CryptoService::from_key_hex(&"11".repeat(32)).unwrap(),
        )
        .unwrap(),
    );
    db.gmail_setup().unwrap();
    db.register_device(
        "first",
        PushPlatform::Ios,
        "fixture-only",
        "com.vitta.pebble",
        None,
    )
    .unwrap();
    let relay = GmailRelay {
        beta: None,
        google: g,
        db: db.clone(),
        dispatcher: Arc::new(PushDispatcher::new(None, None).unwrap()),
        links: Mutex::default(),
        access: Mutex::default(),
        upstream: Mutex::new(()),
        wake: Notify::new(),
    };
    for (i, address) in names.iter().enumerate() {
        let id = format!("account-{i}");
        assert!(relay.start("first", &id, Some(address)).await.is_ok());
        assert!(relay.start("other", &id, Some(address)).await.is_err());
        assert!(relay
            .start("first", &id, Some("not-invited@example.invalid"))
            .await
            .is_err());
        assert!(!db.gmail_enabled("first", &id));
        assert!(db.gmail_email("first", &id).is_none());
    }
    assert!(relay
        .start("first", "account-1", Some(names[0]))
        .await
        .is_err());
}

#[tokio::test]
async fn signed_invitation_to_google_oauth_to_pubsub_to_private_apns() {
    use crate::{gmail_beta::{self,Gate},http::{handle_request,ServerState},watchers::WatcherSupervisor};
    use http::{Request,StatusCode};
    use ring::signature::{Ed25519KeyPair,KeyPair};
    let key = |n| Ed25519KeyPair::from_seed_unchecked(&[n;32]).unwrap();
    let device=key(4);
    let wrong=key(5);
    let mismatch=key(6);
    let account = "a".repeat(64);
    let account2 = "b".repeat(64);
    let id=gmail_beta::hex_hash(device.public_key().as_ref());
    let id2=gmail_beta::hex_hash(mismatch.public_key().as_ref());
    let email="synthetic@example.invalid";
    let email2="other@example.invalid";
    let invite=B64.encode([8u8;32]);
    let beta_bind=gmail_beta::binding(&id,&account,email);
    let bind2=gmail_beta::binding(&id2,&account2,email2);
    let config_rows=json!([
       {"device":id,"account":account,"binding":beta_bind,"invite_hash":gmail_beta::hex_hash([8u8;32]),"expires":now()+3600},
       {"device":id2,"account":account2,"binding":bind2,"invite_hash":gmail_beta::hex_hash([7u8;32]),"expires":now()+3600}
    ]);
    let invite_bindings=vec![beta_bind,bind2];
    assert!(Gate::parse(&json!([config_rows[0],config_rows[0]]).to_string(),&invite_bindings).is_err());
    assert!(Gate::parse(&json!([config_rows[0],config_rows[1],config_rows[1],config_rows[0]]).to_string(),&invite_bindings).is_err());

    let signing=Signing::new();
    let m=Arc::new(Mock {
        mail:100.into(), calls:0.into(), refresh:0.into(), expired:false.into(),
        unauthorized:false.into(), stops:0.into(), revoked:false.into(), history_pages:0.into()
    });
    let (base,task)=boot_google(signing.n.clone(),m.clone()).await;
    let cfg=Config {
        pilot:"".into(), invite_bindings:invite_bindings.clone(), additional_test_pilot:None,
        origin:"https://beta.example.invalid".into(), topic:"projects/demo/topics/mail".into(),
        subscription:"projects/demo/subscriptions/mail".into(), signer:"push@demo.iam.gserviceaccount.com".into(),
        signer_sub:"1234567890".into(), client:"fake-web-client".into(), secret:"fixture-only".into()
    };
    let db=Arc::new(PushDb::open_in_memory(pebble_crypto::CryptoService::from_key_hex(&"44".repeat(32)).unwrap()).unwrap());
    db.gmail_setup().unwrap();
    db.gmail_beta_setup().unwrap();
    let mut sink=PushDispatcher::new(None,None).unwrap();
    sink.gmail_fixture=Some(Mutex::new(Vec::new()));
    let sink=Arc::new(sink);
    let relay=Arc::new(GmailRelay {
        beta:Some(Gate::parse(&config_rows.to_string(),&invite_bindings).unwrap()), google:Google::new(cfg.clone()).unwrap().fixture(&base),
        db:db.clone(), dispatcher:sink.clone(), links:Mutex::default(), access:Mutex::default(),upstream:Mutex::new(()),wake:Notify::new()
    });
    let state=Arc::new(ServerState {
        db:db.clone(),dispatcher:sink.clone(),supervisor:Arc::new(WatcherSupervisor::new(db.clone(),sink.clone())),
        gmail:Some(relay.clone()),beta_isolated:true,outlook_webhook_secret:None
    });
    let signed=|key:&Ed25519KeyPair, n:u8, ts:i64, body:Value| {
        let bytes=Bytes::from(serde_json::to_vec(&body).unwrap());
        let nonce=B64.encode([n;16]);
        let text=gmail_beta::signed_message(gmail_beta::PATH,ts,&nonce,&bytes);
        Request::post(gmail_beta::PATH)
            .header("x-pebble-beta-key",B64.encode(key.public_key().as_ref()))
            .header("x-pebble-beta-timestamp",ts.to_string())
            .header("x-pebble-beta-nonce",nonce)
            .header("x-pebble-beta-signature",B64.encode(key.sign(text.as_bytes()).as_ref()))
            .body(bytes).unwrap()
    };
    let call=|r|handle_request(state.clone(),r);
    let body=|op:&str|json!({"op":op,"account":account,"email":email});
    let status=|| body("status");
    let mut start=body("start");
    start["invite"]=json!(invite);
    start["apns"]=json!("e9".repeat(32));
    for path in ["/v1/devices/register","/v1/watches/fake","/v1/webhooks/outlook","/v1/gmail/connection/start"] {
        assert_eq!(call(Request::post(path).body(Bytes::new()).unwrap()).await.status(),StatusCode::NOT_FOUND);
    }
    assert_eq!(call(signed(&wrong,1,now(),start.clone())).await.status(),StatusCode::UNAUTHORIZED);
    let mut fourth=start.clone(); fourth["email"]=json!("fourth@example.invalid");
    assert_eq!(call(signed(&device,1,now(),fourth)).await.status(),StatusCode::UNAUTHORIZED);
    let mut stolen=start.clone(); stolen["account"]=json!(account2); stolen["email"]=json!(email2);
    assert_eq!(call(signed(&mismatch,1,now(),stolen.clone())).await.status(),StatusCode::UNAUTHORIZED);
    let initial=call(signed(&device,2,now(),status())).await;
    assert_eq!(initial.status(),StatusCode::OK);
    let initial:Value=serde_json::from_slice(&initial.into_body().collect().await.unwrap().to_bytes()).unwrap();
    assert_eq!(initial["needs_invite"],true);
    assert_eq!(call(signed(&device,3,now()-91,start.clone())).await.status(),StatusCode::UNAUTHORIZED);
    let request=signed(&device,3,now(),start.clone());
    let (parts,_)=request.into_parts();
    let mut altered=start.clone(); altered["apns"]=json!("aa".repeat(32));
    assert_eq!(call(Request::from_parts(parts,Bytes::from(altered.to_string()))).await.status(),StatusCode::UNAUTHORIZED);
    let ts=now();
    let opened=call(signed(&device,4,ts,start.clone())).await;
    assert_eq!(opened.status(),StatusCode::OK);
    assert_eq!(call(signed(&device,4,ts,start.clone())).await.status(),StatusCode::UNAUTHORIZED);
    let first:Value=serde_json::from_slice(&opened.into_body().collect().await.unwrap().to_bytes()).unwrap();
    let u=reqwest::Url::parse(first["url"].as_str().unwrap()).unwrap();
    let original=u.query_pairs().collect::<HashMap<_,_>>();
    let failure=call(Request::get(format!("/v1/gmail/oauth/callback?state={}&error=access_denied",original["state"])).body(Bytes::new()).unwrap()).await;
    assert_eq!(failure.status(),StatusCode::BAD_REQUEST);
    let page=failure.into_body().collect().await.unwrap().to_bytes();
    assert!(String::from_utf8_lossy(&page).contains("Google 没有授予这次权限"));
    assert_eq!(relay.callback(&original["state"],"cannot-replay-state").await,Err(BrowserError::InvalidState));
    let check=call(signed(&device,10,now(),status())).await;
    let check:Value=serde_json::from_slice(&check.into_body().collect().await.unwrap().to_bytes()).unwrap();
    assert_eq!(check["needs_invite"],false);
    assert_eq!(check["enabled"],false);
    let digest=crate::gmail_beta::hex_hash([8u8;32]);
    assert!(!db.gmail_beta_invite_used(&digest).unwrap());
    let mut resumed=start.clone();
    resumed.as_object_mut().unwrap().remove("invite");
    let retry=call(signed(&device,5,now(),resumed)).await;
    assert_eq!(retry.status(),StatusCode::OK);
    let opened:Value=serde_json::from_slice(&retry.into_body().collect().await.unwrap().to_bytes()).unwrap();
    let u=reqwest::Url::parse(opened["url"].as_str().unwrap()).unwrap();
    let qp=u.query_pairs().collect::<HashMap<_,_>>();
    assert_eq!(qp["scope"],SCOPE);
    assert_eq!(db.stats().unwrap(),(0,0));
    assert_eq!(m.calls.load(Ordering::Relaxed),0);
    stolen["invite"]=json!(B64.encode([7u8;32]));
    let not_mine=call(signed(&mismatch,2,now(),stolen)).await;
    assert_eq!(not_mine.status(),StatusCode::OK);
    let not_mine:Value=serde_json::from_slice(&not_mine.into_body().collect().await.unwrap().to_bytes()).unwrap();
    let other=reqwest::Url::parse(not_mine["url"].as_str().unwrap()).unwrap();
    let other=other.query_pairs().collect::<HashMap<_,_>>();
    assert_eq!(relay.callback(&other["state"],"demo-wrong-user").await,Err(BrowserError::WrongMailbox));
    let ans=relay.callback(&qp["state"],"demo-matching-user").await.unwrap();
    assert!(!db.gmail_beta_invite_used(&digest).unwrap());
    assert!(relay.callback(&qp["state"],"replayed-google-state").await.is_err());
    let mut finished=body("finish");
    finished["flow"]=opened["flow"].clone();
    finished["code"]=json!(ans);
    assert_eq!(call(signed(&wrong,2,now(),finished.clone())).await.status(),StatusCode::UNAUTHORIZED);
    let result=call(signed(&device,6,now(),finished.clone())).await;
    assert_eq!(result.status(),StatusCode::OK);
    assert_eq!(call(signed(&device,7,now(),finished)).await.status(),StatusCode::BAD_REQUEST);
    assert_eq!(db.stats().unwrap(),(1,1));
    assert!(db.gmail_beta_invite_used(&digest).unwrap());
    assert_eq!(db.gmail_beta_token(&id).unwrap(),"e9".repeat(32));
    let body=|h:&str|Bytes::from(json!({"subscription":cfg.subscription,"message":{"messageId":"fixture-id","data":STANDARD.encode(json!({"emailAddress":email,"historyId":h}).to_string())}}).to_string());
    let j=|aud:&str| signing.jwt(json!({"aud":aud,"iss":"https://accounts.google.com","sub":cfg.signer_sub,"email":cfg.signer,"email_verified":true,"iat":now(),"exp":now()+60}));
    let notify=|jwt:String,h:&str|Request::post("/v1/webhooks/gmail").header("Authorization",format!("Bearer {jwt}")).body(body(h)).unwrap();
    assert_eq!(call(notify(j("https://other.invalid"),"800")).await.status(),StatusCode::FORBIDDEN);
    assert_eq!(call(notify(j(&cfg.audience()),"100")).await.status(),StatusCode::NO_CONTENT);
    assert!(db.gmail_grant_due(now()).unwrap().is_empty());
    m.mail.store(102,Ordering::Relaxed);
    assert_eq!(call(notify(j(&cfg.audience()),"102")).await.status(),StatusCode::NO_CONTENT);
    relay.process_due(now()).await;
    let sink=sink.gmail_fixture.as_ref().unwrap();
    {
        let recorded=sink.lock().await;
        assert_eq!(recorded.len(),1);
        assert_eq!(recorded[0],json!({"aps":{"alert":{"title":"Pebble","loc-key":"NEW_MAIL_FALLBACK_TITLE"},"sound":"default","mutable-content":1},
            "pebble_gmail_beta":{"v":1,"slot":account,"message":"sample"}}));
        assert!(recorded[0].to_string().find(email).is_none());
        assert!(recorded[0].get("badge").is_none());
        assert!(recorded[0].get("pebble").is_none());
    }
    assert_eq!(call(notify(j(&cfg.audience()),"102")).await.status(),StatusCode::NO_CONTENT);
    relay.process_due(now()).await;
    assert_eq!(sink.lock().await.len(),1);
    let removal=call(signed(&device,8,now(),json!({"op":"remove","account":account,"email":email}))).await;
    assert_eq!(removal.status(),StatusCode::OK);
    assert_eq!(db.stats().unwrap(),(0,0));
    assert!(db.gmail_beta_token(&id).is_err());
    assert_eq!(call(signed(&device,9,now(),start)).await.status(),StatusCode::UNAUTHORIZED);
    assert_eq!(m.stops.load(Ordering::Relaxed),1);
    task.abort();
}

