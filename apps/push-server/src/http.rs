use crate::db::{valid_watch_inventory_id, PushDb, PushPlatform, WATCH_INVENTORY_PAGE_SIZE};
use crate::dispatch::{PushDispatcher, WakeupSignal};
use crate::watchers::WatcherSupervisor;
use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use bytes::Bytes;
use http::{header, Method, Request, Response, StatusCode};
use http_body_util::{BodyExt, Full};
use serde::{Deserialize, Serialize};
use std::sync::Arc;

pub struct ServerState {
    pub db: Arc<PushDb>,
    pub dispatcher: Arc<PushDispatcher>,
    pub supervisor: Arc<WatcherSupervisor>,
    pub gmail_webhook_token: Option<String>,
    pub outlook_webhook_secret: Option<String>,
}

#[derive(Debug, Deserialize)]
struct RegisterDeviceReq {
    device_id: String,
    platform: String,
    push_token: String,
    #[serde(default = "default_bundle_id")]
    bundle_id: String,
}

fn default_bundle_id() -> String {
    "com.vitta.pebble".to_string()
}

#[derive(Debug, Serialize)]
struct RegisterDeviceResp {
    device_id: String,
    device_secret: String,
}

#[derive(Debug, Deserialize)]
struct UpsertWatchReq {
    provider: String,
    email: String,
    #[serde(default)]
    cursor: Option<String>,
    #[serde(default)]
    watch_secret: Option<serde_json::Value>,
}

#[derive(Debug, Deserialize)]
struct PubSubEnvelope {
    message: PubSubMessage,
}

#[derive(Debug, Deserialize)]
struct PubSubMessage {
    data: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GmailPubSubPayload {
    email_address: String,
    history_id: serde_json::Value,
}

#[derive(Debug, Deserialize)]
struct OutlookNotificationBatch {
    #[serde(default)]
    value: Vec<OutlookNotificationItem>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct OutlookNotificationItem {
    #[serde(default)]
    client_state: Option<String>,
    #[serde(default)]
    resource: Option<String>,
    #[serde(default)]
    resource_data: Option<serde_json::Value>,
}

fn json_response(status: StatusCode, body: serde_json::Value) -> Response<Full<Bytes>> {
    Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, "application/json")
        .body(Full::new(Bytes::from(body.to_string())))
        .unwrap()
}

fn text_response(status: StatusCode, body: impl Into<String>) -> Response<Full<Bytes>> {
    Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, "text/plain; charset=utf-8")
        .body(Full::new(Bytes::from(body.into())))
        .unwrap()
}

fn extract_bearer_credentials(req: &Request<Bytes>) -> Option<(String, String)> {
    let header_val = req.headers().get(header::AUTHORIZATION)?.to_str().ok()?;
    let token = header_val.strip_prefix("Bearer ")?.trim();
    let (device_id, secret) = token.split_once(':')?;
    if device_id.is_empty() || secret.is_empty() {
        return None;
    }
    Some((device_id.to_string(), secret.to_string()))
}

fn authenticate_request(
    state: &ServerState,
    req: &Request<Bytes>,
) -> Result<String, Box<Response<Full<Bytes>>>> {
    let Some((device_id, secret)) = extract_bearer_credentials(req) else {
        return Err(Box::new(json_response(
            StatusCode::UNAUTHORIZED,
            serde_json::json!({ "error": "Missing or malformed Authorization bearer token" }),
        )));
    };
    match state.db.authenticate_device(&device_id, &secret) {
        Ok(true) => Ok(device_id),
        Ok(false) => Err(Box::new(json_response(
            StatusCode::UNAUTHORIZED,
            serde_json::json!({ "error": "Invalid device credentials" }),
        ))),
        Err(e) => Err(Box::new(json_response(
            StatusCode::INTERNAL_SERVER_ERROR,
            serde_json::json!({ "error": e }),
        ))),
    }
}

fn query_param(uri: &http::Uri, key: &str) -> Option<String> {
    let query = uri.query()?;
    for pair in query.split('&') {
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        if k == key {
            return Some(percent_decode(v));
        }
    }
    None
}

