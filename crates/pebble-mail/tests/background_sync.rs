use pebble_core::{new_id, now_timestamp, Account, ProviderType};
use pebble_mail::{
    ConnectionSecurity, ImapConfig, ImapMailProvider, SyncConfig, SyncTrigger, SyncWorker,
};
use pebble_store::Store;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{mpsc, watch};
use tokio::task::{JoinHandle, JoinSet};

const MAIL: &str = "From: sender@example.com\r\nTo: user@example.com\r\nSubject: Background delivery\r\nMessage-ID: <background@example.com>\r\n\r\nDelivered without a window focus event.\r\n";
const DEADLINE: Duration = Duration::from_secs(5);

struct TestImap {
    config: ImapConfig,
    arrived: Arc<AtomicBool>,
    idle_rx: mpsc::UnboundedReceiver<()>,
    server: JoinHandle<()>,
}

impl Drop for TestImap {
    fn drop(&mut self) {
        self.server.abort();
    }
}

impl TestImap {
    async fn start(supports_idle: bool, disconnect_idle: bool) -> Self {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let arrived = Arc::new(AtomicBool::new(false));
        let mailbox = Arc::clone(&arrived);
        let (idle_tx, idle_rx) = mpsc::unbounded_channel();
        let server = tokio::spawn(async move {
            let mut connections = JoinSet::new();
            loop {
                let (stream, _) = listener.accept().await.unwrap();
                let arrived = Arc::clone(&mailbox);
                let idle_tx = idle_tx.clone();
                connections.spawn(async move {
                    let mut stream = BufReader::new(stream);
                    stream.get_mut().write_all(b"* OK test server\r\n").await.unwrap();
                    let mut command = String::new();
                    loop {
                        command.clear();
                        if stream.read_line(&mut command).await.unwrap() == 0 {
                            return;
                        }
                        let (tag, query) = command.trim_end().split_once(' ').unwrap();
                        let exists = u32::from(arrived.load(Ordering::SeqCst));
                        let response = if query.starts_with("LOGIN ") {
                            format!("{tag} OK logged in\r\n")
                        } else if query == "CAPABILITY" {
                            let idle = if supports_idle { " IDLE" } else { "" };
                            format!("* CAPABILITY IMAP4rev1{idle}\r\n{tag} OK capabilities\r\n")
                        } else if query.starts_with("LIST ") {
                            format!("* LIST (\\Inbox) \"/\" \"INBOX\"\r\n{tag} OK listed\r\n")
                        } else if query.starts_with("SELECT ") {
                            format!("* {exists} EXISTS\r\n* OK [UIDVALIDITY 7] stable\r\n* OK [UIDNEXT {}] next\r\n{tag} OK selected\r\n", exists + 1)
                        } else if query.starts_with("UID SEARCH ") {
                            let uids = if exists == 1 { " 1" } else { "" };
                            format!("* SEARCH{uids}\r\n{tag} OK searched\r\n")
                        } else if query.starts_with("FETCH ") || query.starts_with("UID FETCH ") {
                            assert!(query.contains("BODY.PEEK[]"), "unexpected fetch: {query}");
                            format!("* 1 FETCH (UID 1 BODY[] {{{}}}\r\n{MAIL})\r\n{tag} OK fetched\r\n", MAIL.len())
                        } else if query == "IDLE" {
                            let _ = idle_tx.send(());
                            if disconnect_idle {
                                return;
                            }
                            stream.get_mut().write_all(b"+ idling\r\n").await.unwrap();
                            let mut done = String::new();
                            if stream.read_line(&mut done).await.unwrap() == 0 {
                                return;
                            }
                            assert_eq!(done.trim(), "DONE");
                            format!("{tag} OK idle ended\r\n")
                        } else if query == "LOGOUT" {
                            stream.get_mut().write_all(format!("* BYE\r\n{tag} OK logout\r\n").as_bytes()).await.unwrap();
                            return;
                        } else {
                            panic!("unexpected IMAP command: {query}");
                        };
                        stream.get_mut().write_all(response.as_bytes()).await.unwrap();
                    }
                });
            }
        });
        Self {
            config: ImapConfig {
                host: "127.0.0.1".into(),
                port,
                username: "test".into(),
                password: "test".into(),
                security: ConnectionSecurity::Plain,
                accept_invalid_certs: false,
                proxy: None,
            },
            arrived,
            idle_rx,
            server,
        }
    }
}

async fn assert_background_delivery(supports_idle: bool, disconnect_idle: bool) {
    let mut server = TestImap::start(supports_idle, disconnect_idle).await;
    let store = Arc::new(Store::open_in_memory().unwrap());
    let now = now_timestamp();
    let account = Account {
        id: new_id(),
        account_label: None,
        provider_display_name: None,
        email: "user@example.com".into(),
        display_name: "Test".into(),
        color: None,
        provider: ProviderType::Imap,
        created_at: now,
        updated_at: now,
    };
    store.insert_account(&account).unwrap();
    let (stop_tx, stop_rx) = watch::channel(false);
    let (trigger_tx, trigger_rx) = mpsc::unbounded_channel();
    let (message_tx, mut message_rx) = mpsc::unbounded_channel();
    let (progress_tx, mut progress_rx) = mpsc::unbounded_channel();
    let worker = SyncWorker::new(
        &account.id,
        Arc::new(ImapMailProvider::new(server.config.clone())),
        Arc::clone(&store),
        stop_rx,
        std::env::temp_dir(),
    )
    .with_message_tx(message_tx)
    .with_progress_tx(progress_tx);
    let mut workers = JoinSet::new();
    workers.spawn(async move {
        worker
            .run(
                SyncConfig {
                    poll_interval_secs: 1,
                    ..Default::default()
                },
                Some(trigger_rx),
            )
            .await;
    });
    tokio::time::timeout(DEADLINE, async {
        loop {
            let progress = progress_rx
                .recv()
                .await
                .expect("worker stopped during startup");
            assert_ne!(progress.status, "error", "startup failed: {progress:?}");
            if progress.status == "completed" && progress.phase == "initial" {
                break;
            }
        }
        trigger_tx.send(SyncTrigger::WindowBlur).unwrap();
        if supports_idle {
            server
                .idle_rx
                .recv()
                .await
                .expect("IDLE watcher never started");
            // Drain the startup catch-up before simulating a later delivery.
            loop {
                let progress = progress_rx
                    .recv()
                    .await
                    .expect("worker stopped before catch-up");
                if progress.status == "completed" && progress.phase == "poll" {
                    break;
                }
            }
        }
    })
    .await
    .expect("background worker did not become ready");

    server.arrived.store(true, Ordering::SeqCst);
    let delivered = tokio::time::timeout(DEADLINE, message_rx.recv()).await;
    stop_tx.send(true).unwrap();
    tokio::time::timeout(DEADLINE, workers.join_next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let delivered = delivered
        .expect("background mail was not fetched without a focus event")
        .unwrap();
    assert_eq!(delivered.message.subject, "Background delivery");
    assert!(
        delivered.notify,
        "background delivery must be eligible for notification"
    );
    assert!(store.get_message(&delivered.message.id).unwrap().is_some());
}

#[tokio::test]
async fn background_polling_delivers_without_window_focus() {
    assert_background_delivery(false, false).await;
}

#[tokio::test]
async fn background_delivery_does_not_depend_on_idle_push() {
    assert_background_delivery(true, false).await;
}

#[tokio::test]
async fn background_delivery_continues_while_idle_reconnects() {
    assert_background_delivery(true, true).await;
}
