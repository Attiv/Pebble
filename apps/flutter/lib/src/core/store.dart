import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import 'models.dart';
import 'ios_read_guard.dart';
import 'unread_predicate.dart';

/// Read-only Dart port of the pebble-store read paths used by the profile
/// bootstrap API (P1). Contract: the database must already be at
/// user_version 20 (FINAL_SCHEMA.sql); opening never migrates or creates.
/// Query semantics mirror crates/pebble-store and are verified against the
/// Rust implementation on a copy of the real profile (see tool/p1_probe).
class PebbleStore {
  PebbleStore._(this._db);

  static const expectedSchemaVersion = 20;

  final Database _db;

  factory PebbleStore.openReadOnly(String databasePath) {
    if (!File(databasePath).existsSync()) {
      throw StateError('Existing profile database is unavailable');
    }
    final db = sqlite3.open(databasePath, mode: OpenMode.readOnly);
    try {
      final permit = IosSqliteReadPermit.current;
      permit?.install(db);
    db.execute('PRAGMA foreign_keys=ON');
    db.execute('PRAGMA busy_timeout=${permit == null ? 5000 : 100}');
    final version = db.select('PRAGMA user_version').first.values.first as int;
    if (version != expectedSchemaVersion) {
      throw StateError(
        'Unsupported profile schema version $version (expected $expectedSchemaVersion)',
      );
    }
    return PebbleStore._(db);
    } catch (_) { db.dispose(); rethrow; }
  }

  void close() => _db.dispose();

  List<AccountSummary> listAccounts() {
    final rows = _db.select(
      // Read flags only, never credential blobs. Invalid legacy sync state
      // must not turn a previously readable account list into an error.
      "SELECT id, email, display_name, provider, account_label, color, "
      "CASE WHEN json_valid(sync_state) THEN json_extract(sync_state, '\$.restored_from_backup_at') END IS NOT NULL AS restored, "
      "CASE WHEN json_valid(sync_state) THEN json_extract(sync_state, '\$.needs_reauth') END IS 1 AS needs_reauth, "
      "auth_data IS NOT NULL AS has_auth, "
      "CASE WHEN json_valid(sync_state) THEN json_extract(sync_state, '\$.restore_first_sync_done') END IS 1 AS synced, "
      "EXISTS(SELECT 1 FROM messages WHERE account_id = accounts.id) AS has_mail "
      "FROM accounts ORDER BY created_at ASC",
    );
    return [
      for (final row in rows)
        AccountSummary(
          id: row['id'] as String,
          email: row['email'] as String,
          displayName: row['display_name'] as String,
          provider: row['provider'] as String,
          accountLabel: row['account_label'] as String?,
          color: row['color'] as String?,
          needsReconnectAfterRestore: row['restored'] == 1 && row['needs_reauth'] == 1 && row['has_auth'] == 0,
          needsFirstSyncAfterRestore: row['restored'] == 1 && row['has_auth'] == 1 &&
              row['synced'] == 0 && row['has_mail'] == 0,
        ),
    ];
  }

  /// Raw auth_data ciphertext for one account (decryption lives in the
  /// crypto/storage layer, mirroring pebble-crypto/src/storage.rs).
  Uint8List? accountAuthData(String accountId) {
    final rows = _db.select('SELECT auth_data FROM accounts WHERE id = ?', [
      accountId,
    ]);
    if (rows.isEmpty) return null;
    return rows.first.values.first as Uint8List?;
  }

  List<FolderSummary> listFolders(String accountId) {
    final rows = _db.select(
      'SELECT id, account_id, name, role, folder_type FROM folders '
      'WHERE account_id = ? ORDER BY sort_order ASC',
      [accountId],
    );
    return [
      for (final row in rows)
        FolderSummary(
          id: row['id'] as String,
          accountId: row['account_id'] as String,
          name: row['name'] as String,
          role: row['role'] as String?,
          folderType: row['folder_type'] as String,
        ),
    ];
  }

  Map<String, int> folderUnreadCounts(String accountId) {
    final rows = _db.select(
      'SELECT mf.folder_id AS folder_id, COUNT(*) AS n FROM messages m '
      'JOIN message_folders mf ON mf.message_id = m.id '
      'WHERE m.account_id = ? AND m.is_read = 0 AND m.is_deleted = 0 '
      'GROUP BY mf.folder_id',
      [accountId],
    );
    return {
      for (final row in rows) row['folder_id'] as String: row['n'] as int,
    };
  }

  /// Mirrors UNREAD_MAIL_PREDICATE in pebble-store/src/messages.rs: unread,
  /// not deleted, and not a member of any trash/spam/drafts folder. This is
  /// the badge count; folder-level counts (folderUnreadCounts) deliberately
  /// use the plainer predicate, matching the Rust store. One extension over
  /// the Rust predicate: Exchange PIM containers (calendar, contacts,
  /// tasks, notes, journal) are also excluded — their contents are not
  /// readable mail and only ever surface as a phantom badge.
  Map<String, int> unreadCountsByAccount() {
    final rows = _db.select(
      'SELECT m.account_id AS account_id, COUNT(*) AS n FROM messages m '
      'WHERE $platformBadgeUnreadWhere '
      'GROUP BY m.account_id',
    );
    return {
      for (final row in rows) row['account_id'] as String: row['n'] as int,
    };
  }