fn percent_decode(input: &str) -> String {
    let mut out = Vec::with_capacity(input.len());
    let bytes = input.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex_str) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(val) = u8::from_str_radix(hex_str, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
        } else if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub async fn handle_hyper_request(
    state: Arc<ServerState>,
    req: Request<hyper::body::Incoming>,
) -> Result<Response<Full<Bytes>>, std::convert::Infallible> {
    let (parts, body) = req.into_parts();
    let collected = match body.collect().await {
        Ok(c) => c.to_bytes(),
        Err(e) => {
            return Ok(json_response(
                StatusCode::BAD_REQUEST,
                serde_json::json!({ "error": format!("Failed to read request body: {e}") }),
            ));
        }
    };
    if collected.len() > 256 * 1024 {
        return Ok(json_response(
            StatusCode::PAYLOAD_TOO_LARGE,
            serde_json::json!({ "error": "Payload exceeds 256 KiB limit" }),
        ));
    }
    let buffered = Request::from_parts(parts, collected);
    Ok(handle_request(state, buffered).await)
}

pub async fn handle_request(state: Arc<ServerState>, req: Request<Bytes>) -> Response<Full<Bytes>> {
    let method = req.method().clone();
    let path = req.uri().path().to_string();

    match (method, path.as_str()) {
        (Method::GET, "/healthz") => {
            let (devices, watches) = state.db.stats().unwrap_or((0, 0));
            json_response(
                StatusCode::OK,
                serde_json::json!({
                    "status": "ok",
                    "devices": devices,
                    "watches": watches,
                    "platforms": ["ios-apns", "android-fcm"]
                }),
            )
        }
        (Method::POST, "/v1/devices/register") => handle_register_device(&state, &req),
        (Method::GET, "/v1/watches") => handle_watch_inventory(&state, &req),
        (Method::DELETE, "/v1/devices/me") => handle_delete_device(&state, &req).await,
        (Method::PUT, p) if p.starts_with("/v1/watches/") => {
            let account_id = &p["/v1/watches/".len()..];
            handle_upsert_watch(&state, &req, account_id).await
        }
        (Method::DELETE, p) if p.starts_with("/v1/watches/") => {
            let account_id = &p["/v1/watches/".len()..];
            handle_delete_watch(&state, &req, account_id).await
        }
        (Method::POST, "/v1/webhooks/gmail") => handle_gmail_webhook(&state, &req).await,
        (Method::POST, "/v1/webhooks/outlook") => handle_outlook_webhook(&state, &req).await,
        _ => json_response(
            StatusCode::NOT_FOUND,
            serde_json::json!({ "error": "Not found" }),
        ),
    }
}

fn handle_register_device(state: &ServerState, req: &Request<Bytes>) -> Response<Full<Bytes>> {
    let payload: RegisterDeviceReq = match serde_json::from_slice(req.body()) {
        Ok(p) => p,
        Err(e) => {
            return json_response(
                StatusCode::BAD_REQUEST,
                serde_json::json!({ "error": format!("Invalid JSON: {e}") }),
            );
        }
    };
    let device_id = payload.device_id.trim();
    let push_token = payload.push_token.trim();
    if device_id.is_empty() || push_token.is_empty() {
        return json_response(
            StatusCode::BAD_REQUEST,
            serde_json::json!({ "error": "device_id and push_token are required" }),
        );
    }
    let platform = match PushPlatform::parse(&payload.platform) {
        Ok(p) => p,
        Err(e) => {
            return json_response(StatusCode::BAD_REQUEST, serde_json::json!({ "error": e }));
        }
    };
    let existing_secret = extract_bearer_credentials(req)
        .filter(|(id, _)| id == device_id)
        .map(|(_, secret)| secret);

    match state.db.register_device(
        device_id,
        platform,
        push_token,
        payload.bundle_id.trim(),
        existing_secret.as_deref(),
    ) {
        Ok(device_secret) => json_response(
            StatusCode::OK,
            serde_json::to_value(RegisterDeviceResp {
                device_id: device_id.to_string(),
                device_secret,
            })
            .unwrap(),
        ),
        Err(e) if e.contains("Unauthorized") => {
            json_response(StatusCode::UNAUTHORIZED, serde_json::json!({ "error": e }))
        }
        Err(e) => json_response(
            StatusCode::INTERNAL_SERVER_ERROR,
            serde_json::json!({ "error": e }),
        ),
    }
}

