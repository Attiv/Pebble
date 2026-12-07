/// Local kanban card mutations and board context notes; port
/// of crates/pebble-mail/src/kanban.rs and kanban/notes.rs.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'credential_store.dart';
import 'pebble_crypto.dart';
import 'store_write.dart';

/// move_to_kanban: upsert the card in [column] ('todo' |
/// 'waiting' | 'done'); the store upsert preserves the original
/// created_at. A missing message fails on the foreign key, as in
/// Rust.
void moveToKanban(
  PebbleStoreWriter store,
  String messageId,
  String column, {
  int? position,
}) {
  final now = PebbleStoreWriter.nowSeconds();
  store.upsertKanbanCard(KanbanCardRecord(
    messageId: messageId,
    column: column,
    position: position ?? 0,
    createdAt: now,
    updatedAt: now,
  ));
}

/// remove_from_kanban: deleting an absent card is not an error.
void removeFromKanban(PebbleStoreWriter store, String messageId) {
  store.deleteKanbanCard(messageId);
}

// ---------------------------------------------------------------------------
// Board context notes (kanban/notes.rs)

const kanbanContextNotesKey = 'kanban_context_notes';

Map<String, String> _normalizeContextNotes(Map<String, String> notes) {
  final normalized = <String, String>{};
  for (final entry in notes.entries) {
    final messageId = entry.key.trim();
    if (messageId.isEmpty || entry.value.isEmpty) continue;
    normalized[messageId] = entry.value;
  }
  return normalized;
}

Future<Map<String, String>> loadContextNotes(CredentialStore creds) async {
  final plaintext = await creds.loadSecureUserData(kanbanContextNotesKey);
  if (plaintext == null) return {};
  final decoded = jsonDecode(utf8.decode(plaintext));
  if (decoded is! Map<String, dynamic>) {
    throw StateError(
        'Invalid secure user data for $kanbanContextNotesKey: not an object');
  }
  return {for (final e in decoded.entries) e.key: e.value as String};
}

/// encrypt_context_notes: null when the normalized map is
/// empty (the restore path then deletes the key).
Future<Uint8List?> encryptContextNotes(
  PebbleCrypto crypto,
  Map<String, String> notes,
) async {
  final normalized = _normalizeContextNotes(notes);
  if (normalized.isEmpty) return null;
  return crypto.encryptFor(
    'secure_user_data.value',
    kanbanContextNotesKey,
    utf8.encode(jsonEncode(normalized)),
  );
}

Future<Map<String, String>> replaceContextNotes(
  CredentialStore creds,
  PebbleCrypto crypto,
  Map<String, String> notes,
) async {
  final normalized = _normalizeContextNotes(notes);
  if (normalized.isEmpty) {
    creds.deleteSecureUserData(kanbanContextNotesKey);
  } else {
    final encrypted = await encryptContextNotes(crypto, normalized);
    await creds.storeSecureUserData(kanbanContextNotesKey, encrypted!);
  }
  return normalized;
}

Future<Map<String, String>> setContextNote(
  CredentialStore creds,
  PebbleCrypto crypto,
  String messageId,
  String note,
) async {
  final notes = await loadContextNotes(creds);
  final trimmed = messageId.trim();
  if (trimmed.isEmpty || note.isEmpty) {
    notes.remove(trimmed);
  } else {
    notes[trimmed] = note;
  }
  return replaceContextNotes(creds, crypto, notes);
}

Future<Map<String, String>> mergeContextNotes(
  CredentialStore creds,
  PebbleCrypto crypto,
  Map<String, String> notes,
) async {
  final current = await loadContextNotes(creds);
  for (final entry in _normalizeContextNotes(notes).entries) {
    current.putIfAbsent(entry.key, () => entry.value);
  }
  return replaceContextNotes(creds, crypto, current);
}
