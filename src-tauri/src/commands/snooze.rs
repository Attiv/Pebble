use crate::events;
use crate::state::AppState;
use pebble_core::{now_timestamp, PebbleError, SnoozedMessage};
use tauri::{AppHandle, Emitter, State};

#[tauri::command]
pub async fn snooze_message(
    app: AppHandle,
    state: State<'_, AppState>,
    message_id: String,
    until: i64,
    return_to: String,
) -> std::result::Result<(), PebbleError> {
    let snooze = SnoozedMessage {
        message_id: message_id.clone(),
        snoozed_at: now_timestamp(),
        unsnoozed_at: until,
        return_to,
    };
    state.store.snooze_message(&snooze)?;
    #[cfg(mobile)]
    {
        let subject = state
            .store
            .get_message(&message_id)
            .ok()
            .flatten()
            .map(|m| m.subject)
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "Snoozed email".to_string());
        let _ = app.emit(
            "mobile:schedule-snooze",
            serde_json::json!({
                "message_id": message_id,
                "until": until,
                "subject": subject,
            }),
        );
    }
    #[cfg(not(mobile))]
    let _ = app;
    Ok(())
}

#[tauri::command]
pub async fn unsnooze_message(
    app: AppHandle,
    state: State<'_, AppState>,
    message_id: String,
) -> std::result::Result<(), PebbleError> {
    // Look up return_to before deleting so we can emit it in the event.
    let return_to = state
        .store
        .get_snoozed_message(&message_id)?
        .map(|s| s.return_to);
    state.store.unsnooze_message(&message_id)?;
    #[cfg(mobile)]
    let _ = app.emit(
        "mobile:cancel-snooze",
        serde_json::json!({ "message_id": message_id }),
    );
    let _ = app.emit(
        events::MAIL_UNSNOOZED,
        serde_json::json!({
            "message_id": message_id,
            "return_to": return_to,
        }),
    );
    Ok(())
}

#[tauri::command]
pub async fn list_snoozed(
    state: State<'_, AppState>,
    account_id: Option<String>,
) -> std::result::Result<Vec<SnoozedMessage>, PebbleError> {
    // `None` means the combined "all accounts" view.
    state.store.list_snoozed_messages(account_id.as_deref())
}
