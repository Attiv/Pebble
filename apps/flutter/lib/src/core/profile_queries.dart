/// Read-only profile queries used by the UI facade's *FromProfile
/// functions; ports of the pebble-store summary queries the Rust
/// bridge read through Store::open_read_only (list_messages_by_folders,
/// list_starred_messages_scoped, list_snoozed_message_summaries,
/// list_kanban_message_summaries, list_threads_by_folders,
/// list_thread_summaries_scoped, get_message_summaries_batch and
/// get_visible_message_labels_batch).
///
/// The connection is opened read-only and the schema version is
/// verified exactly like [PebbleStore.openReadOnly]; nothing here
/// writes or migrates.
library;

import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'models.dart';
import 'store.dart';
import 'ios_read_guard.dart';
import 'store_write.dart' show LabelRecord;

class MessageSummaryRow {
  const MessageSummaryRow({
    required this.id,
    required this.accountId,
    required this.subject,
    required this.snippet,
    required this.fromAddress,
    required this.fromName,
    required this.date,
    required this.isRead,
    required this.isStarred,
    required this.hasAttachments,
    this.snoozedUntil,
  });

  final String id;
  final String accountId;
  final String subject;
  final String snippet;
  final String fromAddress;
  final String fromName;
  final int date;
  final bool isRead;
  final bool isStarred;
  final bool hasAttachments;
  final int? snoozedUntil;
}

class ThreadSummaryRow {
  const ThreadSummaryRow({
    required this.threadId,
    required this.accountId,
    required this.subject,
    required this.snippet,
    required this.lastDate,
    required this.messageCount,
    required this.unreadCount,
    required this.isStarred,
    required this.participants,
    required this.hasAttachments,
  });

  final String threadId;
  final String accountId;
  final String subject;
  final String snippet;
  final int lastDate;
  final int messageCount;
  final int unreadCount;
  final bool isStarred;
  final List<String> participants;
  final bool hasAttachments;
}

class ProfileQueries {
  ProfileQueries._(this._db);

  final Database _db;

  factory ProfileQueries.openReadOnly(String profileDir) {
    final dbPath =
        '$profileDir${Platform.pathSeparator}db${Platform.pathSeparator}pebble.db';
    // Reuse the P1 read store's validation (existence + schema version).
    PebbleStore.openReadOnly(dbPath).close();
    final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    try {
    final permit = IosSqliteReadPermit.current;
    permit?.install(db);
    db.execute('PRAGMA foreign_keys=ON');
    db.execute('PRAGMA busy_timeout=${permit == null ? 5000 : 100}');
    return ProfileQueries._(db);
    } catch (_) {db.dispose(); rethrow;}
  }

  void close() => _db.dispose();

  static const _summaryColumns =
      'm.id, m.account_id, m.subject, m.snippet, m.from_address, '
      'm.from_name, m.date, m.is_read, m.is_starred, m.has_attachments';

  MessageSummaryRow _summary(Row row, {int? snoozedUntil}) {
    return MessageSummaryRow(
      id: row['id'] as String,
      accountId: row['account_id'] as String,
      subject: row['subject'] as String,
      snippet: row['snippet'] as String,
      fromAddress: row['from_address'] as String,
      fromName: row['from_name'] as String,
      date: row['date'] as int,
      isRead: (row['is_read'] as int) != 0,
      isStarred: (row['is_starred'] as int) != 0,
      hasAttachments: (row['has_attachments'] as int) != 0,
      snoozedUntil: snoozedUntil,
    );
  }

  List<MessageSummaryRow> summariesByFolders(
    List<String> folderIds,
    int limit,
    int offset,
  ) {
    if (folderIds.isEmpty) return const [];
    final placeholders = List.filled(folderIds.length, '?').join(',');
    final rows = _db.select(
      'SELECT $_summaryColumns FROM messages m '
      'WHERE m.is_deleted = 0 AND EXISTS (SELECT 1 FROM message_folders mf '
      'WHERE mf.message_id = m.id AND mf.folder_id IN ($placeholders)) '
      'ORDER BY m.date DESC, m.id DESC LIMIT ? OFFSET ?',
      [...folderIds, limit, offset],
    );
    return [for (final row in rows) _summary(row)];
  }

