#ifndef PEBBLE_NSE_H
#define PEBBLE_NSE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Synchronizes newly arrived mail for `account_id` into the shared SQLite
 * database under `data_dir_utf8` using the 64-char hex DEK in `dek_hex_utf8`.
 *
 * Returns a newly allocated UTF-8 JSON string describing the notification
 * payload (`WakeupSyncResult`). Caller MUST free the returned pointer with
 * `pebble_nse_free_string`.
 *
 * Designed for iOS UNNotificationServiceExtension (<24MB memory cap) and
 * Android FirebaseMessagingService. Never initializes WebView or Tantivy.
 */
char *pebble_nse_handle_push(
    const char *data_dir_utf8,
    const char *dek_hex_utf8,
    const char *account_id_utf8,
    const char *cursor_hint_utf8
);

/** Frees a string returned by `pebble_nse_handle_push`. Safe to call with NULL. */
void pebble_nse_free_string(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* PEBBLE_NSE_H */
