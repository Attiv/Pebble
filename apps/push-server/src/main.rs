mod config;
mod db;
mod dispatch;
mod http;
mod jwt;
mod watchers;

use crate::config::PushServerConfig;
use crate::db::PushDb;
use crate::dispatch::PushDispatcher;
use crate::http::{handle_hyper_request, ServerState};
use crate::watchers::WatcherSupervisor;
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper_util::rt::TokioIo;
use pebble_crypto::CryptoService;
use std::net::SocketAddr;
use std::sync::Arc;
use tokio::net::TcpListener;
use tracing::{error, info, warn};

#[tokio::main]
async fn main() {
    let filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| "pebble_push_server=info,pebble_mail=warn".into());
    tracing_subscriber::fmt().with_env_filter(filter).init();

    let cfg = match PushServerConfig::from_env() {
        Ok(c) => c,
        Err(e) => {
            error!("Push server configuration error: {e}");
            std::process::exit(1);
        }
    };

    let crypto = CryptoService::from_key_hex(&cfg.master_key_hex).expect("validated master key");
    let db = Arc::new(PushDb::open(&cfg.db_path, crypto).expect("failed to open push DB"));
    let dispatcher =
        Arc::new(PushDispatcher::new(cfg.apns.clone(), cfg.fcm.clone()).expect("dispatcher init"));
    let supervisor = Arc::new(WatcherSupervisor::new(
        Arc::clone(&db),
        Arc::clone(&dispatcher),
    ));

    supervisor.sync_all_from_db().await;

    let state = Arc::new(ServerState {
        db,
        dispatcher,
        supervisor,
        gmail_webhook_token: cfg.gmail_webhook_token,
        outlook_webhook_secret: cfg.outlook_webhook_secret,
    });

    let addr: SocketAddr = cfg
        .bind_addr
        .parse()
        .expect("invalid PUSH_BIND_ADDR socket address");
    let listener = TcpListener::bind(addr)
        .await
        .expect("failed to bind push server TCP listener");

    info!(
        "pebble-push-server listening on http://{addr} (apns={}, fcm={})",
        cfg.apns.is_some(),
        cfg.fcm.is_some()
    );

    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(conn) => conn,
            Err(e) => {
                warn!("TCP accept error: {e}");
                continue;
            }
        };
        let state = Arc::clone(&state);
        tokio::spawn(async move {
            let io = TokioIo::new(stream);
            let svc = service_fn(move |req| handle_hyper_request(Arc::clone(&state), req));
            if let Err(err) = http1::Builder::new().serve_connection(io, svc).await {
                warn!("HTTP connection error from {peer}: {err}");
            }
        });
    }
}