  /// Mirrors list_messages_from_profile: with no folder, each account
  /// contributes its inbox-role folders; page size is validated 1..100 and
  /// hasMore is computed by fetching limit+1 rows.
  MessagePage listMessages({
    String? accountId,
    String? folderId,
    required int limit,
    required int offset,
  }) {
    if (limit < 1 || limit > 100) {
      throw ArgumentError('Message page size must be between 1 and 100');
    }
    if (folderId != null && accountId == null) {
      throw ArgumentError('A folder requires a mailbox account');
    }
    final accountIds = accountId != null
        ? [accountId]
        : [for (final account in listAccounts()) account.id];
    final folderIds = <String>[];
    String? readerFolderId;
    for (final id in accountIds) {
      final folders = listFolders(id);
      if (folderId != null) {
        if (!folders.any((folder) => folder.id == folderId)) {
          throw StateError('Mailbox folder is unavailable');
        }
        folderIds.add(folderId);
        readerFolderId = folderId;
      } else {
        folderIds.addAll(
          folders.where((folder) => folder.role == 'inbox').map((f) => f.id),
        );
      }
    }
    if (folderIds.isEmpty) {
      return const MessagePage(messages: [], hasMore: false);
    }
    final placeholders = List.filled(folderIds.length, '?').join(',');
    final rows = _db.select(
      'SELECT m.id, m.account_id, m.subject, m.snippet, m.from_address, '
      'm.from_name, m.date, m.is_read, m.is_starred, m.has_attachments '
      'FROM messages m JOIN message_folders mf ON mf.message_id = m.id '
      'WHERE mf.folder_id IN ($placeholders) AND m.is_deleted = 0 '
      'ORDER BY m.date DESC, m.id DESC LIMIT ? OFFSET ?',
      [...folderIds, limit + 1, offset],
    );
    final hasMore = rows.length > limit;
    final page = hasMore ? rows.sublist(0, limit) : rows;
    return MessagePage(
      hasMore: hasMore,
      messages: [
        for (final row in page)
          MessagePreview(
            id: row['id'] as String,
            accountId: row['account_id'] as String,
            readerFolderId: readerFolderId,
            subject: row['subject'] as String,
            snippet: row['snippet'] as String,
            fromAddress: row['from_address'] as String,
            fromName: row['from_name'] as String,
            dateSeconds: row['date'] as int,
            isRead: (row['is_read'] as int) != 0,
            isStarred: (row['is_starred'] as int) != 0,
            hasAttachments: (row['has_attachments'] as int) != 0,
          ),
      ],
    );
  }

  MessageDetail? getMessageDetail(String messageId) {
    final rows = _db.select(
      'SELECT id, account_id, subject, from_address, from_name, to_list, '
      'cc_list, body_text, body_html_raw, date, is_read, is_starred, is_draft '
      'FROM messages WHERE id = ? AND is_deleted = 0',
      [messageId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final attachments = _db.select(
      'SELECT id, filename, mime_type, size, local_path, content_id, is_inline '
      'FROM attachments WHERE message_id = ? ORDER BY filename ASC',
      [messageId],
    );
    List<String> parseList(Object? value) {
      if (value is! String || value.isEmpty) return const [];
      final decoded = jsonDecode(value);
      if (decoded is List) {
        return [for (final item in decoded) item.toString()];
      }
      return const [];
    }

    return MessageDetail(
      id: row['id'] as String,
      accountId: row['account_id'] as String,
      subject: row['subject'] as String,
      fromAddress: row['from_address'] as String,
      fromName: row['from_name'] as String,
      toList: parseList(row['to_list']),
      ccList: parseList(row['cc_list']),
      bodyText: row['body_text'] as String,
      bodyHtmlRaw: row['body_html_raw'] as String,
      dateSeconds: row['date'] as int,
      isRead: (row['is_read'] as int) != 0,
      isStarred: (row['is_starred'] as int) != 0,
      isDraft: (row['is_draft'] as int) != 0,
      attachments: [
        for (final a in attachments)
          MessageAttachment(
            id: a['id'] as String,
            filename: a['filename'] as String,
            mimeType: a['mime_type'] as String,
            size: a['size'] as int,
            localPath: a['local_path'] as String?,
            contentId: a['content_id'] as String?,
            isInline: (a['is_inline'] as int) != 0,
          ),
      ],
    );
  }

  int countMessages() {
    final rows = _db.select('SELECT COUNT(*) AS n FROM messages');
    return rows.first['n'] as int;
  }
}