async fn handle_delete_device(state: &ServerState, req: &Request<Bytes>) -> Response<Full<Bytes>> {
    let device_id = match authenticate_request(state, req) {
        Ok(id) => id,
        Err(resp) => return *resp,
    };
    state.supervisor.stop_device(&device_id).await;
    match state.db.delete_device(&device_id) {
        Ok(_) => json_response(StatusCode::OK, serde_json::json!({ "deleted": true })),
        Err(e) => json_response(
            StatusCode::INTERNAL_SERVER_ERROR,
            serde_json::json!({ "error": e }),
        ),
    }
}

async fn handle_upsert_watch(
    state: &ServerState,
    req: &Request<Bytes>,
    account_id: &str,
) -> Response<Full<Bytes>> {
    let device_id = match authenticate_request(state, req) {
        Ok(id) => id,
        Err(resp) => return *resp,
    };
    let account_id = account_id.trim();
    if account_id.is_empty() || account_id.contains('/') {
        return json_response(
            StatusCode::BAD_REQUEST,
            serde_json::json!({ "error": "Invalid account_id" }),
        );
    }
    let payload: UpsertWatchReq = match serde_json::from_slice(req.body()) {
        Ok(p) => p,
        Err(e) => {
            return json_response(
                StatusCode::BAD_REQUEST,
                serde_json::json!({ "error": format!("Invalid JSON: {e}") }),
            );
        }
    };
    if let Err(e) = state.db.upsert_watch(
        &device_id,
        account_id,
        &payload.provider,
        &payload.email,
        payload.cursor.as_deref(),
        payload.watch_secret.as_ref(),
    ) {
        return json_response(StatusCode::BAD_REQUEST, serde_json::json!({ "error": e }));
    }
    if matches!(
        payload.provider.to_ascii_lowercase().as_str(),
        "imap" | "pop3"
    ) {
        state.supervisor.restart_watch(&device_id, account_id).await;
    }
    json_response(StatusCode::OK, serde_json::json!({ "ok": true }))
}

fn handle_watch_inventory(state: &ServerState, req: &Request<Bytes>) -> Response<Full<Bytes>> {
    let device_id = match authenticate_request(state, req) {
        Ok(id) => id,
        Err(response) => return *response,
    };
    let after = query_param(req.uri(), "after");
    if after
        .as_deref()
        .is_some_and(|id| !valid_watch_inventory_id(id))
    {
        return json_response(
            StatusCode::BAD_REQUEST,
            serde_json::json!({"error": "Invalid inventory cursor"}),
        );
    }
    match state
        .db
        .list_watch_account_ids(&device_id, after.as_deref())
    {
        Ok(mut ids) => {
            let has_more = ids.len() > WATCH_INVENTORY_PAGE_SIZE;
            ids.truncate(WATCH_INVENTORY_PAGE_SIZE);
            let next_after = if has_more { ids.last().cloned() } else { None };
            json_response(
                StatusCode::OK,
                serde_json::json!({
                    "account_ids": ids,
                    "next_after": next_after,
                }),
            )
        }
        Err(_) => json_response(
            StatusCode::INTERNAL_SERVER_ERROR,
            serde_json::json!({"error": "Watch inventory is unavailable"}),
        ),
    }
}

async fn handle_delete_watch(
    state: &ServerState,
    req: &Request<Bytes>,
    account_id: &str,
) -> Response<Full<Bytes>> {
    let device_id = match authenticate_request(state, req) {
        Ok(id) => id,
        Err(resp) => return *resp,
    };
    state.supervisor.stop_watch(&device_id, account_id).await;
    match state.db.delete_watch(&device_id, account_id) {
        Ok(deleted) => json_response(StatusCode::OK, serde_json::json!({ "deleted": deleted })),
        Err(e) => json_response(
            StatusCode::INTERNAL_SERVER_ERROR,
            serde_json::json!({ "error": e }),
        ),
    }
}