  List<MessageSummaryRow> starredSummaries(
    String? accountId,
    int limit,
    int offset,
  ) {
    final rows = _db.select(
      'SELECT $_summaryColumns FROM messages m '
      'WHERE (?1 IS NULL OR m.account_id = ?1) '
      'AND m.is_starred = 1 AND m.is_deleted = 0 '
      'ORDER BY m.date DESC, m.id LIMIT ? OFFSET ?',
      [accountId, limit, offset],
    );
    return [for (final row in rows) _summary(row)];
  }

  List<MessageSummaryRow> snoozedSummaries(
    String? accountId,
    int limit,
    int offset,
  ) {
    final rows = _db.select(
      'SELECT $_summaryColumns, s.unsnoozed_at AS snoozed_until '
      'FROM snoozed_messages s JOIN messages m ON m.id = s.message_id '
      'WHERE m.is_deleted = 0 AND (?1 IS NULL OR m.account_id = ?1) '
      'ORDER BY s.unsnoozed_at, m.id LIMIT ? OFFSET ?',
      [accountId, limit, offset],
    );
    return [
      for (final row in rows)
        _summary(row, snoozedUntil: row['snoozed_until'] as int),
    ];
  }

  List<MessageSummaryRow> boardSummaries(
    String column,
    String? accountId,
    int limit,
    int offset,
  ) {
    final rows = _db.select(
      'SELECT $_summaryColumns FROM kanban_cards k '
      'JOIN messages m ON m.id = k.message_id '
      'WHERE k.column_name = ?1 AND m.is_deleted = 0 '
      'AND (?2 IS NULL OR m.account_id = ?2) '
      'ORDER BY k.position, m.id LIMIT ?3 OFFSET ?4',
      [column, accountId, limit, offset],
    );
    return [for (final row in rows) _summary(row)];
  }

  List<MessageSummaryRow> summariesBatch(List<String> ids) {
    if (ids.isEmpty) return const [];
    final placeholders = List.filled(ids.length, '?').join(',');
    final rows = _db.select(
      'SELECT $_summaryColumns FROM messages m WHERE m.id IN ($placeholders)',
      ids,
    );
    final byId = {for (final row in rows) row['id'] as String: _summary(row)};
    return [
      for (final id in ids)
        if (byId[id] != null) byId[id]!,
    ];
  }

  List<MessageSummaryRow> threadSummariesScoped(
    String accountId,
    String threadId,
    List<String> folderIds,
    int limit,
    int offset,
  ) {
    if (folderIds.isEmpty) return const [];
    final placeholders = List.filled(folderIds.length, '?').join(',');
    final rows = _db.select(
      'SELECT $_summaryColumns FROM messages m '
      'WHERE m.account_id = ?1 AND m.thread_id = ?2 AND m.is_deleted = 0 '
      'AND EXISTS (SELECT 1 FROM message_folders mf '
      'JOIN folders f ON f.id = mf.folder_id '
      'WHERE mf.message_id = m.id AND f.account_id = ?1) '
      'AND EXISTS (SELECT 1 FROM messages anchor '
      'JOIN message_folders af ON af.message_id = anchor.id '
      'JOIN folders scope ON scope.id = af.folder_id '
      'WHERE anchor.account_id = ?1 AND anchor.thread_id = ?2 '
      'AND anchor.is_deleted = 0 AND scope.account_id = ?1 '
      'AND af.folder_id IN ($placeholders)) '
      'ORDER BY m.date ASC, m.id ASC LIMIT ? OFFSET ?',
      [accountId, threadId, ...folderIds, limit, offset],
    );
    return [for (final row in rows) _summary(row)];
  }