async fn handle_gmail_webhook(state: &ServerState, req: &Request<Bytes>) -> Response<Full<Bytes>> {
    if let Some(expected_token) = state.gmail_webhook_token.as_deref() {
        let provided = query_param(req.uri(), "token").or_else(|| {
            req.headers()
                .get("x-pebble-webhook-token")
                .and_then(|v| v.to_str().ok())
                .map(ToOwned::to_owned)
        });
        if provided.as_deref() != Some(expected_token) {
            return json_response(
                StatusCode::UNAUTHORIZED,
                serde_json::json!({ "error": "Invalid Gmail webhook token" }),
            );
        }
    }

    let envelope: PubSubEnvelope = match serde_json::from_slice(req.body()) {
        Ok(e) => e,
        Err(e) => {
            return json_response(
                StatusCode::BAD_REQUEST,
                serde_json::json!({ "error": format!("Invalid Pub/Sub envelope: {e}") }),
            );
        }
    };
    let decoded = match STANDARD.decode(envelope.message.data.trim().as_bytes()) {
        Ok(b) => b,
        Err(e) => {
            return json_response(
                StatusCode::BAD_REQUEST,
                serde_json::json!({ "error": format!("Invalid Pub/Sub base64 data: {e}") }),
            );
        }
    };
    let payload: GmailPubSubPayload = match serde_json::from_slice(&decoded) {
        Ok(p) => p,
        Err(e) => {
            return json_response(
                StatusCode::BAD_REQUEST,
                serde_json::json!({ "error": format!("Invalid Gmail payload JSON: {e}") }),
            );
        }
    };
    let history_id = match &payload.history_id {
        serde_json::Value::String(s) => s.clone(),
        serde_json::Value::Number(n) => n.to_string(),
        _ => String::new(),
    };

    let targets = match state
        .db
        .find_targets_by_provider_email("gmail", &payload.email_address)
    {
        Ok(t) => t,
        Err(e) => {
            return json_response(
                StatusCode::INTERNAL_SERVER_ERROR,
                serde_json::json!({ "error": e }),
            );
        }
    };

    let mut dispatched = 0u32;
    for target in targets {
        if !history_id.is_empty() {
            if let (Some(prev), Ok(next_num)) = (
                target
                    .watch
                    .cursor_state
                    .as_deref()
                    .and_then(|s| s.parse::<u64>().ok()),
                history_id.parse::<u64>(),
            ) {
                if next_num <= prev {
                    continue;
                }
            }
            let _ = state.db.update_watch_cursor(
                &target.device.device_id,
                &target.watch.account_id,
                &history_id,
            );
        }
        let signal = WakeupSignal {
            account_id: target.watch.account_id.clone(),
            provider: "gmail".to_string(),
            cursor: (!history_id.is_empty()).then(|| history_id.clone()),
        };
        let _ = state
            .dispatcher
            .dispatch(&state.db, &target.device, &signal)
            .await;
        dispatched += 1;
    }

    json_response(
        StatusCode::OK,
        serde_json::json!({ "ok": true, "dispatched": dispatched }),
    )
}

async fn handle_outlook_webhook(
    state: &ServerState,
    req: &Request<Bytes>,
) -> Response<Full<Bytes>> {
    // Microsoft Graph validation handshake echoes `?validationToken=...` as plain text.
    if let Some(token) = query_param(req.uri(), "validationToken") {
        return text_response(StatusCode::OK, token);
    }

    let batch: OutlookNotificationBatch = match serde_json::from_slice(req.body()) {
        Ok(b) => b,
        Err(e) => {
            return json_response(
                StatusCode::BAD_REQUEST,
                serde_json::json!({ "error": format!("Invalid Graph notification JSON: {e}") }),
            );
        }
    };

    let mut dispatched = 0u32;
    for item in batch.value {
        if let Some(expected_secret) = state.outlook_webhook_secret.as_deref() {
            if item.client_state.as_deref() != Some(expected_secret) {
                continue;
            }
        }
        let email = item
            .resource_data
            .as_ref()
            .and_then(|d| {
                d.get("mailbox")
                    .or_else(|| d.get("email"))
                    .and_then(|v| v.as_str())
            })
            .unwrap_or("");
        if email.is_empty() {
            continue;
        }
        if let Ok(targets) = state.db.find_targets_by_provider_email("outlook", email) {
            for target in targets {
                let signal = WakeupSignal {
                    account_id: target.watch.account_id.clone(),
                    provider: "outlook".to_string(),
                    cursor: item.resource.clone(),
                };
                let _ = state
                    .dispatcher
                    .dispatch(&state.db, &target.device, &signal)
                    .await;
                dispatched += 1;
            }
        }
    }

    json_response(
        StatusCode::ACCEPTED,
        serde_json::json!({ "ok": true, "dispatched": dispatched }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dispatch::{build_apns_payload, build_fcm_payload};
    use crate::jwt::sign_apns_es256_jwt;
    use pebble_crypto::CryptoService;
    use ring::rand::SystemRandom;
    use ring::signature::{EcdsaKeyPair, ECDSA_P256_SHA256_FIXED_SIGNING};

    fn test_state() -> Arc<ServerState> {
        let crypto = CryptoService::from_key([42u8; 32]);
        let db = Arc::new(PushDb::open_in_memory(crypto).unwrap());
        let dispatcher = Arc::new(PushDispatcher::new(None, None).unwrap());
        let supervisor = Arc::new(WatcherSupervisor::new(
            Arc::clone(&db),
            Arc::clone(&dispatcher),
        ));
        Arc::new(ServerState {
            db,
            dispatcher,
            supervisor,
            gmail_webhook_token: Some("secret-pubsub-token".to_string()),
            outlook_webhook_secret: Some("graph-client-state".to_string()),
        })
    }

    fn json_req(
        method: Method,
        uri: &str,
        bearer: Option<&str>,
        body: serde_json::Value,
    ) -> Request<Bytes> {
        let mut builder = Request::builder().method(method).uri(uri);
        if let Some(b) = bearer {
            builder = builder.header(header::AUTHORIZATION, format!("Bearer {b}"));
        }
        builder.body(Bytes::from(body.to_string())).unwrap()
    }

    fn inventory_device(state: &ServerState, id: &str) -> String {
        state
            .db
            .register_device(
                id,
                PushPlatform::Ios,
                "PRIVATE_NATIVE_TOKEN",
                "com.vitta.pebble",
                None,
            )
            .unwrap()
    }

    fn inventory_watch(state: &ServerState, device: &str, account: &str) {
        state
            .db
            .upsert_watch(
                device,
                account,
                "gmail",
                "PRIVATE_EMAIL@example.invalid",
                Some("PRIVATE_CURSOR"),
                Some(&serde_json::json!({"password": "PRIVATE_PASSWORD"})),
            )
            .unwrap();
    }

    #[tokio::test]
    async fn watch_inventory_is_device_scoped_paginated_and_contains_only_ids() {
        let state = test_state();
        let secret = inventory_device(&state, "device-a");
        inventory_device(&state, "device-b");
        for n in 0..66 {
            inventory_watch(&state, "device-a", &format!("account-{n:03}"));
        }
        inventory_watch(&state, "device-b", "other-account");
        let bearer = format!("device-a:{secret}");
        let response = handle_request(
            state.clone(),
            json_req(
                Method::GET,
                "/v1/watches?device_id=device-b",
                Some(&bearer),
                serde_json::json!({}),
            ),
        )
        .await;
        assert_eq!(response.status(), StatusCode::OK);
        let bytes = response.into_body().collect().await.unwrap().to_bytes();
        let text = String::from_utf8(bytes.to_vec()).unwrap();
        assert!(!text.contains("PRIVATE_") && !text.contains("other-account"));
        let page: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert_eq!(page.as_object().unwrap().len(), 2);
        assert_eq!(page["account_ids"].as_array().unwrap().len(), 64);
        assert_eq!(page["next_after"], "account-063");
        let response = handle_request(
            state.clone(),
            json_req(
                Method::GET,
                "/v1/watches?after=account-063",
                Some(&bearer),
                serde_json::json!({}),
            ),
        )
        .await;
        let bytes = response.into_body().collect().await.unwrap().to_bytes();
        let page: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(
            page["account_ids"],
            serde_json::json!(["account-064", "account-065"])
        );
        assert!(page["next_after"].is_null());
        let response = handle_request(
            state,
            json_req(
                Method::GET,
                "/v1/watches?after=zzzz",
                Some(&bearer),
                serde_json::json!({}),
            ),
        )
        .await;
        let bytes = response.into_body().collect().await.unwrap().to_bytes();
        let page: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(page["account_ids"], serde_json::json!([]));
        assert!(page["next_after"].is_null());
    }

    #[tokio::test]
    async fn watch_inventory_requires_current_device_authentication() {
        let state = test_state();
        inventory_device(&state, "device");
        inventory_watch(&state, "device", "account");
        for bearer in [None, Some("device:wrong-secret")] {
            let response = handle_request(
                state.clone(),
                json_req(Method::GET, "/v1/watches", bearer, serde_json::json!({})),
            )
            .await;
            assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        }
    }

    #[tokio::test]
    async fn watch_inventory_rejects_unsafe_or_oversized_cursors() {
        let state = test_state();
        let secret = inventory_device(&state, "device");
        let bearer = format!("device:{secret}");
        for cursor in [
            "..".to_owned(),
            "%2F".to_owned(),
            "%00".to_owned(),
            "a".repeat(513),
        ] {
            let response = handle_request(
                state.clone(),
                json_req(
                    Method::GET,
                    &format!("/v1/watches?after={cursor}"),
                    Some(&bearer),
                    serde_json::json!({}),
                ),
            )
            .await;
            assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        }
    }

    #[tokio::test]
    async fn invalid_stored_inventory_is_not_returned_as_a_partial_valid_page() {
        let state = test_state();
        let secret = inventory_device(&state, "device");
        inventory_watch(&state, "device", "account");
        inventory_watch(&state, "device", "unsafe%2Fid");
        let response = handle_request(
            state,
            json_req(
                Method::GET,
                "/v1/watches",
                Some(&format!("device:{secret}")),
                serde_json::json!({}),
            ),
        )
        .await;
        assert_eq!(response.status(), StatusCode::INTERNAL_SERVER_ERROR);
        let bytes = response.into_body().collect().await.unwrap().to_bytes();
        assert!(!String::from_utf8(bytes.to_vec())
            .unwrap()
            .contains("unsafe%2Fid"));
    }

    #[tokio::test]
    async fn device_lifecycle_register_watch_webhook_and_cascade_delete() {
        let state = test_state();

        // 1. Register iOS device (APNs)
        let resp = handle_request(
            Arc::clone(&state),
            json_req(
                Method::POST,
                "/v1/devices/register",
                None,
                serde_json::json!({
                    "device_id": "dev-ios-1",
                    "platform": "ios",
                    "push_token": "apns-hex-token-1",
                    "bundle_id": "com.vitta.pebble"
                }),
            ),
        )
        .await;
        assert_eq!(resp.status(), StatusCode::OK);
        let reg_bytes = resp.into_body().collect().await.unwrap().to_bytes();
        let reg: serde_json::Value = serde_json::from_slice(&reg_bytes).unwrap();
        let secret = reg["device_secret"].as_str().unwrap().to_string();
        let bearer = format!("dev-ios-1:{secret}");

        // 2. Reject unsupported vendor platform (YAGNI: only ios + android)
        let bad = handle_request(
            Arc::clone(&state),
            json_req(
                Method::POST,
                "/v1/devices/register",
                None,
                serde_json::json!({
                    "device_id": "dev-hw",
                    "platform": "huawei",
                    "push_token": "tok"
                }),
            ),
        )
        .await;
        assert_eq!(bad.status(), StatusCode::BAD_REQUEST);

        // 3. Upsert Gmail watch (zero token stored on server)
        let watch_resp = handle_request(
            Arc::clone(&state),
            json_req(
                Method::PUT,
                "/v1/watches/acc-gmail-1",
                Some(&bearer),
                serde_json::json!({
                    "provider": "gmail",
                    "email": "user@gmail.com",
                    "cursor": "100"
                }),
            ),
        )
        .await;
        assert_eq!(watch_resp.status(), StatusCode::OK);

        // 4. Gmail Pub/Sub webhook rejects wrong token and accepts valid newer historyId
        let encoded = STANDARD.encode(
            serde_json::json!({ "emailAddress": "user@gmail.com", "historyId": "105" }).to_string(),
        );
        let unauth_hook = handle_request(
            Arc::clone(&state),
            json_req(
                Method::POST,
                "/v1/webhooks/gmail?token=wrong",
                None,
                serde_json::json!({ "message": { "data": encoded } }),
            ),
        )
        .await;
        assert_eq!(unauth_hook.status(), StatusCode::UNAUTHORIZED);

        let ok_hook = handle_request(
            Arc::clone(&state),
            json_req(
                Method::POST,
                "/v1/webhooks/gmail?token=secret-pubsub-token",
                None,
                serde_json::json!({ "message": { "data": encoded } }),
            ),
        )
        .await;
        assert_eq!(ok_hook.status(), StatusCode::OK);
        let hook_body: serde_json::Value =
            serde_json::from_slice(&ok_hook.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert_eq!(hook_body["dispatched"], 1);

        // Stale/duplicate historyId 104 must NOT re-dispatch
        let stale_encoded = STANDARD.encode(
            serde_json::json!({ "emailAddress": "user@gmail.com", "historyId": "104" }).to_string(),
        );
        let stale_hook = handle_request(
            Arc::clone(&state),
            json_req(
                Method::POST,
                "/v1/webhooks/gmail?token=secret-pubsub-token",
                None,
                serde_json::json!({ "message": { "data": stale_encoded } }),
            ),
        )
        .await;
        let stale_body: serde_json::Value =
            serde_json::from_slice(&stale_hook.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert_eq!(stale_body["dispatched"], 0);

        // 5. Cascade wipe on DELETE /v1/devices/me (App Store 5.1.1(v))
        let del = handle_request(
            Arc::clone(&state),
            json_req(
                Method::DELETE,
                "/v1/devices/me",
                Some(&bearer),
                serde_json::json!({}),
            ),
        )
        .await;
        assert_eq!(del.status(), StatusCode::OK);
        assert_eq!(state.db.stats().unwrap(), (0, 0));
    }

    #[tokio::test]
    async fn outlook_validation_token_handshake_echoes_plain_text() {
        let state = test_state();
        let req = Request::builder()
            .method(Method::POST)
            .uri("/v1/webhooks/outlook?validationToken=hello%20world")
            .body(Bytes::new())
            .unwrap();
        let resp = handle_request(state, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let body = resp.into_body().collect().await.unwrap().to_bytes();
        assert_eq!(std::str::from_utf8(&body).unwrap(), "hello world");
    }

    #[test]
    fn apns_and_fcm_payloads_preserve_privacy_and_background_wakeup_semantics() {
        let signal = WakeupSignal {
            account_id: "acc-1".to_string(),
            provider: "imap".to_string(),
            cursor: Some("77".to_string()),
        };

        let apns = build_apns_payload(&signal);
        assert_eq!(apns["aps"]["mutable-content"], 1);
        assert!(apns["aps"]["alert"]["loc-key"].is_string());
        assert_eq!(apns["pebble"]["account_id"], "acc-1");
        // Zero subject/sender plaintext in payload!
        assert!(apns.get("subject").is_none());

        let fcm = build_fcm_payload("fcm-token-123", &signal);
        assert_eq!(fcm["message"]["android"]["priority"], "HIGH");
        assert_eq!(fcm["message"]["data"]["account_id"], "acc-1");
        // Must NOT have top-level `notification` block so Android invokes background service.
        assert!(fcm["message"].get("notification").is_none());
    }

    #[test]
    fn apns_es256_jwt_signs_valid_three_part_token_with_ephemeral_p256_key() {
        let rng = SystemRandom::new();
        let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
        let pem = format!(
            "-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----\n",
            STANDARD.encode(pkcs8.as_ref())
        );
        let jwt = sign_apns_es256_jwt("KEY123", "TEAM456", &pem, 1_700_000_000).unwrap();
        let parts: Vec<&str> = jwt.split('.').collect();
        assert_eq!(parts.len(), 3);
        assert!(!parts[2].is_empty());
    }
}