  List<ThreadSummaryRow> threadsByFolders(
    List<String> folderIds,
    int limit,
    int offset,
  ) {
    if (folderIds.isEmpty) return const [];
    final placeholders = List.filled(folderIds.length, '?').join(',');
    final rows = _db.select(
      'WITH selected_messages AS ('
      'SELECT DISTINCT m.id, m.thread_id, m.subject, m.snippet, m.date, '
      'm.is_read, m.is_starred, m.from_address, m.has_attachments, '
      'm.account_id FROM messages m '
      'JOIN message_folders mf ON m.id = mf.message_id '
      'WHERE mf.folder_id IN ($placeholders) AND m.is_deleted = 0 '
      'AND m.thread_id IS NOT NULL), '
      'thread_participants AS ('
      'SELECT thread_id, GROUP_CONCAT(from_address, \'||\') AS participants '
      'FROM (SELECT DISTINCT thread_id, from_address FROM selected_messages) '
      'GROUP BY thread_id), '
      'max_date AS ('
      'SELECT thread_id, MAX(date) AS md FROM selected_messages '
      'GROUP BY thread_id) '
      'SELECT sm.thread_id AS thread_id, MAX(sm.subject) AS subject, '
      'MAX(CASE WHEN sm.date = max_date.md THEN sm.snippet ELSE \'\' END) '
      'AS snippet, MAX(sm.date) AS last_date, COUNT(*) AS message_count, '
      'SUM(CASE WHEN sm.is_read = 0 THEN 1 ELSE 0 END) AS unread_count, '
      'MAX(sm.is_starred) AS is_starred, '
      'COALESCE(tp.participants, \'\') AS participants, '
      'MAX(sm.has_attachments) AS has_attachments, '
      'MAX(CASE WHEN sm.date = max_date.md THEN sm.account_id ELSE \'\' END) '
      'AS account_id '
      'FROM selected_messages sm '
      'JOIN max_date ON sm.thread_id = max_date.thread_id '
      'LEFT JOIN thread_participants tp ON sm.thread_id = tp.thread_id '
      'GROUP BY sm.thread_id ORDER BY last_date DESC LIMIT ? OFFSET ?',
      [...folderIds, limit, offset],
    );
    return [
      for (final row in rows)
        ThreadSummaryRow(
          threadId: row['thread_id'] as String,
          accountId: row['account_id'] as String,
          subject: row['subject'] as String,
          snippet: row['snippet'] as String,
          lastDate: row['last_date'] as int,
          messageCount: row['message_count'] as int,
          unreadCount: row['unread_count'] as int,
          isStarred: (row['is_starred'] as int) != 0,
          participants: (row['participants'] as String)
              .split('||')
              .map((value) => value.trim())
              .where((value) => value.isNotEmpty)
              .toList(),
          hasAttachments: (row['has_attachments'] as int) != 0,
        ),
    ];
  }

  List<String> messageFolderIds(String messageId) {
    final rows = _db.select(
      'SELECT folder_id FROM message_folders WHERE message_id = ?',
      [messageId],
    );
    return [for (final row in rows) row['folder_id'] as String];
  }

  /// Labels for messages visible under the read_visible_message scope
  /// rule (explicit folder, else the account's inbox folders). Missing
  /// or invisible messages are simply absent from the result.
  Map<String, List<LabelRecord>> visibleMessageLabelsBatch(
    List<({String accountId, String? folderId, String messageId})> scopes,
  ) {
    final result = <String, List<LabelRecord>>{};
    for (final scope in scopes) {
      final folders = _db.select(
        'SELECT id, role FROM folders WHERE account_id = ?',
        [scope.accountId],
      );
      if (folders.isEmpty) continue;
      final List<String> visible;
      if (scope.folderId != null) {
        if (!folders.any((folder) => folder['id'] == scope.folderId)) {
          continue;
        }
        visible = [scope.folderId!];
      } else {
        visible = [
          for (final folder in folders)
            if (folder['role'] == 'inbox') folder['id'] as String,
        ];
      }
      if (visible.isEmpty) continue;
      final placeholders = List.filled(visible.length, '?').join(',');
      final message = _db.select(
        'SELECT m.account_id AS account_id FROM messages m '
        'JOIN message_folders mf ON mf.message_id = m.id '
        'WHERE m.id = ? AND m.is_deleted = 0 '
        'AND mf.folder_id IN ($placeholders) LIMIT 1',
        [scope.messageId, ...visible],
      );
      if (message.isEmpty ||
          message.first['account_id'] != scope.accountId) {
        continue;
      }
      final labels = _db.select(
        'SELECT l.id, l.name, l.color, l.is_system, l.rule_id FROM message_labels ml '
        'JOIN labels l ON l.id = ml.label_id WHERE ml.message_id = ? '
        'ORDER BY l.name',
        [scope.messageId],
      );
      result[scope.messageId] = [
        for (final label in labels)
          LabelRecord(
            id: label['id'] as String,
            name: label['name'] as String,
            color: label['color'] as String,
            isSystem: (label['is_system'] as int) != 0,
            ruleId: label['rule_id'] as String?,
          ),
      ];
    }
    return result;
  }
}
