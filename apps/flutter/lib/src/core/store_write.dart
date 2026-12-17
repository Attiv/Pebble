import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import 'models.dart';
import 'ios_read_guard.dart';
import 'raw_message.dart';
import 'thread.dart';
import 'unread_predicate.dart';

/// Write side of the Dart Pebble store: a faithful port of the pebble-store
/// write paths the sync engines and session layer use (messages.rs,
/// folders.rs, accounts.rs sync state). SQL and transaction shapes mirror
/// the Rust originals, including the update-first upsert (an INSERT ... ON
/// CONFLICT would trip the provider-aware remote-id uniqueness triggers)
/// and the search_pending markers committed in the same transaction.
///
/// Open existing profile databases only; the schema version is verified,
/// never migrated (see DART_CORE_PLAN.md compatibility rules).
class PebbleStoreWriter {
  PebbleStoreWriter._(this._db);

  final Database _db;

  static PebbleStoreWriter open(String dbPath, {bool readOnly = false}) {
    if (!File(dbPath).existsSync()) {
      throw StateError('profile database does not exist: $dbPath');
    }
    final db = sqlite3.open(dbPath, mode: readOnly ? OpenMode.readOnly : OpenMode.readWrite);
    try {
    final permit = IosSqliteReadPermit.current;
    permit?.install(db);
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA busy_timeout = ${permit == null ? 5000 : 100}');
    if (!readOnly) db.execute('PRAGMA synchronous = NORMAL');
    final version = db.select('PRAGMA user_version').first['user_version'];
    if (version != 20) {
      throw StateError('unsupported profile schema version: $version');
    }
    return PebbleStoreWriter._(db);
    } catch (_) {db.dispose(); rethrow;}
  }

  // ---------------------------------------------------------------------------
  // Contacts (port of pebble-store contacts.rs)
  // ---------------------------------------------------------------------------

  ContactRecord? getContact(String contactId) {
    final rows = _db.select(
      'SELECT id, display_name, notes, is_favorite, created_at, updated_at '
      'FROM contacts WHERE id = ?',
      [contactId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final emails = _db.select(
      'SELECT id, address, label, is_primary FROM contact_emails '
      'WHERE contact_id = ? ORDER BY is_primary DESC, created_at ASC, id ASC',
      [contactId],
    );
    return ContactRecord(
      id: row['id'] as String,
      displayName: row['display_name'] as String,
      notes: row['notes'] as String,
      isFavorite: (row['is_favorite'] as int) != 0,
      emails: [
        for (final email in emails)
          ContactEmailRecord(
            id: email['id'] as String,
            address: email['address'] as String,
            label: email['label'] as String,
            isPrimary: (email['is_primary'] as int) != 0,
          ),
      ],
      createdAt: row['created_at'] as int,
      updatedAt: row['updated_at'] as int,
    );
  }

  ContactRecord? getContactByEmail(String address) {
    final (_, normalized) = prepareContactEmail(address);
    final rows = _db.select(
      'SELECT contact_id FROM contact_emails '
      'WHERE normalized_address = ? COLLATE NOCASE',
      [normalized],
    );
    if (rows.isEmpty) return null;
    return getContact(rows.first['contact_id'] as String);
  }

  List<ContactRecord> listContacts({
    String? query,
    bool favoriteOnly = false,
    int limit = 50,
    int offset = 0,
  }) {
    final trimmed = (query ?? '').trim();
    final escaped = trimmed
        .replaceAll(_likeBs, _likeBs + _likeBs)
        .replaceAll('%', _likeBs + '%')
        .replaceAll('_', _likeBs + '_');
    final pattern = '%$escaped%';
    final clampedLimit = limit.clamp(1, 200);
    final clampedOffset = offset < 0 ? 0 : offset;
    final rows = _db.select(
      "SELECT c.id FROM contacts c "
      "WHERE (? = '' OR c.display_name LIKE ? ESCAPE '\\' COLLATE NOCASE "
      'OR EXISTS (SELECT 1 FROM contact_emails ce WHERE ce.contact_id = c.id '
      "AND ce.address LIKE ? ESCAPE '\\' COLLATE NOCASE)) "
      'AND (? = 0 OR c.is_favorite = 1) '
      'ORDER BY LOWER(CASE WHEN c.display_name = \'\' THEN COALESCE((SELECT ce.address FROM contact_emails ce WHERE ce.contact_id = c.id ORDER BY ce.is_primary DESC, ce.created_at ASC LIMIT 1), \'\') ELSE c.display_name END) ASC, c.id ASC '
      'LIMIT ? OFFSET ?',
      [
        trimmed,
        pattern,
        pattern,
        favoriteOnly ? 1 : 0,
        clampedLimit,
        clampedOffset,
      ],
    );
    return [
      for (final row in rows)
        getContact(row['id'] as String) ??
            (throw StateError(
              'Contact disappeared while listing: ${row['id']}',
            )),
    ];
  }

  ContactRecord saveContact(ContactInput input) {
    late ContactRecord saved;
    _tx(() {
      saved = _saveContactWithConn(input);
    });
    return saved;
  }

  ContactRecord saveContactIfCurrent(
    ContactRecord? expected,
    ContactInput input,
  ) {
    if (input.id != expected?.id) {
      throw MailValidationError('The contact identity changed');
    }
    late ContactRecord saved;
    _tx(() {
      if (expected != null) _requireCurrentContact(expected);
      saved = _saveContactWithConn(input);
    });
    return saved;
  }

  ContactRecord _saveContactWithConn(ContactInput input) {
    final prepared = validateContactInput(input);
    final displayName = input.displayName.trim();
    final notes = input.notes.trim();
    final now = nowSeconds();
    final String contactId;
    final int createdAt;
    var existingEmailIds = <String>{};
    if (input.id != null) {
      final id = input.id!;
      if (id.trim().isEmpty) {
        throw MailValidationError('Contact id must not be empty');
      }
      final rows = _db.select('SELECT created_at FROM contacts WHERE id = ?', [
        id,
      ]);
      if (rows.isEmpty) {
        throw MailValidationError('Contact not found: $id');
      }
      createdAt = rows.first['created_at'] as int;
      existingEmailIds = {
        for (final row in _db.select(
          'SELECT id FROM contact_emails WHERE contact_id = ?',
          [id],
        ))
          row['id'] as String,
      };
      contactId = id;
    } else {
      contactId = newId();
      createdAt = now;
    }
    for (final (_, normalized) in prepared) {
      final owner = _db.select(
        'SELECT contact_id FROM contact_emails '
        'WHERE normalized_address = ? COLLATE NOCASE AND contact_id != ?',
        [normalized, contactId],
      );
      if (owner.isNotEmpty) {
        throw MailValidationError(
          'Email address already belongs to another contact: $normalized',
        );
      }
    }
    if (input.id != null) {
      _exec(
        'UPDATE contacts SET display_name = ?, notes = ?, is_favorite = ?, '
        'updated_at = ? WHERE id = ?',
        [displayName, notes, input.isFavorite ? 1 : 0, now, contactId],
      );
      _exec('DELETE FROM contact_emails WHERE contact_id = ?', [contactId]);
    } else {
      _exec(
        'INSERT INTO contacts (id, display_name, notes, is_favorite, '
        'created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)',
        [
          contactId,
          displayName,
          notes,
          input.isFavorite ? 1 : 0,
          createdAt,
          now,
        ],
      );
    }
    for (var index = 0; index < input.emails.length; index++) {
      final email = input.emails[index];
      final (address, normalized) = prepared[index];
      final emailId = (email.id != null && existingEmailIds.contains(email.id))
          ? email.id!
          : newId();
      try {
        _exec(
          'INSERT INTO contact_emails (id, contact_id, address, '
          'normalized_address, label, is_primary, created_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?)',
          [
            emailId,
            contactId,
            address,
            normalized,
            email.label,
            email.isPrimary ? 1 : 0,
            now,
          ],
        );
      } on SqliteException catch (error) {
        if (error.extendedResultCode == 1555 ||
            error.extendedResultCode == 2067) {
          throw MailValidationError(
            'Unable to save contact email $address: $error',
          );
        }
        rethrow;
      }
    }
    return getContact(contactId) ??
        (throw StateError('Saved contact could not be loaded'));
  }

  void _requireCurrentContact(ContactRecord expected) {
    final current = getContact(expected.id);
    if (current == null || !contactRecordsEqual(current, expected)) {
      throw MailValidationError('The contact changed; reload before editing');
    }
  }

  void deleteContact(String contactId, {bool suppressAddresses = false}) {
    _deleteContactChecked(contactId, suppressAddresses, null);
  }

  void deleteContactIfCurrent(
    ContactRecord expected, {
    bool suppressAddresses = false,
  }) {
    _deleteContactChecked(expected.id, suppressAddresses, expected);
  }

  void _deleteContactChecked(
    String contactId,
    bool suppressAddresses,
    ContactRecord? expected,
  ) {
    _tx(() {
      if (expected != null) _requireCurrentContact(expected);
      if (suppressAddresses) {
        final now = nowSeconds();
        for (final row in _db.select(
          'SELECT normalized_address FROM contact_emails '
          'WHERE contact_id = ?',
          [contactId],
        )) {
          _exec(
            'INSERT OR IGNORE INTO contact_suggestion_suppressions '
            '(normalized_address, created_at) VALUES (?, ?)',
            [row['normalized_address'] as String, now],
          );
        }
      }
      _exec('DELETE FROM contacts WHERE id = ?', [contactId]);
      final changes = _db.select('SELECT changes() AS c').first['c'] as int;
      if (changes == 0) {
        throw MailValidationError('Contact not found: $contactId');
      }
    });
  }

  void setContactFavorite(String contactId, bool isFavorite) {
    _setContactFavoriteChecked(contactId, isFavorite, null);
  }

  void setContactFavoriteIfCurrent(ContactRecord expected, bool isFavorite) {
    _setContactFavoriteChecked(expected.id, isFavorite, expected);
  }

  void _setContactFavoriteChecked(
    String contactId,
    bool isFavorite,
    ContactRecord? expected,
  ) {
    _tx(() {
      if (expected != null) _requireCurrentContact(expected);
      _exec(
        'UPDATE contacts SET is_favorite = ?, updated_at = ? WHERE id = ?',
        [isFavorite ? 1 : 0, nowSeconds(), contactId],
      );
      final changes = _db.select('SELECT changes() AS c').first['c'] as int;
      if (changes == 0) {
        throw MailValidationError('Contact not found: $contactId');
      }
    });
  }

  void suppressContactSuggestion(String address) {
    final (_, normalized) = prepareContactEmail(address);
    _exec(
      'INSERT OR IGNORE INTO contact_suggestion_suppressions '
      '(normalized_address, created_at) VALUES (?, ?)',
      [normalized, nowSeconds()],
    );
  }

  List<ContactSuggestion> searchContactSuggestions(
    String accountId,
    String query,
    int limit,
  ) {
    final clampedLimit = limit.clamp(1, 100);
    final candidateLimit = (clampedLimit * 5) < 100 ? 100 : clampedLimit * 5;
    final trimmed = query.trim();
    final lowerQuery = trimmed.toLowerCase();
    final escaped = trimmed
        .replaceAll(_likeBs, _likeBs + _likeBs)
        .replaceAll('%', _likeBs + '%')
        .replaceAll('_', _likeBs + '_');
    final pattern = '%$escaped%';
    final accountRows = _db.select('SELECT email FROM accounts WHERE id = ?', [
      accountId,
    ]);
    if (accountRows.isEmpty) {
      throw MailValidationError('Account not found: $accountId');
    }
    final selfAddress = (accountRows.first['email'] as String)
        .trim()
        .toLowerCase();
    final suppressed = {
      for (final row in _db.select(
        'SELECT normalized_address FROM contact_suggestion_suppressions',
      ))
        row['normalized_address'] as String,
    };
    final recent = <String, _RecentCandidate>{};
    final history = _db.select(
      'SELECT from_name, from_address, to_list, cc_list, bcc_list, date '
      'FROM messages WHERE account_id = ? AND is_deleted = 0 '
      "AND (? = '' OR from_name LIKE ? ESCAPE '\\' COLLATE NOCASE "
      "OR from_address LIKE ? ESCAPE '\\' COLLATE NOCASE "
      "OR to_list LIKE ? ESCAPE '\\' COLLATE NOCASE "
      "OR cc_list LIKE ? ESCAPE '\\' COLLATE NOCASE "
      "OR bcc_list LIKE ? ESCAPE '\\' COLLATE NOCASE) "
      'ORDER BY date DESC LIMIT 1000',
      [accountId, trimmed, pattern, pattern, pattern, pattern, pattern],
    );
    for (final row in history) {
      final fromName = row['from_name'] as String;
      _addRecentCandidate(
        recent,
        selfAddress,
        fromName.trim().isEmpty ? null : fromName,
        row['from_address'] as String,
        row['date'] as int,
      );
      for (final key in ['to_list', 'cc_list', 'bcc_list']) {
        for (final address in _decodeAddressList(row[key] as String)) {
          _addRecentCandidate(
            recent,
            selfAddress,
            address.name,
            address.address,
            row['date'] as int,
          );
        }
      }
    }
    final suggestions = <ContactSuggestion>[];
    final seen = <String>{};
    final saved = _db.select(
      'SELECT c.id, c.display_name, c.is_favorite, ce.address, '
      'ce.normalized_address FROM contacts c '
      'JOIN contact_emails ce ON ce.contact_id = c.id '
      "WHERE (? = '' OR c.display_name LIKE ? ESCAPE '\\' COLLATE NOCASE "
      "OR ce.address LIKE ? ESCAPE '\\' COLLATE NOCASE) "
      'ORDER BY c.is_favorite DESC, LOWER(CASE WHEN c.display_name = \'\' THEN ce.address ELSE c.display_name END), ce.is_primary DESC, LOWER(ce.address), ce.id '
      'LIMIT ?',
      [trimmed, pattern, pattern, candidateLimit],
    );
    for (final row in saved) {
      final normalized = (row['normalized_address'] as String).toLowerCase();
      if (normalized == selfAddress || !seen.add(normalized)) continue;
      final displayName = row['display_name'] as String;
      suggestions.add(
        ContactSuggestion(
          contactId: row['id'] as String,
          name: displayName.trim().isEmpty ? null : displayName,
          address: row['address'] as String,
          source: 'saved',
          isFavorite: (row['is_favorite'] as int) != 0,
          lastInteractionAt: recent[normalized]?.lastInteractionAt,
        ),
      );
    }
    final recentEntries = recent.entries.toList()
      ..sort((a, b) {
        final byDate = b.value.lastInteractionAt.compareTo(
          a.value.lastInteractionAt,
        );
        return byDate != 0 ? byDate : a.key.compareTo(b.key);
      });
    for (final entry in recentEntries) {
      if (suggestions.length >= clampedLimit) break;
      final candidate = entry.value;
      final nameMatches =
          candidate.name != null &&
          candidate.name!.toLowerCase().contains(lowerQuery);
      if ((lowerQuery.isNotEmpty &&
              !entry.key.contains(lowerQuery) &&
              !nameMatches) ||
          suppressed.contains(entry.key) ||
          !seen.add(entry.key)) {
        continue;
      }
      suggestions.add(
        ContactSuggestion(
          contactId: null,
          name: candidate.name,
          address: candidate.address,
          source: 'recent',
          isFavorite: false,
          lastInteractionAt: candidate.lastInteractionAt,
        ),
      );
    }
    if (suggestions.length > clampedLimit) {
      suggestions.length = clampedLimit;
    }
    return suggestions;
  }

  List<KnownContact> listKnownContacts(
    String accountId,
    String query,
    int limit,
  ) {
    final escaped = query
        .replaceAll(_likeBs, _likeBs + _likeBs)
        .replaceAll('%', _likeBs + '%')
        .replaceAll('_', _likeBs + '_');
    final pattern = '%$escaped%';
    final contacts = <KnownContact>[];
    final seen = <String>{};
    final fromRows = _db.select(
      'SELECT DISTINCT from_name, from_address FROM messages '
      'WHERE account_id = ? AND is_deleted = 0 '
      "AND (from_address LIKE ? ESCAPE '\\' OR from_name LIKE ? ESCAPE '\\') "
      'LIMIT ?',
      [accountId, pattern, pattern, limit],
    );
    for (final row in fromRows) {
      final name = row['from_name'] as String;
      final address = row['from_address'] as String;
      if (seen.add(address.toLowerCase())) {
        contacts.add(
          KnownContact(name: name.isEmpty ? null : name, address: address),
        );
      }
    }
    if (contacts.length < limit) {
      final remaining = limit - contacts.length;
      final rows = _db.select(
        'SELECT DISTINCT to_list, cc_list, bcc_list FROM messages '
        'WHERE account_id = ? AND is_deleted = 0 '
        "AND (to_list LIKE ? ESCAPE '\\' OR cc_list LIKE ? ESCAPE '\\' "
        "OR bcc_list LIKE ? ESCAPE '\\') LIMIT ?",
        [accountId, pattern, pattern, pattern, remaining * 5],
      );
      final lowerQuery = query.toLowerCase();
      outer:
      for (final row in rows) {
        for (final key in ['to_list', 'cc_list', 'bcc_list']) {
          for (final address in _decodeAddressList(row[key] as String)) {
            if (contacts.length >= limit) break outer;
            final matches =
                address.address.toLowerCase().contains(lowerQuery) ||
                (address.name?.toLowerCase().contains(lowerQuery) ?? false);
            if (matches && seen.add(address.address.toLowerCase())) {
              contacts.add(
                KnownContact(name: address.name, address: address.address),
              );
            }
          }
        }
      }
    }
    return contacts;
  }

  List<EmailAddress> _decodeAddressList(String json) {
    try {
      final decoded = jsonDecode(json);
      if (decoded is! List) return const [];
      return [
        for (final item in decoded)
          if (item is Map && item['address'] is String)
            EmailAddress(
              name: item['name'] as String?,
              address: item['address'] as String,
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  void _addRecentCandidate(
    Map<String, _RecentCandidate> candidates,
    String selfAddress,
    String? name,
    String address,
    int date,
  ) {
    final trimmed = address.trim();
    final normalized = trimmed.toLowerCase();
    if (normalized.isEmpty || normalized == selfAddress) return;
    try {
      prepareContactEmail(trimmed);
    } on MailValidationError {
      return;
    }
    final trimmedName = name?.trim();
    final effectiveName = (trimmedName == null || trimmedName.isEmpty)
        ? null
        : trimmedName;
    final existing = candidates[normalized];
    if (existing == null) {
      candidates[normalized] = _RecentCandidate(
        name: effectiveName,
        address: trimmed,
        lastInteractionAt: date,
      );
    } else if (date > existing.lastInteractionAt) {
      candidates[normalized] = _RecentCandidate(
        name: effectiveName,
        address: trimmed,
        lastInteractionAt: date,
      );
    } else if (existing.name == null && effectiveName != null) {
      existing.name = effectiveName;
    }
  }

  void close() => _db.dispose();

  // --- Read paths the sync engines need (same handle, WAL) ---

  static List<EmailAddress> _parseAddresses(Object? json) {
    if (json is! String || json.isEmpty) return const [];
    try {
      final decoded = jsonDecode(json);
      if (decoded is List) {
        return [
          for (final e in decoded)
            if (e is Map<String, dynamic>) EmailAddress.fromJson(e),
        ];
      }
    } catch (_) {}
    return const [];
  }

  static MailMessage _rowToMessage(Row row) => MailMessage(
    id: row['id'] as String,
    accountId: row['account_id'] as String,
    remoteId: row['remote_id'] as String,
    messageIdHeader: row['message_id_header'] as String?,
    inReplyTo: row['in_reply_to'] as String?,
    referencesHeader: row['references_header'] as String?,
    threadId: row['thread_id'] as String?,
    subject: row['subject'] as String,
    snippet: row['snippet'] as String,
    fromAddress: row['from_address'] as String,
    fromName: row['from_name'] as String,
    toList: _parseAddresses(row['to_list']),
    ccList: _parseAddresses(row['cc_list']),
    bccList: _parseAddresses(row['bcc_list']),
    bodyText: row['body_text'] as String,
    bodyHtmlRaw: row['body_html_raw'] as String,
    hasAttachments: row['has_attachments'] == 1,
    isRead: row['is_read'] == 1,
    isStarred: row['is_starred'] == 1,
    isDraft: row['is_draft'] == 1,
    date: row['date'] as int,
    remoteVersion: row['remote_version'] as String?,
    isDeleted: row['is_deleted'] == 1,
    deletedAt: row['deleted_at'] as int?,
    createdAt: row['created_at'] as int,
    updatedAt: row['updated_at'] as int,
  );

  MailMessage? getMessage(String id) {
    final rows = _db.select('SELECT $_columns FROM messages WHERE id = ?', [
      id,
    ]);
    if (rows.isEmpty) return null;
    return _rowToMessage(rows.first);
  }

  List<FolderRecord> listFoldersFull(String accountId) {
    final rows = _db.select(
      'SELECT id, account_id, remote_id, name, folder_type, role, '
      'parent_id, color, is_system, sort_order FROM folders '
      'WHERE account_id = ? ORDER BY sort_order ASC',
      [accountId],
    );
    return [
      for (final row in rows)
        FolderRecord(
          id: row['id'] as String,
          accountId: row['account_id'] as String,
          remoteId: row['remote_id'] as String,
          name: row['name'] as String,
          folderType: row['folder_type'] as String,
          role: row['role'] as String?,
          parentId: row['parent_id'] as String?,
          color: row['color'] as String?,
          isSystem: row['is_system'] == 1,
          sortOrder: row['sort_order'] as int,
        ),
    ];
  }

  /// list_full_messages_by_folder: full messages linked to a folder,
  /// newest first (used for pre-recovery folder snapshots).
  List<MailMessage> listFullMessagesByFolder(
    String folderId,
    int limit,
    int offset,
  ) {
    final cols = _columns.split(', ').map((c) => 'm.$c').join(', ');
    final rows = _db.select(
      'SELECT $cols FROM messages m '
      'JOIN message_folders mf ON m.id = mf.message_id '
      'WHERE mf.folder_id = ? AND m.is_deleted = 0 '
      'ORDER BY m.date DESC LIMIT ? OFFSET ?',
      [folderId, limit, offset],
    );
    return [for (final row in rows) _rowToMessage(row)];
  }

  /// list_attachments_by_message (attachments.rs).
  List<MailAttachmentRecord> listAttachmentsByMessage(String messageId) {
    final rows = _db.select(
      'SELECT id, message_id, filename, mime_type, size, local_path, '
      'content_id, is_inline FROM attachments WHERE message_id = ?',
      [messageId],
    );
    return [
      for (final row in rows)
        MailAttachmentRecord(
          id: row['id'] as String,
          messageId: row['message_id'] as String,
          filename: row['filename'] as String,
          mimeType: row['mime_type'] as String,
          size: row['size'] as int,
          localPath: row['local_path'] as String?,
          contentId: row['content_id'] as String?,
          isInline: row['is_inline'] == 1,
        ),
    ];
  }

  /// is_attachment_local_path_referenced (attachments.rs).
  bool isAttachmentLocalPathReferenced(String localPath) {
    final rows = _db.select(
      'SELECT EXISTS(SELECT 1 FROM attachments WHERE local_path = ?) AS ok',
      [localPath],
    );
    return rows.first['ok'] == 1;
  }

  Map<String, String> _remoteIdMap(String sql, List<Object?> params) {
    final rows = _db.select(sql, params);
    return {
      for (final row in rows) row['remote_id'] as String: row['id'] as String,
    };
  }

  /// get_existing_message_map_by_remote_ids.
  Map<String, String> getExistingMessageMapByRemoteIds(
    String accountId,
    List<String> remoteIds,
  ) {
    if (remoteIds.isEmpty) return {};
    final result = <String, String>{};
    const chunkSize = 500;
    for (var i = 0; i < remoteIds.length; i += chunkSize) {
      final chunk = remoteIds.sublist(
        i,
        i + chunkSize > remoteIds.length ? remoteIds.length : i + chunkSize,
      );
      final placeholders = List.filled(chunk.length, '?').join(', ');
      result.addAll(
        _remoteIdMap(
          'SELECT remote_id, id FROM messages WHERE account_id = ? '
          'AND remote_id IN ($placeholders) AND is_deleted = 0',
          [accountId, ...chunk],
        ),
      );
    }
    return result;
  }

  /// get_incomplete_attachment_message_map_by_remote_ids: legacy
  /// half-written rows that claim attachments but have no attachment
  /// records; callers must force-refetch them.
  Map<String, String> getIncompleteAttachmentMessageMapByRemoteIds(
    String accountId,
    List<String> remoteIds, {
    String? folderId,
  }) {
    if (remoteIds.isEmpty) return {};
    final result = <String, String>{};
    const chunkSize = 500;
    for (var i = 0; i < remoteIds.length; i += chunkSize) {
      final chunk = remoteIds.sublist(
        i,
        i + chunkSize > remoteIds.length ? remoteIds.length : i + chunkSize,
      );
      final placeholders = List.filled(chunk.length, '?').join(', ');
      final join = folderId != null
          ? 'JOIN message_folders mf ON mf.message_id = m.id'
          : '';
      final filter = folderId != null ? 'AND mf.folder_id = ?' : '';
      result.addAll(
        _remoteIdMap(
          'SELECT m.remote_id AS remote_id, m.id AS id FROM messages m $join '
          'WHERE m.account_id = ? $filter AND m.remote_id IN ($placeholders) '
          'AND m.is_deleted = 0 AND m.has_attachments = 1 AND NOT EXISTS '
          '(SELECT 1 FROM attachments a WHERE a.message_id = m.id)',
          [accountId, if (folderId != null) folderId, ...chunk],
        ),
      );
    }
    return result;
  }

  /// get_thread_mappings: message_id_header → thread_id for the account.
  Map<String, String> getThreadMappings(String accountId) {
    final rows = _db.select(
      'SELECT message_id_header, thread_id FROM messages '
      'WHERE account_id = ?1 AND message_id_header IS NOT NULL '
      'AND thread_id IS NOT NULL AND is_deleted = 0',
      [accountId],
    );
    return {
      for (final row in rows)
        row['message_id_header'] as String: row['thread_id'] as String,
    };
  }

  /// get_thread_mappings_for_refs: mappings only for the given ref ids.
  Map<String, String> getThreadMappingsForRefs(
    String accountId,
    List<String> refIds,
  ) {
    if (refIds.isEmpty) return {};
    final result = <String, String>{};
    const chunkSize = 500;
    for (var i = 0; i < refIds.length; i += chunkSize) {
      final chunk = refIds.sublist(
        i,
        i + chunkSize > refIds.length ? refIds.length : i + chunkSize,
      );
      final placeholders = List.filled(chunk.length, '?').join(', ');
      final rows = _db.select(
        'SELECT message_id_header, thread_id FROM messages '
        'WHERE account_id = ? AND message_id_header IN ($placeholders) '
        'AND thread_id IS NOT NULL AND is_deleted = 0',
        [accountId, ...chunk],
      );
      for (final row in rows) {
        result[row['message_id_header'] as String] = row['thread_id'] as String;
      }
    }
    return result;
  }

  static int nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  static int _nowMicros() => DateTime.now().microsecondsSinceEpoch;

  int _txDepth = 0;

  void _tx(void Function() body) {
    if (_txDepth > 0) {
      _txDepth++;
      try {
        body();
      } finally {
        _txDepth--;
      }
      return;
    }
    _db.execute('BEGIN IMMEDIATE');
    _txDepth = 1;
    try {
      body();
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    } finally {
      _txDepth = 0;
    }
  }

  void _exec(String sql, [List<Object?> params = const []]) {
    final stmt = _db.prepare(sql);
    try {
      stmt.execute(params);
    } finally {
      stmt.dispose();
    }
  }

  List<Object?> _messageParams(MailMessage msg) => [
    msg.id,
    msg.accountId,
    msg.remoteId,
    msg.messageIdHeader,
    msg.inReplyTo,
    msg.referencesHeader,
    msg.threadId,
    msg.subject,
    msg.snippet,
    msg.fromAddress,
    msg.fromName,
    jsonEncode(msg.toList.map((e) => e.toJson()).toList()),
    jsonEncode(msg.ccList.map((e) => e.toJson()).toList()),
    jsonEncode(msg.bccList.map((e) => e.toJson()).toList()),
    msg.bodyText,
    msg.bodyHtmlRaw,
    msg.hasAttachments ? 1 : 0,
    msg.isRead ? 1 : 0,
    msg.isStarred ? 1 : 0,
    msg.isDraft ? 1 : 0,
    msg.date,
    msg.remoteVersion,
    msg.isDeleted ? 1 : 0,
    msg.deletedAt,
    msg.createdAt,
    msg.updatedAt,
  ];

  static const _columns =
      'id, account_id, remote_id, message_id_header, in_reply_to, '
      'references_header, thread_id, subject, snippet, from_address, from_name, '
      'to_list, cc_list, bcc_list, body_text, body_html_raw, '
      'has_attachments, is_read, is_starred, is_draft, '
      'date, remote_version, is_deleted, deleted_at, created_at, updated_at';

  /// insert_message: plain insert plus folder links, one transaction.
  void insertMessage(MailMessage msg, List<String> folderIds) {
    _tx(() {
      _exec(
        'INSERT INTO messages ($_columns) VALUES '
        '(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, '
        '?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26)',
        _messageParams(msg),
      );
      for (final folderId in folderIds) {
        _exec(
          'INSERT INTO message_folders (message_id, folder_id) VALUES (?1, ?2)',
          [msg.id, folderId],
        );
      }
    });
  }

  /// Update-first upsert (see the Rust comment in upsert_message_with_conn:
  /// INSERT ... ON CONFLICT still fires BEFORE INSERT triggers, and the
  /// remote-id uniqueness triggers would see the row as its own duplicate).
  void _upsertMessage(MailMessage msg) {
    final stmt = _db.prepare(
      'UPDATE messages SET account_id = ?2, remote_id = ?3, '
      'message_id_header = ?4, in_reply_to = ?5, references_header = ?6, '
      'thread_id = ?7, subject = ?8, snippet = ?9, from_address = ?10, '
      'from_name = ?11, to_list = ?12, cc_list = ?13, bcc_list = ?14, '
      'body_text = ?15, body_html_raw = ?16, has_attachments = ?17, '
      'is_read = ?18, is_starred = ?19, is_draft = ?20, date = ?21, '
      'remote_version = ?22, is_deleted = ?23, deleted_at = ?24, '
      'created_at = ?25, updated_at = ?26 WHERE id = ?1',
    );
    try {
      stmt.execute(_messageParams(msg));
    } finally {
      stmt.dispose();
    }
    if (_db.updatedRows == 0) {
      _exec(
        'INSERT INTO messages ($_columns) VALUES '
        '(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, '
        '?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26)',
        _messageParams(msg),
      );
    }
  }

  /// queue_search_pending_with_conn: seconds stamp, operation normalized
  /// (upsert→index, delete→remove, anything else is an error). The bundle
  /// replace path is the exception: it stamps microseconds so same-second
  /// downloads stay distinguishable (see replace_message_bundle).
  void _queueSearchPending(String messageId, String operation) {
    final normalized = switch (operation) {
      'index' || 'upsert' => 'index',
      'remove' || 'delete' => 'remove',
      _ => throw ArgumentError('Unknown search queue operation'),
    };
    _exec(
      'INSERT INTO search_pending (message_id, operation, created_at) '
      'VALUES (?1, ?2, ?3) ON CONFLICT(message_id) DO UPDATE SET '
      'operation = excluded.operation, '
      'created_at = MAX(excluded.created_at, search_pending.created_at + 1)',
      [messageId, normalized, nowSeconds()],
    );
  }

  void _queueSearchPendingMicros(String messageId, String operation) {
    _exec(
      'INSERT INTO search_pending (message_id, operation, created_at) '
      'VALUES (?1, ?2, ?3) ON CONFLICT(message_id) DO UPDATE SET '
      'operation = excluded.operation, '
      'created_at = MAX(excluded.created_at, search_pending.created_at + 1)',
      [messageId, operation, _nowMicros()],
    );
  }

  void _replaceBundle(
    MailMessage msg,
    List<String> folderIds,
    List<MailAttachmentRecord> attachments, {
    required bool queueIndex,
  }) {
    _tx(() {
      _upsertMessage(msg);
      _exec('DELETE FROM message_folders WHERE message_id = ?1', [msg.id]);
      _exec('DELETE FROM attachments WHERE message_id = ?1', [msg.id]);
      for (final folderId in folderIds) {
        _exec(
          'INSERT INTO message_folders (message_id, folder_id) VALUES (?1, ?2)',
          [msg.id, folderId],
        );
      }
      for (final a in attachments) {
        _exec(
          'INSERT INTO attachments (id, message_id, filename, mime_type, '
          'size, local_path, content_id, is_inline) '
          'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)',
          [
            a.id,
            msg.id,
            a.filename,
            a.mimeType,
            a.size,
            a.localPath,
            a.contentId,
            a.isInline ? 1 : 0,
          ],
        );
      }
      if (queueIndex) {
        _queueSearchPendingMicros(
          msg.id,
          (msg.isDeleted || folderIds.isEmpty) ? 'remove' : 'index',
        );
      }
    });
  }

  /// replace_synced_message: bundle replace + search recovery marker.
  void replaceSyncedMessage(
    MailMessage msg,
    List<String> folderIds,
    List<MailAttachmentRecord> attachments,
  ) => _replaceBundle(msg, folderIds, attachments, queueIndex: true);

  /// replace_message_with_attachments: bundle replace without the marker.
  void replaceMessageWithAttachments(
    MailMessage msg,
    List<String> folderIds,
    List<MailAttachmentRecord> attachments,
  ) => _replaceBundle(msg, folderIds, attachments, queueIndex: false);

  /// update_message_flags: only the provided flags change; updated_at bumps.
  void updateMessageFlags(String id, {bool? isRead, bool? isStarred}) {
    final sets = <String>[];
    final values = <Object?>[];
    if (isRead != null) {
      values.add(isRead ? 1 : 0);
      sets.add('is_read = ?${values.length}');
    }
    if (isStarred != null) {
      values.add(isStarred ? 1 : 0);
      sets.add('is_starred = ?${values.length}');
    }
    if (sets.isEmpty) return;
    values.add(nowSeconds());
    sets.add('updated_at = ?${values.length}');
    values.add(id);
    _exec(
      'UPDATE messages SET ${sets.join(', ')} WHERE id = ?${values.length}',
      values,
    );
  }

  /// move_message_to_folder_with_remote_id.
  void moveMessageToFolderWithRemoteId(
    String messageId,
    String targetFolderId, {
    String? remoteId,
  }) {
    if (remoteId != null && remoteId.trim().isEmpty) {
      throw ArgumentError('Empty moved-message identity');
    }
    _tx(() {
      final valid = _db.select(
        'SELECT EXISTS(SELECT 1 FROM messages m JOIN folders f '
        'ON f.account_id = m.account_id WHERE m.id = ? AND f.id = ?) AS ok',
        [messageId, targetFolderId],
      );
      if (valid.first['ok'] != 1) {
        throw ArgumentError(
          'Moved message and folder must belong to the same account',
        );
      }
      _exec('DELETE FROM message_folders WHERE message_id = ?1', [messageId]);
      _exec(
        'INSERT INTO message_folders (message_id, folder_id) VALUES (?1, ?2)',
        [messageId, targetFolderId],
      );
      _exec(
        'UPDATE messages SET is_deleted = 0, deleted_at = NULL, '
        'updated_at = ?1, remote_id = COALESCE(?3, remote_id), '
        'remote_version = CASE WHEN ?3 IS NULL THEN remote_version '
        'ELSE NULL END WHERE id = ?2',
        [nowSeconds(), messageId, remoteId],
      );
      _queueSearchPending(messageId, 'index');
    });
  }

  void addMessageToFolder(String messageId, String folderId) {
    _exec(
      'INSERT OR IGNORE INTO message_folders (message_id, folder_id) '
      'VALUES (?1, ?2)',
      [messageId, folderId],
    );
    _exec(
      'UPDATE messages SET is_deleted = 0, deleted_at = NULL, '
      'updated_at = ?1 WHERE id = ?2',
      [nowSeconds(), messageId],
    );
  }

  void removeMessageFromFolder(String messageId, String folderId) {
    _tx(() {
      _exec(
        'DELETE FROM message_folders WHERE message_id = ?1 AND folder_id = ?2',
        [messageId, folderId],
      );
      final remaining = _db.select(
        'SELECT COUNT(*) AS n FROM message_folders WHERE message_id = ?',
        [messageId],
      );
      final now = nowSeconds();
      if (remaining.first['n'] == 0) {
        _exec(
          'UPDATE messages SET is_deleted = 1, deleted_at = ?1, '
          'updated_at = ?1 WHERE id = ?2',
          [now, messageId],
        );
      } else {
        _exec('UPDATE messages SET updated_at = ?1 WHERE id = ?2', [
          now,
          messageId,
        ]);
      }
    });
  }

  /// soft_delete_message_with_remote_id.
  void softDeleteMessageWithRemoteId(String id, {String? remoteId}) {
    if (remoteId != null && remoteId.trim().isEmpty) {
      throw ArgumentError('Empty soft-deleted message identity');
    }
    _tx(() {
      final now = nowSeconds();
      _exec(
        'UPDATE messages SET is_deleted = 1, deleted_at = ?1, '
        'updated_at = ?1, remote_id = COALESCE(?3, remote_id), '
        'remote_version = CASE WHEN ?3 IS NULL THEN remote_version '
        'ELSE NULL END WHERE id = ?2',
        [now, id, remoteId],
      );
      _queueSearchPending(id, 'remove');
    });
  }

  void softDeleteMessage(String id) => softDeleteMessageWithRemoteId(id);

  void updateRemoteId(String messageId, String newRemoteId) {
    _exec('UPDATE messages SET remote_id = ?1, updated_at = ?2 WHERE id = ?3', [
      newRemoteId,
      nowSeconds(),
      messageId,
    ]);
    if (_db.updatedRows == 0) {
      throw StateError('Message not found for remote_id update: $messageId');
    }
  }

  bool hasMessageByRemoteId(String accountId, String remoteId) {
    final rows = _db.select(
      'SELECT COUNT(*) AS n FROM messages WHERE account_id = ?1 '
      'AND remote_id = ?2 AND is_deleted = 0',
      [accountId, remoteId],
    );
    return (rows.first['n'] as int) > 0;
  }

  String? findMessageIdByRemote(String accountId, String remoteId) {
    final rows = _db.select(
      'SELECT id FROM messages WHERE account_id = ?1 AND remote_id = ?2 '
      'AND is_deleted = 0',
      [accountId, remoteId],
    );
    if (rows.isEmpty) return null;
    return rows.first['id'] as String;
  }

  /// get_existing_remote_ids: which of [remoteIds] are already stored
  /// (non-deleted) for the account.
  Set<String> getExistingRemoteIds(String accountId, List<String> remoteIds) {
    final found = <String>{};
    const chunkSize = 500;
    for (var i = 0; i < remoteIds.length; i += chunkSize) {
      final chunk = remoteIds.sublist(
        i,
        i + chunkSize > remoteIds.length ? remoteIds.length : i + chunkSize,
      );
      if (chunk.isEmpty) continue;
      final placeholders = List.filled(chunk.length, '?').join(', ');
      final rows = _db.select(
        'SELECT remote_id FROM messages WHERE account_id = ? '
        'AND is_deleted = 0 AND remote_id IN ($placeholders)',
        [accountId, ...chunk],
      );
      for (final row in rows) {
        found.add(row['remote_id'] as String);
      }
    }
    return found;
  }

  List<String> getMessageFolderIds(String messageId) {
    final rows = _db.select(
      'SELECT folder_id FROM message_folders WHERE message_id = ?',
      [messageId],
    );
    return [for (final row in rows) row['folder_id'] as String];
  }

  /// insert_folder: upsert by (account_id, remote_id); returns the
  /// effective folder id.
  String insertFolder(FolderRecord folder) {
    final existing = _db.select(
      'SELECT id FROM folders WHERE account_id = ?1 AND remote_id = ?2',
      [folder.accountId, folder.remoteId],
    );
    if (existing.isNotEmpty) {
      final id = existing.first['id'] as String;
      _exec(
        'UPDATE folders SET name = ?1, folder_type = ?2, role = ?3, '
        'sort_order = ?4 WHERE id = ?5',
        [folder.name, folder.folderType, folder.role, folder.sortOrder, id],
      );
      return id;
    }
    _exec(
      'INSERT INTO folders (id, account_id, remote_id, name, folder_type, '
      'role, parent_id, color, is_system, sort_order) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)',
      [
        folder.id,
        folder.accountId,
        folder.remoteId,
        folder.name,
        folder.folderType,
        folder.role,
        folder.parentId,
        folder.color,
        folder.isSystem ? 1 : 0,
        folder.sortOrder,
      ],
    );
    return folder.id;
  }

  void deleteFolderByRemoteId(String accountId, String remoteId) {
    _exec('DELETE FROM folders WHERE account_id = ?1 AND remote_id = ?2', [
      accountId,
      remoteId,
    ]);
  }

  // --- Credential storage raw layer (pebble-crypto storage.rs) ---

  /// The account's raw auth_data ciphertext, or null.
  Uint8List? getAuthDataCiphertext(String accountId) {
    final rows = _db.select('SELECT auth_data FROM accounts WHERE id = ?1', [
      accountId,
    ]);
    if (rows.isEmpty) return null;
    final value = rows.first['auth_data'];
    return value is Uint8List ? value : null;
  }

  void setAuthDataCiphertext(String accountId, Uint8List bytes) {
    _exec('UPDATE accounts SET auth_data = ?1 WHERE id = ?2', [
      bytes,
      accountId,
    ]);
  }

  /// Compare-and-swap used by the legacy-ciphertext upgrade: only
  /// replaces the blob when it still holds the bytes that were read.
  bool compareAndSwapAuthData(
    String accountId,
    Uint8List oldBytes,
    Uint8List newBytes,
  ) {
    _exec(
      'UPDATE accounts SET auth_data = ?1 WHERE id = ?2 AND auth_data = ?3',
      [newBytes, accountId, oldBytes],
    );
    final rows = _db.select('SELECT changes() AS c');
    return (rows.first['c'] as int) == 1;
  }

  Uint8List? getSecureUserDataCiphertext(String key) {
    final rows = _db.select(
      'SELECT value FROM secure_user_data WHERE key = ?1',
      [key],
    );
    if (rows.isEmpty) return null;
    final value = rows.first['value'];
    return value is Uint8List ? value : null;
  }

  void setSecureUserDataCiphertext(String key, Uint8List bytes) {
    _exec(
      'INSERT INTO secure_user_data (key, value, updated_at) VALUES (?1, ?2, ?3) '
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value, '
      'updated_at = excluded.updated_at',
      [key, bytes, nowSeconds()],
    );
  }

  bool compareAndSwapSecureUserData(
    String key,
    Uint8List oldBytes,
    Uint8List newBytes,
  ) {
    _exec(
      'UPDATE secure_user_data SET value = ?1, updated_at = ?2 '
      'WHERE key = ?3 AND value = ?4',
      [newBytes, nowSeconds(), key, oldBytes],
    );
    final rows = _db.select('SELECT changes() AS c');
    return (rows.first['c'] as int) == 1;
  }

  /// insert_secure_user_data_if_absent: true when the row was
  /// created.
  bool insertSecureUserDataIfAbsent(String key, Uint8List bytes) {
    _exec(
      'INSERT OR IGNORE INTO secure_user_data (key, value, updated_at) '
      'VALUES (?1, ?2, ?3)',
      [key, bytes, nowSeconds()],
    );
    final rows = _db.select('SELECT changes() AS c');
    return (rows.first['c'] as int) == 1;
  }

  void deleteSecureUserData(String key) {
    _exec('DELETE FROM secure_user_data WHERE key = ?1', [key]);
  }

  // --- Translate config, contacts and settings backup
  // (cloud_sync.rs) ---

  TranslateConfigRecord? getTranslateConfig() {
    final rows = _db.select('SELECT * FROM translate_config LIMIT 1');
    if (rows.isEmpty) return null;
    final row = rows.first;
    return TranslateConfigRecord(
      id: row['id'] as String,
      providerType: row['provider_type'] as String,
      config: row['config'] as String,
      isEnabled: (row['is_enabled'] as int) != 0,
      createdAt: row['created_at'] as int,
      updatedAt: row['updated_at'] as int,
    );
  }

  void saveTranslateConfigRecord(TranslateConfigRecord record) {
    _exec(
      'INSERT INTO translate_config (id, provider_type, config, is_enabled, created_at, updated_at) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6) '
      'ON CONFLICT(id) DO UPDATE SET provider_type = excluded.provider_type, '
      'config = excluded.config, is_enabled = excluded.is_enabled, updated_at = excluded.updated_at',
      [
        record.id,
        record.providerType,
        record.config,
        record.isEnabled ? 1 : 0,
        record.createdAt,
        record.updatedAt,
      ],
    );
  }

  void deleteTranslateConfig() {
    _exec('DELETE FROM translate_config', []);
  }

  /// compare_exchange_translate_config_blob: swaps the stored
  /// config blob only when it still equals [expected] (the lazy
  /// encryption-migration write in intelligence/translate.rs).
  bool compareExchangeTranslateConfigBlob(String expected, String replacement) {
    _exec('UPDATE translate_config SET config = ?2 WHERE config = ?1', [
      expected,
      replacement,
    ]);
    final rows = _db.select('SELECT changes() AS c');
    return (rows.first['c'] as int) > 0;
  }

  AiConfigRecord? getAiConfig() {
    final rows = _db.select('SELECT * FROM ai_config LIMIT 1');
    if (rows.isEmpty) return null;
    final row = rows.first;
    return AiConfigRecord(
      id: row['id'] as String,
      providerType: row['provider_type'] as String,
      config: row['config'] as String,
      isEnabled: (row['is_enabled'] as int) != 0,
      createdAt: row['created_at'] as int,
      updatedAt: row['updated_at'] as int,
    );
  }

  void saveAiConfigRecord(AiConfigRecord record) {
    _exec(
      'INSERT INTO ai_config (id, provider_type, config, is_enabled, created_at, updated_at) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6) '
      'ON CONFLICT(id) DO UPDATE SET provider_type = excluded.provider_type, '
      'config = excluded.config, is_enabled = excluded.is_enabled, updated_at = excluded.updated_at',
      [
        record.id,
        record.providerType,
        record.config,
        record.isEnabled ? 1 : 0,
        record.createdAt,
        record.updatedAt,
      ],
    );
  }

  void deleteAiConfig() {
    _exec('DELETE FROM ai_config', []);
  }

  /// compare_exchange_ai_config_blob (see the translate twin).
  bool compareExchangeAiConfigBlob(String expected, String replacement) {
    _exec('UPDATE ai_config SET config = ?2 WHERE config = ?1', [
      expected,
      replacement,
    ]);
    final rows = _db.select('SELECT changes() AS c');
    return (rows.first['c'] as int) > 0;
  }

  List<ContactRecord> listAllContactsForBackup() {
    final contacts = <ContactRecord>[];
    while (true) {
      final page = listContacts(limit: 200, offset: contacts.length);
      contacts.addAll(page);
      if (page.length < 200) return contacts;
    }
  }

  /// replace_contacts_with_conn: validate everything first
  /// (ids, email ids and addresses unique), then swap the
  /// whole address book in one transaction.
  void replaceContacts(List<ContactRecord> contacts) {
    final contactIds = <String>{};
    final emailIds = <String>{};
    final normalizedAddresses = <String>{};
    final prepared = <(ContactRecord, List<(String, String)>)>[];
    for (final contact in contacts) {
      if (contact.id.trim().isEmpty) {
        throw MailValidationError('Restored contact id must not be empty');
      }
      if (!contactIds.add(contact.id)) {
        throw MailValidationError(
          'Duplicate restored contact id: ${contact.id}',
        );
      }
      final input = ContactInput(
        id: contact.id,
        displayName: contact.displayName,
        notes: contact.notes,
        isFavorite: contact.isFavorite,
        emails: [
          for (final email in contact.emails)
            ContactEmailInput(
              id: email.id,
              address: email.address,
              label: email.label,
              isPrimary: email.isPrimary,
            ),
        ],
      );
      final preparedEmails = validateContactInput(input);
      for (var i = 0; i < contact.emails.length; i++) {
        final email = contact.emails[i];
        if (email.id.trim().isEmpty) {
          throw MailValidationError(
            'Restored contact email id must not be empty',
          );
        }
        if (!emailIds.add(email.id)) {
          throw MailValidationError(
            'Duplicate restored contact email id: ${email.id}',
          );
        }
        final normalized = preparedEmails[i].$2;
        if (!normalizedAddresses.add(normalized)) {
          throw MailValidationError(
            'Duplicate restored contact email address: $normalized',
          );
        }
      }
      prepared.add((contact, preparedEmails));
    }
    _tx(() {
      _exec('DELETE FROM contacts');
      for (final (contact, preparedEmails) in prepared) {
        _exec(
          'INSERT INTO contacts (id, display_name, notes, is_favorite, created_at, updated_at) '
          'VALUES (?1, ?2, ?3, ?4, ?5, ?6)',
          [
            contact.id,
            contact.displayName.trim(),
            contact.notes.trim(),
            contact.isFavorite ? 1 : 0,
            contact.createdAt,
            contact.updatedAt,
          ],
        );
        for (var i = 0; i < contact.emails.length; i++) {
          final email = contact.emails[i];
          final (address, normalized) = preparedEmails[i];
          _exec(
            'INSERT INTO contact_emails (id, contact_id, address, normalized_address, label, is_primary, created_at) '
            'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)',
            [
              email.id,
              contact.id,
              address,
              normalized,
              email.label,
              email.isPrimary ? 1 : 0,
              contact.createdAt,
            ],
          );
        }
      }
    });
  }

  bool accountHasMessages(String accountId) {
    final rows = _db.select(
      'SELECT EXISTS(SELECT 1 FROM messages WHERE account_id = ?1) AS e',
      [accountId],
    );
    return (rows.first['e'] as int) != 0;
  }

  /// export_settings (cloud_sync.rs): the SettingsBackup JSON
  /// map. The translate config is redacted; kanban notes are
  /// attached by the mail layer.
  bool hasLocalLoginForBackup(String id) => _db.select(
    'SELECT auth_data IS NOT NULL AND length(auth_data) > 0 AS configured '
    'FROM accounts WHERE id = ?1',
    [id],
  ).firstOrNull?['configured'] == 1;

  Map<String, dynamic> exportSettingsMap() {
    final translate = getTranslateConfig();
    return {
      'version': 3,
      'exported_at': nowSeconds(),
      'accounts': [
        for (final account in listFullAccounts())
          {
            'account_label': account.accountLabel,
            'id': account.id,
            'email': account.email,
            'display_name': account.displayName,
            'color': account.color,
            'provider': account.provider,
          },
      ],
      'rules': [
        for (final rule in listRules())
          {
            'id': rule.id,
            'name': rule.name,
            'priority': rule.priority,
            'conditions': rule.conditions,
            'actions': rule.actions,
            'is_enabled': rule.isEnabled,
            'created_at': rule.createdAt,
            'updated_at': rule.updatedAt,
          },
      ],
      'kanban_cards': [
        for (final card in listKanbanCards())
          {
            'message_id': card.messageId,
            'column': card.column,
            'position': card.position,
            'created_at': card.createdAt,
            'updated_at': card.updatedAt,
          },
      ],
      'kanban_context_notes': <String, String>{},
      'contacts': [
        for (final contact in listAllContactsForBackup()) contact.toJson(),
      ],
      'translate_config': translate == null
          ? null
          : (translate.toJson()..['config'] = ''),
    };
  }

  /// import_settings_with_private_data (cloud_sync.rs): one
  /// transaction; [backup] is the parsed, schema-validated
  /// SettingsBackup JSON.
  void importSettingsWithPrivateData(
    Map<String, dynamic> backup,
    RestoredPrivateData privateData,
  ) {
    _tx(() {
      final now = nowSeconds();
      final accounts = (backup['accounts'] as List? ?? const [])
          .whereType<Map<String, dynamic>>();
      for (final ab in accounts) {
        final id = ab['id'] as String;
        final label = normalizeAccountLabel(ab['account_label'] as String?);
        final existing = _db.select(
          'SELECT color FROM accounts WHERE id = ?1',
          [id],
        );
        final exists = existing.isNotEmpty;
        final color =
            (ab['color'] as String?) ??
            (exists ? existing.first['color'] as String? : null);
        if (!exists) {
          final syncState = jsonEncode({
            'provider': ab['provider'],
            'needs_reauth': true,
            'restore_is_partial': true,
            'restored_from_backup_at': now,
          });
          _exec(
            'INSERT INTO accounts (id, email, display_name, color, provider, sync_state, created_at, updated_at, account_label) '
            'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)',
            [
              id,
              ab['email'],
              ab['display_name'],
              color,
              ab['provider'],
              syncState,
              now,
              now,
              label,
            ],
          );
        } else {
          _exec(
            "UPDATE accounts SET email = CASE WHEN provider IN ('gmail', 'outlook') THEN email ELSE ?1 END, "
            'display_name = ?2, color = ?3, updated_at = ?4, account_label = ?5 WHERE id = ?6',
            [ab['email'], ab['display_name'], color, now, label, id],
          );
        }
      }
      _exec('DELETE FROM rules');
      final rules = (backup['rules'] as List? ?? const [])
          .whereType<Map<String, dynamic>>();
      for (final rule in rules) {
        _exec(
          'INSERT INTO rules (id, name, priority, conditions, actions, is_enabled, created_at, updated_at) '
          'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)',
          [
            rule['id'],
            rule['name'],
            rule['priority'],
            rule['conditions'],
            rule['actions'],
            rule['is_enabled'] == true ? 1 : 0,
            rule['created_at'],
            rule['updated_at'],
          ],
        );
      }
      // Cards whose message is not in this database are skipped
      // rather than aborting the whole restore.
      _exec('DELETE FROM kanban_cards');
      final cards = (backup['kanban_cards'] as List? ?? const [])
          .whereType<Map<String, dynamic>>();
      for (final card in cards) {
        final messageId = card['message_id'] as String;
        final messageRows = _db.select(
          'SELECT EXISTS(SELECT 1 FROM messages WHERE id = ?1) AS e',
          [messageId],
        );
        if ((messageRows.first['e'] as int) == 0) continue;
        _exec(
          'INSERT INTO kanban_cards (message_id, column_name, position, created_at, updated_at) '
          'VALUES (?1, ?2, ?3, ?4, ?5)',
          [
            messageId,
            card['column'],
            card['position'],
            card['created_at'],
            card['updated_at'],
          ],
        );
      }
      final version = (backup['version'] as num?)?.toInt() ?? 1;
      if (version >= 2 && backup['contacts'] is List) {
        replaceContacts([
          for (final contact
              in (backup['contacts'] as List).whereType<Map<String, dynamic>>())
            ContactRecord.fromJson(contact),
        ]);
      }
      final translate = backup['translate_config'];
      if (translate is Map<String, dynamic>) {
        final record = TranslateConfigRecord.fromJson(translate);
        if (record.config.isNotEmpty) saveTranslateConfigRecord(record);
      }
      for (final item in privateData.secureUserData) {
        if (item.key.trim().isEmpty) {
          throw MailValidationError(
            'Restored secure user data key cannot be empty',
          );
        }
        final encrypted = item.encrypted;
        if (encrypted != null) {
          _exec(
            'INSERT INTO secure_user_data (key, value, updated_at) VALUES (?1, ?2, ?3) '
            'ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at',
            [item.key, encrypted, now],
          );
        } else {
          _exec('DELETE FROM secure_user_data WHERE key = ?1', [item.key]);
        }
      }
      for (final auth in privateData.authData) {
        final rows = _db.select(
          'SELECT provider, auth_data IS NOT NULL AS has_auth, oauth_subject, '
          'EXISTS(SELECT 1 FROM messages WHERE account_id = accounts.id) '
          'OR EXISTS(SELECT 1 FROM folders WHERE account_id = accounts.id) '
          "OR COALESCE(json_extract(sync_state, '\$.last_sync_cursor'), '') != '' AS bound "
          'FROM accounts WHERE id = ?1',
          [auth.accountId],
        );
        if (rows.isEmpty) {
          throw MailValidationError(
            'Backup secret references missing account: ${auth.accountId}',
          );
        }
        final row = rows.first;
        final provider = row['provider'] as String;
        if (provider != auth.provider) {
          throw MailValidationError(
            'Backup authorization does not match the account provider',
          );
        }
        final bound =
            (row['has_auth'] as int) != 0 ||
            row['oauth_subject'] != null ||
            (row['bound'] as int) != 0;
        // Never replace a connected/bound OAuth mailbox with
        // credentials from a backup.
        if ((provider == 'gmail' || provider == 'outlook') && bound) {
          continue;
        }
        _exec(
          'UPDATE accounts SET auth_data = ?1, updated_at = ?2 WHERE id = ?3',
          [auth.encrypted, now, auth.accountId],
        );
        final stateRows = _db.select(
          'SELECT sync_state FROM accounts WHERE id = ?1',
          [auth.accountId],
        );
        final rawState = stateRows.first['sync_state'] as String?;
        final state = rawState == null
            ? <String, dynamic>{}
            : (jsonDecode(rawState) as Map<String, dynamic>);
        state['provider'] = auth.provider;
        state.remove('needs_reauth');
        state.remove('restore_is_partial');
        _exec(
          'UPDATE accounts SET sync_state = ?1, updated_at = ?2 WHERE id = ?3',
          [jsonEncode(state), now, auth.accountId],
        );
      }
      final privateTranslate = privateData.translateConfig;
      if (privateTranslate != null) saveTranslateConfigRecord(privateTranslate);
    });
  }

  /// The account's parsed sync_state JSON (read-only view).
  Map<String, dynamic>? getSyncStateRaw(String accountId) =>
      _syncState(accountId);

  // --- Account sync state (accounts.sync_state JSON) ---

  Map<String, dynamic>? _syncState(String accountId) {
    final rows = _db.select('SELECT sync_state FROM accounts WHERE id = ?1', [
      accountId,
    ]);
    if (rows.isEmpty) return null;
    final raw = rows.first['sync_state'] as String?;
    if (raw == null || raw.isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
    return <String, dynamic>{};
  }

  /// update_sync_state: read-modify-write preserving unmodelled fields
  /// (the Rust SyncState keeps them via serde flatten).
  void updateSyncState(
    String accountId,
    void Function(Map<String, dynamic>) mutate,
  ) {
    final state = _syncState(accountId) ?? <String, dynamic>{};
    mutate(state);
    // Only the modelled Option fields are omitted when null (serde
    // skip_serializing_if); unknown extra fields round-trip verbatim,
    // including explicit nulls.
    for (final key in const [
      'provider',
      'last_sync_cursor',
      'imap',
      'smtp',
      'selected_imap_folder_remote_ids',
    ]) {
      if (state[key] == null) state.remove(key);
    }
    _exec(
      'UPDATE accounts SET sync_state = ?1, updated_at = ?2 WHERE id = ?3',
      [jsonEncode(state), nowSeconds(), accountId],
    );
  }

  String? getSyncCursor(String accountId) {
    final state = _syncState(accountId);
    return state?['last_sync_cursor'] as String?;
  }

  /// pop3_seen_uidls extra from the account sync state: UIDLs the POP3
  /// worker has already downloaded (POP3 has no server-side flags, so
  /// this list is the dedup record for messages later deleted locally).
  List<String> getPop3SeenUidls(String accountId) {
    final state = _syncState(accountId);
    final raw = state?['pop3_seen_uidls'];
    if (raw is List) {
      return [
        for (final e in raw)
          if (e is String) e,
      ];
    }
    return const [];
  }

  // --- Pending mail ops (pending_ops.rs) ---

  String insertPendingMailOp(
    String accountId,
    String messageId,
    String opType,
    String payloadJson,
  ) {
    final id = newId();
    final now = nowSeconds();
    _exec(
      'INSERT INTO pending_mail_ops '
      '(id, account_id, message_id, op_type, payload_json, status, '
      'attempts, last_error, created_at, updated_at) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, NULL, ?7, ?7)',
      [id, accountId, messageId, opType, payloadJson, 'pending', now],
    );
    return id;
  }

  static PendingMailOp _rowToPendingMailOp(Row row) => PendingMailOp(
    id: row['id'] as String,
    accountId: row['account_id'] as String,
    messageId: row['message_id'] as String,
    opType: row['op_type'] as String,
    payloadJson: row['payload_json'] as String,
    status: pendingMailOpStatusFromWire(row['status'] as String),
    attempts: row['attempts'] as int,
    lastError: row['last_error'] as String?,
    createdAt: row['created_at'] as int,
    updatedAt: row['updated_at'] as int,
    nextRetryAt: row['next_retry_at'] as int?,
  );

  static const _pendingMailOpColumns =
      'id, account_id, message_id, op_type, payload_json, status, '
      'attempts, last_error, created_at, updated_at, next_retry_at';

  List<PendingMailOp> listPendingMailOps(String accountId) {
    final rows = _db.select(
      'SELECT $_pendingMailOpColumns FROM pending_mail_ops '
      'WHERE account_id = ?1 ORDER BY updated_at ASC',
      [accountId],
    );
    return [for (final row in rows) _rowToPendingMailOp(row)];
  }

  List<PendingMailOp> listActivePendingMailOps({
    String? accountId,
    required int limit,
  }) {
    final rows = _db.select(
      'SELECT $_pendingMailOpColumns FROM pending_mail_ops '
      "WHERE status != 'done' AND (?1 IS NULL OR account_id = ?1) "
      'ORDER BY updated_at DESC LIMIT ?2',
      [accountId, limit < 1 ? 1 : limit],
    );
    return [for (final row in rows) _rowToPendingMailOp(row)];
  }

  /// list_retryable_pending_mail_ops: pending ops, plus failed ops
  /// whose backoff has elapsed and that still have attempts left.
  List<PendingMailOp> listRetryablePendingMailOps(int limit, {String? opType}) {
    final rows = _db.select(
      'SELECT $_pendingMailOpColumns FROM pending_mail_ops '
      "WHERE (status = 'pending' OR (status = 'failed' "
      'AND attempts < ?2 AND (next_retry_at IS NULL OR next_retry_at <= ?3))'
      ') AND (?4 IS NULL OR op_type = ?4) ORDER BY updated_at ASC LIMIT ?1',
      [limit, maxPendingMailOpAttempts, nowSeconds(), opType],
    );
    return [for (final row in rows) _rowToPendingMailOp(row)];
  }

  PendingMailOpsSummary pendingMailOpsSummary({String? accountId}) {
    final rows = _db.select(
      'SELECT '
      "COALESCE(SUM(CASE WHEN status = 'pending' THEN 1 ELSE 0 END), 0) AS p, "
      "COALESCE(SUM(CASE WHEN status = 'in_progress' THEN 1 ELSE 0 END), 0) AS ip, "
      "COALESCE(SUM(CASE WHEN status = 'failed' THEN 1 ELSE 0 END), 0) AS f, "
      'MAX(updated_at) AS u FROM pending_mail_ops '
      "WHERE status != 'done' AND (?1 IS NULL OR account_id = ?1)",
      [accountId],
    );
    final row = rows.first;
    final pending = row['p'] as int;
    final inProgress = row['ip'] as int;
    final failed = row['f'] as int;
    final errorRows = _db.select(
      'SELECT last_error FROM pending_mail_ops '
      "WHERE status = 'failed' AND last_error IS NOT NULL "
      'AND (?1 IS NULL OR account_id = ?1) ORDER BY updated_at DESC LIMIT 1',
      [accountId],
    );
    return PendingMailOpsSummary(
      pendingCount: pending,
      inProgressCount: inProgress,
      failedCount: failed,
      totalActiveCount: pending + inProgress + failed,
      lastError: errorRows.isEmpty
          ? null
          : errorRows.first['last_error'] as String?,
      updatedAt: row['u'] as int?,
    );
  }

  void markPendingMailOpInProgress(String id) {
    _exec(
      "UPDATE pending_mail_ops SET status = 'in_progress', updated_at = ?1 "
      'WHERE id = ?2',
      [nowSeconds(), id],
    );
  }

  /// reset_in_progress_pending_mail_ops: interrupted sends without a
  /// durable remote-success receipt are stopped (never auto-retried,
  /// to avoid duplicates); every other interrupted op goes back to
  /// pending.
  void resetInProgressPendingMailOps() {
    _tx(() {
      final sends = _db.select(
        'SELECT id, payload_json FROM pending_mail_ops '
        "WHERE status = 'in_progress' AND op_type = 'send'",
      );
      final now = nowSeconds();
      for (final row in sends) {
        var remoteSucceeded = false;
        try {
          final decoded = jsonDecode(row['payload_json'] as String);
          if (decoded is Map) {
            remoteSucceeded = decoded['remote_succeeded'] == true;
          }
        } catch (_) {}
        if (!remoteSucceeded) {
          _exec(
            "UPDATE pending_mail_ops SET status = 'failed', attempts = ?1, "
            'last_error = ?2, updated_at = ?3, next_retry_at = NULL '
            'WHERE id = ?4',
            [
              maxPendingMailOpAttempts,
              'Send outcome is unknown after interruption; it was not '
                  'retried automatically to avoid a duplicate. Check Sent '
                  'before dismissing or sending again.',
              now,
              row['id'],
            ],
          );
        }
      }
      _exec(
        "UPDATE pending_mail_ops SET status = 'pending', updated_at = ?1, "
        "next_retry_at = NULL WHERE status = 'in_progress'",
        [now],
      );
    });
  }

  void markPendingMailOpRemoteSucceeded(String id) {
    _markPendingMailOpRemoteResult(id, null);
  }

  /// Save a move receipt before changing local folder membership, so
  /// a retry never reuses the source UID.
  void markPendingMailOpMoved(String id, String remoteId) {
    if (remoteId.trim().isEmpty) {
      throw ArgumentError('Empty moved-message identity');
    }
    _markPendingMailOpRemoteResult(id, remoteId);
  }

  void _markPendingMailOpRemoteResult(String id, String? remoteId) {
    final rows = _db.select(
      'SELECT payload_json FROM pending_mail_ops WHERE id = ?1',
      [id],
    );
    if (rows.isEmpty) throw StateError('Pending mail op not found: $id');
    final Object? decoded;
    try {
      decoded = jsonDecode(rows.first['payload_json'] as String);
    } catch (e) {
      throw StateError('Invalid pending op payload: $e');
    }
    if (decoded is! Map<String, dynamic>) {
      throw StateError('Pending op payload must be a JSON object');
    }
    decoded['remote_succeeded'] = true;
    if (remoteId != null) decoded['moved_remote_id'] = remoteId;
    _exec(
      'UPDATE pending_mail_ops SET payload_json = ?1, updated_at = ?2 '
      'WHERE id = ?3',
      [jsonEncode(decoded), nowSeconds(), id],
    );
  }

  /// Keep the operation visible, but require manual intervention
  /// before another attempt.
  void markPendingMailOpStopped(String id, String error) {
    _exec(
      "UPDATE pending_mail_ops SET status = 'failed', attempts = ?1, "
      'last_error = ?2, updated_at = ?3, next_retry_at = NULL WHERE id = ?4',
      [maxPendingMailOpAttempts, error, nowSeconds(), id],
    );
  }

  void markPendingMailOpOutcomeUnknown(String id, String error) {
    markPendingMailOpStopped(id, error);
  }

  void markPendingMailOpFailed(String id, String error) {
    final rows = _db.select(
      'SELECT attempts FROM pending_mail_ops WHERE id = ?1',
      [id],
    );
    final current = rows.isEmpty ? 0 : rows.first['attempts'] as int;
    final attempts = current + 1;
    final now = nowSeconds();
    final nextRetryAt = attempts < maxPendingMailOpAttempts
        ? now + pendingMailRetryDelaySecs(attempts)
        : null;
    _exec(
      "UPDATE pending_mail_ops SET status = 'failed', "
      'attempts = attempts + 1, last_error = ?1, updated_at = ?2, '
      'next_retry_at = ?3 WHERE id = ?4',
      [error, now, nextRetryAt, id],
    );
  }

  int dismissFailedPendingMailOps({String? accountId}) {
    var count = 0;
    _tx(() {
      final rows = _db.select(
        "SELECT COUNT(*) AS c FROM pending_mail_ops WHERE status = 'failed' "
        'AND (?1 IS NULL OR account_id = ?1)',
        [accountId],
      );
      count = rows.first['c'] as int;
      _exec(
        "UPDATE pending_mail_ops SET status = 'done', last_error = NULL, "
        'updated_at = ?1, next_retry_at = NULL '
        "WHERE status = 'failed' AND (?2 IS NULL OR account_id = ?2)",
        [nowSeconds(), accountId],
      );
    });
    return count;
  }

  void markPendingMailOpDone(String id) {
    _exec(
      "UPDATE pending_mail_ops SET status = 'done', last_error = NULL, "
      'updated_at = ?1, next_retry_at = NULL WHERE id = ?2',
      [nowSeconds(), id],
    );
  }

  // --- Outgoing send preparation (messages.rs) ---

  /// add_search_pending (search_pending.rs).
  void addSearchPending(List<String> messageIds, String operation) {
    _tx(() {
      for (final id in messageIds) {
        _queueSearchPending(id, operation);
      }
    });
  }

  /// list_search_pending: queued (message_id, operation) pairs,
  /// oldest first.
  List<(String, String)> listSearchPending() {
    final rows = _db.select(
      'SELECT message_id, operation FROM search_pending ORDER BY created_at',
    );
    return [
      for (final row in rows)
        (row['message_id'] as String, row['operation'] as String),
    ];
  }

  /// search_pending_marker: the (operation, stamp) a refresh
  /// pass snapshots before processing, so it can later clear
  /// exactly the rows it handled.
  (String, int)? searchPendingMarker(String messageId) {
    final rows = _db.select(
      'SELECT operation, created_at FROM search_pending WHERE message_id = ?',
      [messageId],
    );
    if (rows.isEmpty) return null;
    return (
      rows.first['operation'] as String,
      (rows.first['created_at'] as num).toInt(),
    );
  }

  /// clear_search_pending_markers: deletes only rows still
  /// carrying the exact snapshotted (operation, stamp).
  void clearSearchPendingMarkers(List<(String, String, int)> markers) {
    _tx(() {
      for (final (id, operation, stamp) in markers) {
        _db.execute(
          'DELETE FROM search_pending WHERE message_id = ? AND operation = ? AND created_at = ?',
          [id, operation, stamp],
        );
      }
    });
  }

  /// list_full_messages_by_account (messages.rs): undeleted
  /// messages of one account, newest first, paged.
  List<MailMessage> listFullMessagesByAccount(
    String accountId,
    int limit,
    int offset,
  ) {
    final rows = _db.select(
      'SELECT $_columns FROM messages '
      'WHERE account_id = ? AND is_deleted = 0 '
      'ORDER BY date DESC, id ASC LIMIT ? OFFSET ?',
      [accountId, limit, offset],
    );
    return [for (final row in rows) _rowToMessage(row)];
  }

  /// get_message_folder_ids_batch (messages.rs): folder
  /// memberships for a set of messages in one query.
  Map<String, List<String>> getMessageFolderIdsBatch(List<String> messageIds) {
    final out = <String, List<String>>{};
    if (messageIds.isEmpty) return out;
    for (var start = 0; start < messageIds.length; start += 500) {
      final end = start + 500 > messageIds.length
          ? messageIds.length
          : start + 500;
      final chunk = messageIds.sublist(start, end);
      final placeholders = List.filled(chunk.length, '?').join(', ');
      final rows = _db.select(
        'SELECT message_id, folder_id FROM message_folders '
        'WHERE message_id IN ($placeholders)',
        chunk,
      );
      for (final row in rows) {
        out
            .putIfAbsent(row['message_id'] as String, () => <String>[])
            .add(row['folder_id'] as String);
      }
    }
    return out;
  }

  FolderRecord? findFolderByRoleOrNull(String accountId, String role) {
    for (final folder in listFoldersFull(accountId)) {
      if (folder.role == role) return folder;
    }
    return null;
  }

  // --- Accounts and drafts (messages.rs) ---

  /// All account ids in account order (created_at ASC).
  List<String> listAccountIds() {
    final rows = _db.select('SELECT id FROM accounts ORDER BY created_at ASC');
    return [for (final row in rows) row['id'] as String];
  }

  // --- Rules (store rules.rs) ---

  List<RuleRecord> listRules() {
    final rows = _db.select(
      'SELECT id, name, priority, conditions, actions, is_enabled, '
      'created_at, updated_at FROM rules ORDER BY priority ASC',
    );
    return [
      for (final row in rows)
        RuleRecord(
          id: row['id'] as String,
          name: row['name'] as String,
          priority: row['priority'] as int,
          conditions: row['conditions'] as String,
          actions: row['actions'] as String,
          isEnabled: (row['is_enabled'] as int) != 0,
          createdAt: row['created_at'] as int,
          updatedAt: row['updated_at'] as int,
        ),
    ];
  }

  void insertRule(RuleRecord rule) {
    _exec(
      'INSERT INTO rules (id, name, priority, conditions, actions, '
      'is_enabled, created_at, updated_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)',
      [
        rule.id,
        rule.name,
        rule.priority,
        rule.conditions,
        rule.actions,
        rule.isEnabled ? 1 : 0,
        rule.createdAt,
        rule.updatedAt,
      ],
    );
  }

  void updateRule(RuleRecord rule) {
    _exec(
      'UPDATE rules SET name = ?1, priority = ?2, conditions = ?3, '
      'actions = ?4, is_enabled = ?5, updated_at = ?6 WHERE id = ?7',
      [
        rule.name,
        rule.priority,
        rule.conditions,
        rule.actions,
        rule.isEnabled ? 1 : 0,
        rule.updatedAt,
        rule.id,
      ],
    );
  }

  void deleteRule(String id) {
    _exec('DELETE FROM rules WHERE id = ?1', [id]);
  }

  // --- Labels (store labels.rs) ---

  /// Find or create a label by name, returning its id.
  String findOrCreateLabel(String name) {
    final rows = _db.select('SELECT id FROM labels WHERE name = ?1', [name]);
    if (rows.isNotEmpty) return rows.first['id'] as String;
    final id = newId();
    _exec(
      "INSERT INTO labels (id, name, color, is_system) VALUES (?1, ?2, '#808080', 0)",
      [id, name],
    );
    return id;
  }

  /// Add a label to a message (by label name).
  void addLabel(String messageId, String labelName) {
    final labelId = findOrCreateLabel(labelName);
    _exec(
      'INSERT OR IGNORE INTO message_labels (message_id, label_id) VALUES (?1, ?2)',
      [messageId, labelId],
    );
  }

  /// Remove a label from a message (by label name).
  void removeLabel(String messageId, String labelName) {
    _exec(
      'DELETE FROM message_labels WHERE message_id = ?1 '
      'AND label_id IN (SELECT id FROM labels WHERE name = ?2)',
      [messageId, labelName],
    );
  }

  List<LabelRecord> getMessageLabels(String messageId) {
    final rows = _db.select(
      'SELECT l.id, l.name, l.color, l.is_system, l.rule_id FROM labels l '
      'INNER JOIN message_labels ml ON ml.label_id = l.id '
      'WHERE ml.message_id = ?1 ORDER BY l.name',
      [messageId],
    );
    return [for (final row in rows) _rowToLabel(row)];
  }

  List<LabelRecord> listLabels() {
    final rows = _db.select(
      'SELECT id, name, color, is_system, rule_id FROM labels ORDER BY name',
    );
    return [for (final row in rows) _rowToLabel(row)];
  }

  static LabelRecord _rowToLabel(Row row) => LabelRecord(
    id: row['id'] as String,
    name: row['name'] as String,
    color: row['color'] as String,
    isSystem: (row['is_system'] as int) != 0,
    ruleId: row['rule_id'] as String?,
  );

  // --- Kanban (store kanban.rs) ---

  void upsertKanbanCard(KanbanCardRecord card) {
    _exec(
      'INSERT INTO kanban_cards (message_id, column_name, position, '
      'created_at, updated_at) VALUES (?1, ?2, ?3, ?4, ?5) '
      'ON CONFLICT(message_id) DO UPDATE SET '
      'column_name = excluded.column_name, position = excluded.position, '
      'updated_at = excluded.updated_at',
      [
        card.messageId,
        card.column,
        card.position,
        card.createdAt,
        card.updatedAt,
      ],
    );
  }

  void deleteKanbanCard(String messageId) {
    _exec('DELETE FROM kanban_cards WHERE message_id = ?1', [messageId]);
  }

  List<KanbanCardRecord> listKanbanCards({String? column, String? accountId}) {
    var sql =
        'SELECT message_id, column_name, position, created_at, updated_at FROM kanban_cards';
    final clauses = <String>[];
    final params = <Object?>[];
    if (column != null) {
      params.add(column);
      clauses.add('column_name = ?${params.length}');
    }
    if (accountId != null && accountId.isNotEmpty) {
      params.add(accountId);
      clauses.add(
        'message_id IN (SELECT id FROM messages WHERE account_id = ?${params.length})',
      );
    }
    if (clauses.isNotEmpty) sql += ' WHERE ${clauses.join(' AND ')}';
    sql += ' ORDER BY position ASC';
    final rows = _db.select(sql, params);
    return [
      for (final row in rows)
        KanbanCardRecord(
          messageId: row['message_id'] as String,
          column: row['column_name'] as String,
          position: row['position'] as int,
          createdAt: row['created_at'] as int,
          updatedAt: row['updated_at'] as int,
        ),
    ];
  }

  // --- Snoozed messages (store snooze.rs) ---

  void snoozeMessage(SnoozedMessageRecord snooze) {
    _exec(
      'INSERT OR REPLACE INTO snoozed_messages (message_id, snoozed_at, '
      'unsnoozed_at, return_to) VALUES (?1, ?2, ?3, ?4)',
      [snooze.messageId, snooze.snoozedAt, snooze.unsnoozedAt, snooze.returnTo],
    );
  }

  List<SnoozedMessageRecord> listSnoozedMessages({String? accountId}) {
    final rows = accountId != null && accountId.isNotEmpty
        ? _db.select(
            'SELECT message_id, snoozed_at, unsnoozed_at, return_to '
            'FROM snoozed_messages WHERE message_id IN '
            '(SELECT id FROM messages WHERE account_id = ?1)',
            [accountId],
          )
        : _db.select(
            'SELECT message_id, snoozed_at, unsnoozed_at, return_to '
            'FROM snoozed_messages',
          );
    return [for (final row in rows) _rowToSnoozed(row)];
  }

  List<SnoozedMessageRecord> getDueSnoozed(int now) {
    final rows = _db.select(
      'SELECT message_id, snoozed_at, unsnoozed_at, return_to '
      'FROM snoozed_messages WHERE unsnoozed_at <= ?1',
      [now],
    );
    return [for (final row in rows) _rowToSnoozed(row)];
  }

  SnoozedMessageRecord? getSnoozedMessage(String messageId) {
    final rows = _db.select(
      'SELECT message_id, snoozed_at, unsnoozed_at, return_to '
      'FROM snoozed_messages WHERE message_id = ?1',
      [messageId],
    );
    return rows.isEmpty ? null : _rowToSnoozed(rows.first);
  }

  void unsnoozeMessage(String messageId) {
    _exec('DELETE FROM snoozed_messages WHERE message_id = ?1', [messageId]);
  }

  static SnoozedMessageRecord _rowToSnoozed(Row row) => SnoozedMessageRecord(
    messageId: row['message_id'] as String,
    snoozedAt: row['snoozed_at'] as int,
    unsnoozedAt: row['unsnoozed_at'] as int,
    returnTo: row['return_to'] as String,
  );

  // --- Trusted senders (store trusted_senders.rs) ---

  /// One row per sender address: trusting the same address in a
  /// second mailbox replaces the row (the recorded account is the
  /// one that granted the trust).
  void trustSender(TrustedSenderRecord sender) {
    _tx(() {
      _exec('DELETE FROM trusted_senders WHERE email = ?1', [sender.email]);
      _exec(
        'INSERT OR REPLACE INTO trusted_senders (account_id, email, '
        'trust_type, created_at) VALUES (?1, ?2, ?3, ?4)',
        [sender.accountId, sender.email, sender.trustType, sender.createdAt],
      );
    });
  }

  /// The strongest trust level for an address ('all' wins over
  /// 'images' when legacy per-mailbox rows disagree), or null.
  String? trustedSenderType(String email) {
    final rows = _db.select(
      "SELECT trust_type FROM trusted_senders WHERE email = ?1 "
      "ORDER BY CASE trust_type WHEN 'all' THEN 0 ELSE 1 END LIMIT 1",
      [email],
    );
    return rows.isEmpty ? null : rows.first['trust_type'] as String;
  }

  List<TrustedSenderRecord> listTrustedSenders() {
    final rows = _db.select(
      'SELECT account_id, email, trust_type, created_at '
      'FROM trusted_senders ORDER BY email',
    );
    return [
      for (final row in rows)
        TrustedSenderRecord(
          accountId: row['account_id'] as String,
          email: row['email'] as String,
          trustType: row['trust_type'] as String,
          createdAt: row['created_at'] as int,
        ),
    ];
  }

  void removeTrustedSender(String email) {
    _exec('DELETE FROM trusted_senders WHERE email = ?1', [email]);
  }

  /// The account fields the write paths need, or null.
  AccountRecord? getAccountRecord(String accountId) {
    final rows = _db.select(
      'SELECT id, email, display_name, provider, provider_display_name '
      'FROM accounts WHERE id = ?1',
      [accountId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return AccountRecord(
      id: row['id'] as String,
      email: row['email'] as String,
      displayName: row['display_name'] as String? ?? '',
      provider: row['provider'] as String,
      providerDisplayName: row['provider_display_name'] as String?,
    );
  }

  /// hard_delete_messages: permanently delete messages, their folder
  /// links and (via ON DELETE CASCADE) attachment rows, queueing a
  /// search 'remove' per message.
  void hardDeleteMessages(List<String> ids) {
    if (ids.isEmpty) return;
    _tx(() {
      for (var start = 0; start < ids.length; start += 100) {
        final chunk = ids.sublist(
          start,
          start + 100 > ids.length ? ids.length : start + 100,
        );
        final placeholders = [
          for (var i = 0; i < chunk.length; i++) '?${i + 1}',
        ].join(',');
        _exec(
          'DELETE FROM message_folders WHERE message_id IN ($placeholders)',
          chunk,
        );
        _exec('DELETE FROM messages WHERE id IN ($placeholders)', chunk);
        for (final id in chunk) {
          _queueSearchPending(id, 'remove');
        }
      }
    });
  }

  /// link_local_draft_to_remote: stamp the remote draft id onto the
  /// retained local copy.
  void linkLocalDraftToRemote(
    String accountId,
    String localId,
    String remoteId,
  ) {
    if (remoteId.isEmpty) {
      throw StateError('Missing remote draft identity');
    }
    _exec(
      'UPDATE messages SET remote_id = ?1, updated_at = ?2 WHERE id = ?3 '
      'AND account_id = ?4 AND is_draft = 1 AND is_deleted = 0',
      [remoteId, nowSeconds(), localId, accountId],
    );
    final changed = _db.select('SELECT changes() AS c').first['c'] as int;
    if (changed != 1) {
      throw StateError('The local draft is no longer available');
    }
  }

  /// get_unread_counts_by_account (messages.rs): unread totals per
  /// account under UNREAD_MAIL_PREDICATE (deleted mail and mail in
  /// trash/spam/drafts folders do not count).
  Map<String, int> getUnreadCountsByAccount() {
    final rows = _db.select(
      'SELECT m.account_id AS account_id, COUNT(*) AS c FROM messages m '
      'WHERE $platformBadgeUnreadWhere '
      'GROUP BY m.account_id',
    );
    return {
      for (final row in rows) row['account_id'] as String: row['c'] as int,
    };
  }

  /// insert_account (accounts.rs): the plain account row insert,
  /// with the label normalized on the way in.
  void insertFullAccount(FullAccountRecord account) {
    _exec(
      'INSERT INTO accounts (id, email, display_name, color, provider, '
      'created_at, updated_at, account_label, provider_display_name) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)',
      [
        account.id,
        account.email,
        account.displayName,
        account.color,
        account.provider,
        account.createdAt,
        account.updatedAt,
        normalizeAccountLabel(account.accountLabel),
        account.providerDisplayName,
      ],
    );
  }

  static FullAccountRecord _rowToFullAccount(Row row) => FullAccountRecord(
    id: row['id'] as String,
    email: row['email'] as String,
    displayName: row['display_name'] as String,
    color: row['color'] as String?,
    provider: row['provider'] as String,
    createdAt: row['created_at'] as int,
    updatedAt: row['updated_at'] as int,
    accountLabel: row['account_label'] as String?,
    providerDisplayName: row['provider_display_name'] as String?,
  );

  static const _fullAccountColumns =
      'id, email, display_name, color, provider, created_at, updated_at, '
      'account_label, provider_display_name';

  /// get_account (accounts.rs): the full account row.
  FullAccountRecord? getFullAccount(String id) {
    final rows = _db.select(
      'SELECT $_fullAccountColumns FROM accounts WHERE id = ?1',
      [id],
    );
    return rows.isEmpty ? null : _rowToFullAccount(rows.first);
  }

  /// list_accounts: creation order.
  List<FullAccountRecord> listFullAccounts() {
    final rows = _db.select(
      'SELECT $_fullAccountColumns FROM accounts ORDER BY created_at ASC',
    );
    return [for (final row in rows) _rowToFullAccount(row)];
  }

  /// Only a unique, empty placeholder from settings restore can be claimed
  /// by the normal add/sign-in flow. Never merge by address alone.
  FullAccountRecord? reconnectablePlaceholder(String provider, String email) {
    final matches = _db.select('SELECT id FROM accounts WHERE provider = ? AND email = ?', [provider, email]);
    if (matches.length != 1) return null;
    final id = matches.single['id'] as String;
    final eligible = _db.select(
      "SELECT 1 FROM accounts WHERE id = ? AND auth_data IS NULL AND oauth_subject IS NULL "
      "AND CASE WHEN json_valid(sync_state) THEN "
      "json_extract(sync_state, '\$.restored_from_backup_at') IS NOT NULL AND "
      "json_extract(sync_state, '\$.needs_reauth') IS 1 AND json_extract(sync_state, '\$.restore_is_partial') IS 1 "
      "AND COALESCE(json_extract(sync_state, '\$.last_sync_cursor'), '') = '' ELSE 0 END "
      "AND NOT EXISTS(SELECT 1 FROM folders WHERE account_id = accounts.id) "
      "AND NOT EXISTS(SELECT 1 FROM messages WHERE account_id = accounts.id) "
      "AND NOT EXISTS(SELECT 1 FROM pending_mail_ops WHERE account_id = accounts.id) "
      "AND NOT EXISTS(SELECT 1 FROM folder_sync_state WHERE account_id = accounts.id) "
      "AND NOT EXISTS(SELECT 1 FROM trusted_senders WHERE account_id = accounts.id)", [id]);
    return eligible.isEmpty ? null : getFullAccount(id);
  }

  void markRestoredFirstSyncComplete(String id) {
    _exec(
      "UPDATE accounts SET sync_state = json_set(sync_state, '\$.restore_first_sync_done', 1) "
      "WHERE id = ? AND auth_data IS NOT NULL AND CASE WHEN json_valid(sync_state) THEN "
      "json_extract(sync_state, '\$.restored_from_backup_at') IS NOT NULL AND "
      "json_extract(sync_state, '\$.restore_first_sync_done') IS NOT 1 ELSE 0 END", [id]);
  }

  /// Explicit reauthorization: selected row, verified address and stable
  /// subject must still match inside the same transaction as the token swap.
  void reconnectVerifiedOAuth(FullAccountRecord selected, OAuthIdentityRecord identity, List<int> encrypted) {
    _tx(() {
      final row = getFullAccount(selected.id);
      if (row == null || row.provider != selected.provider || row.email != selected.email) {
        throw MailValidationError('The selected mailbox changed');
      }
      _applyVerifiedOAuthIdentity(row.id, selected.email, identity, false);
      final state = _syncState(row.id) ?? <String,dynamic>{};
      state.remove('needs_reauth');
      state.remove('restore_is_partial');
      _exec('UPDATE accounts SET auth_data = ?, sync_state = ?, updated_at = ? WHERE id = ?',
        [encrypted, jsonEncode(state), nowSeconds(), row.id]);
    });
  }

  /// insert_account_with_auth_data: account row, optional verified
  /// identity binding, credentials and sync state in one
  /// transaction.
  void insertAccountWithAuthData(
    FullAccountRecord account,
    List<int> encrypted,
    String syncStateJson, {
    OAuthIdentityRecord? identity,
    bool reconnectPlaceholder = false,
  }) {
    _tx(() {
      var state = syncStateJson;
      if (reconnectPlaceholder) {
        // Recheck after async credential encryption, inside the write transaction.
        if (reconnectablePlaceholder(account.provider, account.email)?.id != account.id) {
          throw MailValidationError('Restored mailbox changed. Refresh and try again.');
        }
        final existing = _syncState(account.id)!;
        existing.remove('needs_reauth');
        existing.remove('restore_is_partial');
        existing.addAll(jsonDecode(syncStateJson) as Map<String, dynamic>);
        state = jsonEncode(existing);
      } else {
        insertFullAccount(account);
      }
      if (identity != null) {
        _applyVerifiedOAuthIdentity(account.id, account.email, identity, false);
      }
      _exec(
        'UPDATE accounts SET auth_data = ?1, sync_state = ?2, updated_at = ?3 '
        'WHERE id = ?4',
        [encrypted, state, nowSeconds(), account.id],
      );
    });
  }

  /// compare_exchange_account_color: update only when the current
  /// email and color still match the caller's snapshot (SQL
  /// `color IS ?` compares NULLs the way Rust relies on).
  bool compareExchangeAccountColor(
    String id,
    String expectedEmail,
    String? expectedColor,
    String color,
  ) {
    _exec(
      'UPDATE accounts SET color = ?1, updated_at = ?2 '
      'WHERE id = ?3 AND email = ?4 AND color IS ?5',
      [color, nowSeconds(), id, expectedEmail, expectedColor],
    );
    final changed = _db.select('SELECT changes() AS c').first['c'] as int;
    return changed == 1;
  }

  void _updateAccountFields(
    String id,
    String email,
    String displayName,
    String? color, {
    required bool labelProvided,
    String? label,
  }) {
    final rows = _db.select(
      'SELECT email, provider FROM accounts WHERE id = ?1',
      [id],
    );
    if (rows.isEmpty) throw StateError('Account not found: $id');
    final oldEmail = rows.first['email'] as String;
    final provider = rows.first['provider'] as String;
    if ((provider == 'gmail' || provider == 'outlook') &&
        oldEmail.toLowerCase() != email.trim().toLowerCase()) {
      throw MailValidationError(
        'OAuth mailbox addresses must be changed through mailbox verification',
      );
    }
    final normalized = labelProvided ? normalizeAccountLabel(label) : null;
    _exec(
      'UPDATE accounts SET email = ?1, display_name = ?2, color = ?3, '
      'updated_at = ?4, account_label = CASE WHEN ?6 THEN ?7 ELSE account_label END '
      'WHERE id = ?5',
      [
        email.trim(),
        displayName,
        color,
        nowSeconds(),
        id,
        labelProvided ? 1 : 0,
        normalized,
      ],
    );
  }

  /// update_account_details: metadata edit where the label is
  /// always rewritten (trimmed; blank clears it).
  void updateAccountDetails(
    String id,
    String email,
    String displayName,
    String? color,
    String? label,
  ) {
    _updateAccountFields(
      id,
      email,
      displayName,
      color,
      labelProvided: true,
      label: label,
    );
  }

  /// update_account_details_with_auth_data: details and encrypted
  /// credentials commit together or not at all.
  void updateAccountDetailsWithAuthData(
    String id,
    String email,
    String displayName,
    String? color,
    String? label,
    List<int> encrypted,
  ) {
    _tx(() {
      _updateAccountFields(
        id,
        email,
        displayName,
        color,
        labelProvided: true,
        label: label,
      );
      _exec('UPDATE accounts SET auth_data = ?1 WHERE id = ?2', [
        encrypted,
        id,
      ]);
    });
  }

  void _applyVerifiedOAuthIdentity(
    String id,
    String expectedEmail,
    OAuthIdentityRecord identity,
    bool allowAddressChange,
  ) {
    if (identity.subject.trim().isEmpty || identity.email.trim().isEmpty) {
      throw MailValidationError('Mailbox identity is incomplete');
    }
    final rows = _db.select(
      'SELECT email, provider, oauth_subject FROM accounts WHERE id = ?1',
      [id],
    );
    if (rows.isEmpty) throw StateError('Account not found: $id');
    final email = rows.first['email'] as String;
    final provider = rows.first['provider'] as String;
    final subject = rows.first['oauth_subject'] as String?;
    if ((provider != 'gmail' && provider != 'outlook') ||
        email != expectedEmail) {
      throw MailValidationError(
        'Account changed during mailbox verification. Refresh and try again.',
      );
    }
    if (subject != null && subject != identity.subject) {
      throw MailValidationError(
        'The authorization belongs to a different mailbox identity. Reconnect the original account.',
      );
    }
    final addressChanged = email.toLowerCase() != identity.email.toLowerCase();
    if (addressChanged && !allowAddressChange) {
      throw MailValidationError(
        'The saved address differs from the authorized mailbox. Verify the mailbox in account settings before sending.',
      );
    }
    if (addressChanged) {
      final dup = _db.select(
        'SELECT EXISTS(SELECT 1 FROM accounts WHERE id != ?1 AND provider = ?2 '
        'AND lower(email) = lower(?3)) AS d',
        [id, provider, identity.email],
      );
      if ((dup.first['d'] as int) == 1) {
        throw MailValidationError(
          'This mailbox is already present in another account. No accounts were merged.',
        );
      }
    }
    _exec(
      'UPDATE accounts SET email = ?1, oauth_subject = ?2, '
      'provider_display_name = ?3, updated_at = ?4 WHERE id = ?5',
      [
        identity.email,
        identity.subject,
        identity.displayName,
        nowSeconds(),
        id,
      ],
    );
  }

  /// apply_verified_oauth_identity (accounts.rs).
  void applyVerifiedOAuthIdentity(
    String id,
    String expectedEmail,
    OAuthIdentityRecord identity,
    bool allowAddressChange,
  ) {
    _applyVerifiedOAuthIdentity(
      id,
      expectedEmail,
      identity,
      allowAddressChange,
    );
  }

  /// delete_account_with_message_ids_and_secure_data: returns the
  /// deleted messages' ids (attachment-directory keys) only after
  /// the deletion commits. The optional secure write is committed
  /// with the removal and guarded by an expected-value check.
  List<String> deleteAccountWithMessageIds(
    String id, {
    AccountDeletionSecureWrite? secureWrite,
  }) {
    late List<String> messageIds;
    _tx(() {
      final rows = _db.select('SELECT id FROM messages WHERE account_id = ?1', [
        id,
      ]);
      messageIds = [for (final row in rows) row['id'] as String];
      _exec('DELETE FROM pending_mail_ops WHERE account_id = ?1', [id]);
      _exec(
        'DELETE FROM search_pending WHERE message_id IN '
        '(SELECT id FROM messages WHERE account_id = ?1)',
        [id],
      );
      _exec('DELETE FROM accounts WHERE id = ?1', [id]);
      final update = secureWrite;
      if (update != null) {
        final current = getSecureUserDataCiphertext(update.key);
        if (!_bytesEqual(current, update.expected)) {
          throw MailValidationError(
            'Account cleanup changed; retry account removal',
          );
        }
        _exec(
          'INSERT INTO secure_user_data (key, value, updated_at) VALUES (?1, ?2, ?3) '
          'ON CONFLICT(key) DO UPDATE SET value = excluded.value, '
          'updated_at = excluded.updated_at',
          [update.key, update.value, nowSeconds()],
        );
      }
    });
    return messageIds;
  }

  static bool _bytesEqual(List<int>? a, List<int>? b) {
    if (a == null || b == null) return a == null && b == null;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Validate the frozen account, message, folder and remote identity using
  /// metadata only. Do not materialize message bodies during mailbox sweeps.
  bool isCurrentBulkReadTarget(String accountId, String provider, UnreadMessageRef ref) =>
      _db.select(
        'SELECT 1 FROM messages m JOIN accounts a ON a.id=m.account_id '
        'JOIN message_folders mf ON mf.message_id=m.id '
        'JOIN folders f ON f.id=mf.folder_id AND f.account_id=m.account_id '
        'WHERE m.id=?1 AND m.account_id=?2 AND a.provider=?3 AND m.remote_id=?4 '
        'AND f.id=?5 AND f.remote_id=?6 AND $countableMailWhere LIMIT 1',
        [ref.messageId, accountId, provider, ref.remoteId, ref.folderId, ref.folderRemoteId],
      ).isNotEmpty;

  /// list_unread_message_refs (messages.rs): unread messages of
  /// one account under the shared unread predicate, each with its
  /// first folder by (sort_order, id).
  List<UnreadMessageRef> listUnreadMessageRefs(String accountId) {
    final rows = _db.select(
      'SELECT m.id AS id, m.remote_id AS remote_id, '
      '(SELECT f.id FROM message_folders mf '
      'JOIN folders f ON f.id = mf.folder_id '
      'WHERE mf.message_id = m.id '
      'ORDER BY f.sort_order ASC, f.id ASC LIMIT 1) AS folder_id, '
      '(SELECT f.remote_id FROM message_folders mf '
      'JOIN folders f ON f.id = mf.folder_id '
      'WHERE mf.message_id = m.id '
      'ORDER BY f.sort_order ASC, f.id ASC LIMIT 1) AS folder_remote_id '
      'FROM messages m '
      'WHERE m.account_id = ?1 AND $countableUnreadWhere '
      'ORDER BY m.date DESC, m.id ASC',
      [accountId],
    );
    return [
      for (final row in rows)
        UnreadMessageRef(
          messageId: row['id'] as String,
          remoteId: row['remote_id'] as String,
          folderId: row['folder_id'] as String?,
          folderRemoteId: row['folder_remote_id'] as String?,
        ),
    ];
  }

  /// list_local_drafts: the account's drafts, newest edit first.
  List<MailMessage> listLocalDrafts(String accountId) {
    final rows = _db.select(
      'SELECT $_columns FROM messages WHERE account_id = ?1 '
      'AND is_draft = 1 AND is_deleted = 0 ORDER BY updated_at DESC, id',
      [accountId],
    );
    return [for (final row in rows) _rowToMessage(row)];
  }

  FolderRecord? findFolderByName(String accountId, String name) {
    for (final folder in listFoldersFull(accountId)) {
      if (folder.name == name) return folder;
    }
    return null;
  }

  /// prepare_outgoing_send: insert the placeholder message, its
  /// folder links and attachment records, and the send op (already
  /// in_progress) in one transaction.
  String prepareOutgoingSend(
    MailMessage msg,
    List<String> folderIds,
    List<MailAttachmentRecord> attachments,
    String payloadJson,
  ) {
    final opId = newId();
    _tx(() {
      _upsertMessage(msg);
      for (final folderId in folderIds) {
        _exec(
          'INSERT INTO message_folders (message_id, folder_id) VALUES (?1, ?2)',
          [msg.id, folderId],
        );
      }
      for (final attachment in attachments) {
        _exec(
          'INSERT INTO attachments (id, message_id, filename, mime_type, '
          'size, local_path, content_id, is_inline) '
          'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)',
          [
            attachment.id,
            msg.id,
            attachment.filename,
            attachment.mimeType,
            attachment.size,
            attachment.localPath,
            attachment.contentId,
            attachment.isInline ? 1 : 0,
          ],
        );
      }
      final now = nowSeconds();
      _exec(
        'INSERT INTO pending_mail_ops (id, account_id, message_id, '
        'op_type, payload_json, status, attempts, last_error, created_at, '
        'updated_at, next_retry_at) '
        "VALUES (?1, ?2, ?3, 'send', ?4, 'in_progress', 0, NULL, ?5, ?5, NULL)",
        [opId, msg.accountId, msg.id, payloadJson, now],
      );
    });
    return opId;
  }

  int _sendOpCount(String opId, String messageId) {
    final rows = _db.select(
      'SELECT COUNT(*) AS c FROM pending_mail_ops WHERE id = ?1 '
      "AND message_id = ?2 AND op_type = 'send'",
      [opId, messageId],
    );
    return rows.first['c'] as int;
  }

  /// complete_outgoing_send: with a sent folder, move the placeholder
  /// there and mark the op done; without one, the provider owns the
  /// real Sent copy, so delete the op and the placeholder.
  void completeOutgoingSend(
    String messageId,
    String opId,
    String? sentFolderId,
  ) {
    _tx(() {
      if (_sendOpCount(opId, messageId) != 1) {
        throw StateError('Prepared send operation not found: $opId');
      }
      if (sentFolderId != null) {
        _exec('DELETE FROM message_folders WHERE message_id = ?1', [messageId]);
        _exec(
          'INSERT INTO message_folders (message_id, folder_id) VALUES (?1, ?2)',
          [messageId, sentFolderId],
        );
        _exec(
          "UPDATE pending_mail_ops SET status = 'done', updated_at = ?1, "
          'next_retry_at = NULL WHERE id = ?2 AND message_id = ?3 '
          "AND op_type = 'send'",
          [nowSeconds(), opId, messageId],
        );
      } else {
        _exec(
          'DELETE FROM pending_mail_ops WHERE id = ?1 AND message_id = ?2 '
          "AND op_type = 'send'",
          [opId, messageId],
        );
        _exec('DELETE FROM message_folders WHERE message_id = ?1', [messageId]);
        _exec('DELETE FROM messages WHERE id = ?1', [messageId]);
      }
    });
  }

  /// discard_prepared_outgoing_send: remove the op and the
  /// placeholder after a definite send failure.
  void discardPreparedOutgoingSend(String messageId, String opId) {
    _tx(() {
      _exec(
        'DELETE FROM pending_mail_ops WHERE id = ?1 AND message_id = ?2 '
        "AND op_type = 'send'",
        [opId, messageId],
      );
      _exec('DELETE FROM message_folders WHERE message_id = ?1', [messageId]);
      _exec('DELETE FROM messages WHERE id = ?1', [messageId]);
    });
  }

  void setSyncCursor(String accountId, String cursor) {
    updateSyncState(accountId, (s) => s['last_sync_cursor'] = cursor);
  }

  String? getFolderSyncState(String accountId, String folderId) {
    final rows = _db.select(
      'SELECT state FROM folder_sync_state WHERE account_id = ?1 '
      'AND folder_id = ?2',
      [accountId, folderId],
    );
    if (rows.isEmpty) return null;
    return rows.first['state'] as String;
  }

  void setFolderSyncState(String accountId, String folderId, String state) {
    _exec(
      'INSERT INTO folder_sync_state (account_id, folder_id, state, '
      'updated_at) VALUES (?1, ?2, ?3, ?4) '
      'ON CONFLICT(account_id, folder_id) DO UPDATE SET '
      'state = excluded.state, updated_at = excluded.updated_at',
      [accountId, folderId, state, nowSeconds()],
    );
  }

  // --- IMAP sync support (sync_failures.rs, messages.rs helpers) ---

  /// selected_imap_folder_remote_ids from the account sync state, or
  /// null when the account has no explicit folder selection.
  List<String>? getSelectedImapFolderRemoteIds(String accountId) {
    final state = _syncState(accountId);
    final raw = state?['selected_imap_folder_remote_ids'];
    if (raw is List) {
      return [
        for (final e in raw)
          if (e is String) e,
      ];
    }
    return null;
  }

  void upsertSyncFailure(
    String accountId,
    String folderId,
    String remoteId,
    String provider,
    String reason,
  ) {
    _exec(
      'INSERT INTO sync_failures (account_id, folder_id, remote_id, '
      'provider, reason, attempts, updated_at) '
      'VALUES (?1, ?2, ?3, ?4, ?5, 1, ?6) '
      'ON CONFLICT(account_id, folder_id, remote_id) DO UPDATE SET '
      'provider = excluded.provider, reason = excluded.reason, '
      'attempts = sync_failures.attempts + 1, '
      'updated_at = excluded.updated_at',
      [accountId, folderId, remoteId, provider, reason, nowSeconds()],
    );
  }

  SyncFailureRecord? getSyncFailure(
    String accountId,
    String folderId,
    String remoteId,
  ) {
    final rows = _db.select(
      'SELECT account_id, folder_id, remote_id, provider, reason, '
      'attempts, updated_at FROM sync_failures WHERE account_id = ?1 '
      'AND folder_id = ?2 AND remote_id = ?3',
      [accountId, folderId, remoteId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return SyncFailureRecord(
      accountId: row['account_id'] as String,
      folderId: row['folder_id'] as String,
      remoteId: row['remote_id'] as String,
      provider: row['provider'] as String,
      reason: row['reason'] as String,
      attempts: row['attempts'] as int,
      updatedAt: row['updated_at'] as int,
    );
  }

  bool hasSyncFailuresForFolder(String accountId, String folderId) {
    final rows = _db.select(
      'SELECT COUNT(*) AS n FROM sync_failures WHERE account_id = ?1 '
      'AND folder_id = ?2',
      [accountId, folderId],
    );
    return (rows.first['n'] as int) > 0;
  }

  void clearSyncFailure(String accountId, String folderId, String remoteId) {
    _exec(
      'DELETE FROM sync_failures WHERE account_id = ?1 AND folder_id = ?2 '
      'AND remote_id = ?3',
      [accountId, folderId, remoteId],
    );
  }

  /// get_existing_remote_ids_in_folder: which of [remoteIds] are stored
  /// (non-deleted) and linked to [folderId].
  Set<String> getExistingRemoteIdsInFolder(
    String accountId,
    String folderId,
    List<String> remoteIds,
  ) {
    final found = <String>{};
    const chunkSize = 500;
    for (var i = 0; i < remoteIds.length; i += chunkSize) {
      final chunk = remoteIds.sublist(
        i,
        i + chunkSize > remoteIds.length ? remoteIds.length : i + chunkSize,
      );
      if (chunk.isEmpty) continue;
      final placeholders = List.filled(chunk.length, '?').join(', ');
      final rows = _db.select(
        'SELECT DISTINCT m.remote_id FROM messages m '
        'JOIN message_folders mf ON m.id = mf.message_id '
        'WHERE m.account_id = ? AND mf.folder_id = ? '
        'AND m.remote_id IN ($placeholders) AND m.is_deleted = 0',
        [accountId, folderId, ...chunk],
      );
      for (final row in rows) {
        found.add(row['remote_id'] as String);
      }
    }
    return found;
  }

  /// get_max_remote_id: maximum numeric remote_id in the folder.
  String? getMaxRemoteId(String accountId, String folderId) {
    final rows = _db.select(
      'SELECT MAX(CAST(m.remote_id AS INTEGER)) AS max_uid FROM messages m '
      'JOIN message_folders mf ON m.id = mf.message_id '
      'WHERE m.account_id = ?1 AND mf.folder_id = ?2 AND m.is_deleted = 0',
      [accountId, folderId],
    );
    final value = rows.first['max_uid'];
    if (value == null) return null;
    return (value as int).toString();
  }

  /// list_remote_ids_by_folder.
  List<FolderRemoteMessageState> listRemoteIdsByFolder(
    String accountId,
    String folderId,
  ) {
    final rows = _db.select(
      'SELECT m.id, m.remote_id, m.is_read, m.is_starred, m.updated_at '
      'FROM messages m JOIN message_folders mf ON m.id = mf.message_id '
      'WHERE m.account_id = ?1 AND mf.folder_id = ?2 AND m.is_deleted = 0',
      [accountId, folderId],
    );
    return [
      for (final row in rows)
        FolderRemoteMessageState(
          id: row['id'] as String,
          remoteId: row['remote_id'] as String,
          isRead: row['is_read'] == 1,
          isStarred: row['is_starred'] == 1,
          updatedAt: row['updated_at'] as int,
        ),
    ];
  }

  /// bulk_update_flags: one transaction, one timestamp for all rows.
  void bulkUpdateFlags(
    List<({String id, bool? isRead, bool? isStarred})> changes,
  ) {
    if (changes.isEmpty) return;
    final now = nowSeconds();
    _tx(() {
      for (final change in changes) {
        final sets = <String>[];
        final values = <Object?>[];
        if (change.isRead != null) {
          values.add(change.isRead! ? 1 : 0);
          sets.add('is_read = ?${values.length}');
        }
        if (change.isStarred != null) {
          values.add(change.isStarred! ? 1 : 0);
          sets.add('is_starred = ?${values.length}');
        }
        if (sets.isEmpty) continue;
        values.add(now);
        sets.add('updated_at = ?${values.length}');
        values.add(change.id);
        _exec(
          'UPDATE messages SET ${sets.join(', ')} WHERE id = ?${values.length}',
          values,
        );
      }
    });
  }

  /// bulk_soft_delete.
  void bulkSoftDelete(List<String> messageIds) {
    if (messageIds.isEmpty) return;
    final now = nowSeconds();
    const chunkSize = 500;
    for (var i = 0; i < messageIds.length; i += chunkSize) {
      final chunk = messageIds.sublist(
        i,
        i + chunkSize > messageIds.length ? messageIds.length : i + chunkSize,
      );
      final placeholders = List.filled(chunk.length, '?').join(', ');
      _exec(
        'UPDATE messages SET is_deleted = 1, deleted_at = ?, updated_at = ? '
        'WHERE id IN ($placeholders)',
        [now, now, ...chunk],
      );
    }
  }

  /// reconcile_imap_folder_uidvalidity: atomically replace one IMAP
  /// mailbox generation after a UIDVALIDITY change. A unique, non-empty
  /// Message-ID lets an unchanged single-mailbox message reuse its
  /// local ID, preserving user-owned relations; missing or ambiguous
  /// Message-IDs never inherit local state. Search recovery work and
  /// obsolete attachment discovery are committed with the data.
  ImapFolderReconcileResult reconcileImapFolderUidvalidity(
    String accountId,
    String folderId,
    List<ImapFolderSnapshotMessage> fresh,
  ) {
    late ImapFolderReconcileResult result;
    _tx(() {
      final cols = _columns.split(', ').map((c) => 'm.$c').join(', ');
      final oldRows = _db.select(
        'SELECT $cols FROM messages m '
        'JOIN message_folders mf ON m.id = mf.message_id '
        'WHERE m.account_id = ?1 AND mf.folder_id = ?2 '
        "AND m.remote_id != '' AND m.remote_id NOT GLOB '*[^0-9]*'",
        [accountId, folderId],
      );
      final oldMessages = [for (final row in oldRows) _rowToMessage(row)];
      final pathRows = _db.select(
        'SELECT DISTINCT a.local_path AS p FROM attachments a '
        'JOIN messages m ON m.id = a.message_id '
        'JOIN message_folders mf ON mf.message_id = m.id '
        'WHERE m.account_id = ?1 AND mf.folder_id = ?2 '
        "AND m.remote_id != '' AND m.remote_id NOT GLOB '*[^0-9]*' "
        'AND a.local_path IS NOT NULL',
        [accountId, folderId],
      );
      final oldAttachmentPaths = [
        for (final row in pathRows) row['p'] as String,
      ];

      final oldHeaderCounts = <String, int>{};
      final oldByHeader = <String, MailMessage>{};
      for (final message in oldMessages) {
        final header = message.messageIdHeader;
        if (header != null && header.isNotEmpty) {
          oldHeaderCounts[header] = (oldHeaderCounts[header] ?? 0) + 1;
          oldByHeader[header] = message;
        }
      }
      final freshHeaderCounts = <String, int>{};
      for (final entry in fresh) {
        final header = entry.message.messageIdHeader;
        if (header != null && header.isNotEmpty) {
          freshHeaderCounts[header] = (freshHeaderCounts[header] ?? 0) + 1;
        }
      }

      final matchedOldIds = <String>{};
      final working =
          <({MailMessage message, List<MailAttachmentRecord> attachments})>[];
      for (final entry in fresh) {
        var message = entry.message;
        var attachments = entry.attachments;
        final header = message.messageIdHeader;
        if (header != null &&
            header.isNotEmpty &&
            oldHeaderCounts[header] == 1 &&
            freshHeaderCounts[header] == 1) {
          final old = oldByHeader[header];
          if (old != null) {
            final countRows = _db.select(
              'SELECT COUNT(*) AS n FROM message_folders WHERE message_id = ?',
              [old.id],
            );
            if (countRows.first['n'] == 1) {
              matchedOldIds.add(old.id);
              message = MailMessage(
                id: old.id,
                accountId: message.accountId,
                remoteId: message.remoteId,
                messageIdHeader: message.messageIdHeader,
                inReplyTo: message.inReplyTo,
                referencesHeader: message.referencesHeader,
                threadId: message.threadId,
                subject: message.subject,
                snippet: message.snippet,
                fromAddress: message.fromAddress,
                fromName: message.fromName,
                toList: message.toList,
                ccList: message.ccList,
                bccList: message.bccList,
                bodyText: message.bodyText,
                bodyHtmlRaw: message.bodyHtmlRaw,
                hasAttachments: message.hasAttachments,
                isRead: old.isRead,
                isStarred: old.isStarred,
                isDraft: message.isDraft,
                date: message.date,
                remoteVersion: message.remoteVersion,
                isDeleted: message.isDeleted,
                deletedAt: message.deletedAt,
                createdAt: old.createdAt,
                updatedAt: message.updatedAt,
              );
              attachments = [
                for (final a in attachments)
                  MailAttachmentRecord(
                    id: a.id,
                    messageId: old.id,
                    filename: a.filename,
                    mimeType: a.mimeType,
                    size: a.size,
                    localPath: a.localPath,
                    contentId: a.contentId,
                    isInline: a.isInline,
                  ),
              ];
            }
          }
        }
        working.add((message: message, attachments: attachments));
      }

      final now = nowSeconds();
      final indexedMessageIds = <String>[];
      final removedMessages = <MailMessage>[];
      // Release the old mailbox-scoped UID namespace before applying
      // any updates; this also handles valid UID swaps without tripping
      // the same-folder uniqueness trigger.
      for (final old in oldMessages) {
        _exec(
          'DELETE FROM message_folders WHERE message_id = ?1 AND folder_id = ?2',
          [old.id, folderId],
        );
      }
      for (final old in oldMessages) {
        if (matchedOldIds.contains(old.id)) continue;
        final countRows = _db.select(
          'SELECT COUNT(*) AS n FROM message_folders WHERE message_id = ?',
          [old.id],
        );
        if ((countRows.first['n'] as int) > 0) {
          indexedMessageIds.add(old.id);
          _exec(
            "INSERT OR REPLACE INTO search_pending (message_id, operation, "
            "created_at) VALUES (?1, 'index', ?2)",
            [old.id, now],
          );
        } else {
          _exec('DELETE FROM pending_mail_ops WHERE message_id = ?1', [old.id]);
          _exec('DELETE FROM messages WHERE id = ?1', [old.id]);
          removedMessages.add(old);
          _exec(
            "INSERT OR REPLACE INTO search_pending (message_id, operation, "
            "created_at) VALUES (?1, 'remove', ?2)",
            [old.id, now],
          );
        }
      }
      for (final entry in working) {
        _upsertMessage(entry.message);
        _exec(
          'INSERT OR IGNORE INTO message_folders (message_id, folder_id) '
          'VALUES (?1, ?2)',
          [entry.message.id, folderId],
        );
        _exec('DELETE FROM attachments WHERE message_id = ?1', [
          entry.message.id,
        ]);
        for (final a in entry.attachments) {
          _exec(
            'INSERT INTO attachments (id, message_id, filename, mime_type, '
            'size, local_path, content_id, is_inline) '
            'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)',
            [
              a.id,
              entry.message.id,
              a.filename,
              a.mimeType,
              a.size,
              a.localPath,
              a.contentId,
              a.isInline ? 1 : 0,
            ],
          );
        }
        indexedMessageIds.add(entry.message.id);
        _exec(
          "INSERT OR REPLACE INTO search_pending (message_id, operation, "
          "created_at) VALUES (?1, 'index', ?2)",
          [entry.message.id, now],
        );
      }
      _exec(
        'DELETE FROM sync_failures WHERE account_id = ?1 AND folder_id = ?2',
        [accountId, folderId],
      );

      final unreferencedPaths = <String>[];
      for (final path in oldAttachmentPaths) {
        if (!isAttachmentLocalPathReferenced(path)) {
          unreferencedPaths.add(path);
        }
      }
      result = ImapFolderReconcileResult(
        indexedMessageIds: indexedMessageIds,
        removedMessages: removedMessages,
        unreferencedAttachmentPaths: unreferencedPaths,
      );
    });
    return result;
  }

  /// apply_imap_folder_selection (pebble-store folders.rs): in
  /// one transaction, persist the selected remote ids, upsert
  /// the selected folders, delete unselected non-local folders
  /// and any messages left folderless (queueing their search
  /// markers), and stamp the sync state.
  ImapFolderSelectionChange applyImapFolderSelection(
    String accountId,
    List<FolderRecord> remoteFolders,
    List<String> selectedRemoteIds,
  ) {
    if (remoteFolders.any((folder) => folder.accountId != accountId)) {
      throw MailValidationError(
        'IMAP folder selection contains a folder for another account',
      );
    }
    final selectedOrdered = <String>[];
    final seen = <String>{};
    for (final remoteId in selectedRemoteIds) {
      if (seen.add(remoteId)) selectedOrdered.add(remoteId);
    }
    final selected = selectedOrdered.toSet();
    late ImapFolderSelectionChange result;
    _tx(() {
      final accountRows = _db.select(
        'SELECT sync_state FROM accounts WHERE id = ?',
        [accountId],
      );
      if (accountRows.isEmpty) {
        throw StateError('Account not found: $accountId');
      }
      final syncState = getSyncStateRaw(accountId) ?? <String, dynamic>{};
      syncState['selected_imap_folder_remote_ids'] = selectedOrdered;
      for (final folder in remoteFolders) {
        if (!selected.contains(folder.remoteId)) continue;
        final existing = _db.select(
          'SELECT id FROM folders WHERE account_id = ? AND remote_id = ?',
          [accountId, folder.remoteId],
        );
        if (existing.isNotEmpty) {
          _exec(
            'UPDATE folders SET name = ?1, folder_type = ?2, role = ?3, '
            'parent_id = ?4, color = ?5, is_system = ?6, sort_order = ?7 '
            'WHERE id = ?8',
            [
              folder.name,
              folder.folderType,
              folder.role,
              folder.parentId,
              folder.color,
              folder.isSystem ? 1 : 0,
              folder.sortOrder,
              existing.first['id'],
            ],
          );
        } else {
          _exec(
            'INSERT INTO folders (id, account_id, remote_id, name, '
            'folder_type, role, parent_id, color, is_system, sort_order) '
            'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)',
            [
              folder.id,
              accountId,
              folder.remoteId,
              folder.name,
              folder.folderType,
              folder.role,
              folder.parentId,
              folder.color,
              folder.isSystem ? 1 : 0,
              folder.sortOrder,
            ],
          );
        }
      }
      final storedRows = _db.select(
        'SELECT id, remote_id FROM folders WHERE account_id = ?',
        [accountId],
      );
      final removedFolderIds = <String>[
        for (final row in storedRows)
          if (!(row['remote_id'] as String).startsWith('__local_') &&
              !selected.contains(row['remote_id']))
            row['id'] as String,
      ];
      final affected = <String>{};
      for (final folderId in removedFolderIds) {
        final links = _db.select(
          'SELECT message_id FROM message_folders WHERE folder_id = ?',
          [folderId],
        );
        for (final row in links) {
          affected.add(row['message_id'] as String);
        }
        _exec('DELETE FROM message_folders WHERE folder_id = ?', [folderId]);
        _exec('DELETE FROM folders WHERE id = ?', [folderId]);
      }
      final affectedSorted = affected.toList()..sort();
      final deleted = <String>[];
      for (final messageId in affectedSorted) {
        final countRows = _db.select(
          'SELECT COUNT(*) AS n FROM message_folders WHERE message_id = ?',
          [messageId],
        );
        final remaining = countRows.first['n'] as int;
        if (remaining == 0) {
          _exec('DELETE FROM messages WHERE id = ?', [messageId]);
          deleted.add(messageId);
        }
        _queueSearchPending(messageId, remaining == 0 ? 'delete' : 'upsert');
      }
      _exec(
        'UPDATE accounts SET sync_state = ?1, updated_at = ?2 WHERE id = ?3',
        [jsonEncode(syncState), nowSeconds(), accountId],
      );
      result = ImapFolderSelectionChange(
        affectedMessageIds: affectedSorted,
        deletedMessageIds: deleted,
      );
    });
    return result;
  }
}

/// One row of list_remote_ids_by_folder.
class FolderRemoteMessageState {
  const FolderRemoteMessageState({
    required this.id,
    required this.remoteId,
    required this.isRead,
    required this.isStarred,
    required this.updatedAt,
  });

  final String id;
  final String remoteId;
  final bool isRead;
  final bool isStarred;
  final int updatedAt;
}

/// A recorded per-message sync failure (sync_failures table).
class SyncFailureRecord {
  const SyncFailureRecord({
    required this.accountId,
    required this.folderId,
    required this.remoteId,
    required this.provider,
    required this.reason,
    required this.attempts,
    required this.updatedAt,
  });

  final String accountId;
  final String folderId;
  final String remoteId;
  final String provider;
  final String reason;
  final int attempts;
  final int updatedAt;
}

/// One entry of a UIDVALIDITY generation snapshot: the fresh message
/// plus its already-staged attachment records.
class ImapFolderSnapshotMessage {
  const ImapFolderSnapshotMessage({
    required this.message,
    required this.attachments,
  });

  final MailMessage message;
  final List<MailAttachmentRecord> attachments;
}

/// The outcome of reconcile_imap_folder_uidvalidity.
class ImapFolderReconcileResult {
  const ImapFolderReconcileResult({
    required this.indexedMessageIds,
    required this.removedMessages,
    required this.unreferencedAttachmentPaths,
  });

  final List<String> indexedMessageIds;
  final List<MailMessage> removedMessages;
  final List<String> unreferencedAttachmentPaths;
}

/// MAX_PENDING_MAIL_OP_ATTEMPTS (pending_ops.rs).
const maxPendingMailOpAttempts = 8;

/// pending_mail_retry_delay_secs: 60s doubling per attempt, capped
/// at one hour.
int pendingMailRetryDelaySecs(int attempts) {
  var exponent = attempts - 1;
  if (exponent < 0) exponent = 0;
  if (exponent > 10) exponent = 10;
  final delay = 60 * (1 << exponent);
  return delay > 3600 ? 3600 : delay;
}

enum PendingMailOpStatus { pending, inProgress, failed, done }

String pendingMailOpStatusWire(PendingMailOpStatus status) => switch (status) {
  PendingMailOpStatus.pending => 'pending',
  PendingMailOpStatus.inProgress => 'in_progress',
  PendingMailOpStatus.failed => 'failed',
  PendingMailOpStatus.done => 'done',
};

PendingMailOpStatus pendingMailOpStatusFromWire(String value) =>
    switch (value) {
      'pending' => PendingMailOpStatus.pending,
      'in_progress' => PendingMailOpStatus.inProgress,
      'failed' => PendingMailOpStatus.failed,
      'done' => PendingMailOpStatus.done,
      _ => throw StateError('Invalid pending mail op status: $value'),
    };

/// One durable pending-mail operation (pending_ops.rs PendingMailOp).
class PendingMailOp {
  const PendingMailOp({
    required this.id,
    required this.accountId,
    required this.messageId,
    required this.opType,
    required this.payloadJson,
    required this.status,
    required this.attempts,
    required this.lastError,
    required this.createdAt,
    required this.updatedAt,
    required this.nextRetryAt,
  });

  final String id;
  final String accountId;
  final String messageId;
  final String opType;
  final String payloadJson;
  final PendingMailOpStatus status;
  final int attempts;
  final String? lastError;
  final int createdAt;
  final int updatedAt;
  final int? nextRetryAt;
}

/// Aggregate counts over active (non-done) pending mail ops.
class PendingMailOpsSummary {
  const PendingMailOpsSummary({
    required this.pendingCount,
    required this.inProgressCount,
    required this.failedCount,
    required this.totalActiveCount,
    required this.lastError,
    required this.updatedAt,
  });

  final int pendingCount;
  final int inProgressCount;
  final int failedCount;
  final int totalActiveCount;
  final String? lastError;
  final int? updatedAt;
}

/// One row of the rules table; conditions/actions stay as the
/// persisted JSON strings (byte-compatible with the frontend
/// rule-json types).
class RuleRecord {
  const RuleRecord({
    required this.id,
    required this.name,
    required this.priority,
    required this.conditions,
    required this.actions,
    required this.isEnabled,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String name;
  final int priority;
  final String conditions;
  final String actions;
  final bool isEnabled;
  final int createdAt;
  final int updatedAt;
}

/// One row of the labels table.
class LabelRecord {
  const LabelRecord({
    required this.id,
    required this.name,
    required this.color,
    required this.isSystem,
    required this.ruleId,
  });

  final String id;
  final String name;
  final String color;
  final bool isSystem;
  final String? ruleId;
}

/// One row of the kanban_cards table; column is one of
/// 'todo' | 'waiting' | 'done'.
class KanbanCardRecord {
  const KanbanCardRecord({
    required this.messageId,
    required this.column,
    required this.position,
    required this.createdAt,
    required this.updatedAt,
  });

  final String messageId;
  final String column;
  final int position;
  final int createdAt;
  final int updatedAt;
}

/// One row of the snoozed_messages table.
class SnoozedMessageRecord {
  const SnoozedMessageRecord({
    required this.messageId,
    required this.snoozedAt,
    required this.unsnoozedAt,
    required this.returnTo,
  });

  final String messageId;
  final int snoozedAt;
  final int unsnoozedAt;
  final String returnTo;
}

/// One row of the trusted_senders table; trustType is 'images' |
/// 'all'.
class TrustedSenderRecord {
  const TrustedSenderRecord({
    required this.accountId,
    required this.email,
    required this.trustType,
    required this.createdAt,
  });

  final String accountId;
  final String email;
  final String trustType;
  final int createdAt;
}

/// One unread message reference (messages.rs UnreadMessageRef).
class UnreadMessageRef {
  const UnreadMessageRef({
    required this.messageId,
    required this.remoteId,
    required this.folderId,
    required this.folderRemoteId,
  });

  final String messageId;
  final String remoteId;
  final String? folderId;
  final String? folderRemoteId;
}

/// normalize_account_label (accounts.rs): control characters or
/// more than 120 characters are a validation error; blank labels
/// normalize to null, others are stored trimmed.
String? normalizeAccountLabel(String? label) {
  if (label == null) return null;
  if (label.runes.any((r) => r < 0x20 || r == 0x7f) ||
      label.runes.length > 120) {
    throw MailValidationError(
      'Account label must be at most 120 characters and contain no control characters',
    );
  }
  final trimmed = label.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// The full accounts row (pebble-core Account).
class FullAccountRecord {
  const FullAccountRecord({
    required this.id,
    required this.email,
    required this.displayName,
    required this.color,
    required this.provider,
    required this.createdAt,
    required this.updatedAt,
    required this.accountLabel,
    required this.providerDisplayName,
  });

  final String id;
  final String email;
  final String displayName;
  final String? color;

  /// 'imap' | 'pop3' | 'gmail' | 'outlook'.
  final String provider;
  final int createdAt;
  final int updatedAt;
  final String? accountLabel;
  final String? providerDisplayName;

  /// sender_identity: the OAuth provider display name wins for
  /// Outlook; a blank resolved name becomes null.
  EmailAddress senderIdentity() {
    final raw = provider == 'outlook' ? providerDisplayName : displayName;
    final name = (raw ?? '').trim();
    return EmailAddress(name: name.isEmpty ? null : name, address: email);
  }
}

/// OAuthMailboxIdentity as the store consumes it.
class OAuthIdentityRecord {
  const OAuthIdentityRecord({
    required this.subject,
    required this.email,
    required this.displayName,
  });

  final String subject;
  final String email;
  final String? displayName;
}

/// An encrypted bookkeeping write committed with an account
/// removal (accounts.rs AccountDeletionSecureWrite).
class AccountDeletionSecureWrite {
  const AccountDeletionSecureWrite({
    required this.key,
    required this.expected,
    required this.value,
  });

  final String key;
  final List<int>? expected;
  final List<int> value;
}

/// The outcome of apply_imap_folder_selection (folders.rs
/// ImapFolderSelectionChange).
class ImapFolderSelectionChange {
  const ImapFolderSelectionChange({
    required this.affectedMessageIds,
    required this.deletedMessageIds,
  });

  final List<String> affectedMessageIds;
  final List<String> deletedMessageIds;
}

/// TranslateConfig (pebble-core types.rs + translate_config
/// table).
class TranslateConfigRecord {
  const TranslateConfigRecord({
    required this.id,
    required this.providerType,
    required this.config,
    required this.isEnabled,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String providerType;
  final String config;
  final bool isEnabled;
  final int createdAt;
  final int updatedAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'provider_type': providerType,
    'config': config,
    'is_enabled': isEnabled,
    'created_at': createdAt,
    'updated_at': updatedAt,
  };

  static TranslateConfigRecord fromJson(Map<String, dynamic> json) =>
      TranslateConfigRecord(
        id: json['id'] as String,
        providerType: json['provider_type'] as String,
        config: json['config'] as String? ?? '{}',
        isEnabled: json['is_enabled'] == true,
        createdAt: (json['created_at'] as num?)?.toInt() ?? 0,
        updatedAt: (json['updated_at'] as num?)?.toInt() ?? 0,
      );
}

/// AiConfig (pebble-core types.rs): the translate config's twin
/// in its own table, under its own encryption purpose.
class AiConfigRecord {
  const AiConfigRecord({
    required this.id,
    required this.providerType,
    required this.config,
    required this.isEnabled,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String providerType;
  final String config;
  final bool isEnabled;
  final int createdAt;
  final int updatedAt;

  AiConfigRecord copyWith({String? config}) => AiConfigRecord(
    id: id,
    providerType: providerType,
    config: config ?? this.config,
    isEnabled: isEnabled,
    createdAt: createdAt,
    updatedAt: updatedAt,
  );
}

class ContactEmailRecord {
  const ContactEmailRecord({
    required this.id,
    required this.address,
    required this.label,
    required this.isPrimary,
  });

  final String id;
  final String address;
  final String label;
  final bool isPrimary;

  Map<String, dynamic> toJson() => {
    'id': id,
    'address': address,
    'label': label,
    'is_primary': isPrimary,
  };

  static ContactEmailRecord fromJson(Map<String, dynamic> json) =>
      ContactEmailRecord(
        id: json['id'] as String,
        address: json['address'] as String,
        label: json['label'] as String? ?? 'other',
        isPrimary: json['is_primary'] == true,
      );
}

class ContactRecord {
  const ContactRecord({
    required this.id,
    required this.displayName,
    required this.notes,
    required this.isFavorite,
    required this.emails,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String displayName;
  final String notes;
  final bool isFavorite;
  final List<ContactEmailRecord> emails;
  final int createdAt;
  final int updatedAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'display_name': displayName,
    'notes': notes,
    'is_favorite': isFavorite,
    'emails': [for (final email in emails) email.toJson()],
    'created_at': createdAt,
    'updated_at': updatedAt,
  };

  static ContactRecord fromJson(Map<String, dynamic> json) => ContactRecord(
    id: json['id'] as String,
    displayName: json['display_name'] as String? ?? '',
    notes: json['notes'] as String? ?? '',
    isFavorite: json['is_favorite'] == true,
    emails: [
      for (final email
          in (json['emails'] as List? ?? const [])
              .whereType<Map<String, dynamic>>())
        ContactEmailRecord.fromJson(email),
    ],
    createdAt: (json['created_at'] as num?)?.toInt() ?? 0,
    updatedAt: (json['updated_at'] as num?)?.toInt() ?? 0,
  );
}

/// RestoredAuthData (cloud_sync.rs).
class RestoredAuthData {
  const RestoredAuthData({
    required this.accountId,
    required this.provider,
    required this.encrypted,
  });

  final String accountId;
  final String provider;
  final Uint8List encrypted;
}

/// RestoredSecureUserData (cloud_sync.rs); a null [encrypted]
/// deletes the key.
class RestoredSecureUserData {
  const RestoredSecureUserData({required this.key, required this.encrypted});

  final String key;
  final Uint8List? encrypted;
}

/// RestoredPrivateData (cloud_sync.rs).
class RestoredPrivateData {
  const RestoredPrivateData({
    this.authData = const [],
    this.secureUserData = const [],
    this.translateConfig,
  });

  final List<RestoredAuthData> authData;
  final List<RestoredSecureUserData> secureUserData;
  final TranslateConfigRecord? translateConfig;
}

// ---------------------------------------------------------------------------
// Contact models and validation (port of pebble-store contacts.rs helpers)
// ---------------------------------------------------------------------------

const maxContactDisplayNameChars = 512;

/// Validates one address, returning (address, normalized).
(String, String) prepareContactEmail(String rawAddress) {
  final address = rawAddress.trim();
  if (address.isEmpty || address.length > 320) {
    throw MailValidationError(
      'Email address is required and must not exceed 320 characters',
    );
  }
  MailValidationError invalid() =>
      MailValidationError('Invalid email address: $rawAddress');
  if (address.runes.any((r) => r <= 0x20 || r == 0x7f)) throw invalid();
  final at = address.indexOf('@');
  if (at < 0) throw invalid();
  final local = address.substring(0, at);
  final domain = address.substring(at + 1);
  if (local.isEmpty ||
      local.length > 64 ||
      domain.isEmpty ||
      domain.contains('@') ||
      domain.startsWith('.') ||
      domain.endsWith('.') ||
      !domain.contains('.')) {
    throw invalid();
  }
  return (address, address.toLowerCase());
}

/// Validates a contact input, returning the prepared
/// (address, normalized) pairs in input order.
List<(String, String)> validateContactInput(ContactInput input) {
  if (input.displayName.runes.length > maxContactDisplayNameChars) {
    throw MailValidationError(
      'Contact display name must not exceed $maxContactDisplayNameChars characters',
    );
  }
  if (input.emails.isEmpty) {
    throw MailValidationError('A contact must have at least one email address');
  }
  if (input.notes.runes.length > 2000) {
    throw MailValidationError('Contact notes must not exceed 2000 characters');
  }
  final primaryCount = input.emails.where((e) => e.isPrimary).length;
  if (primaryCount != 1) {
    throw MailValidationError(
      'A contact must have exactly one primary email address',
    );
  }
  final seen = <String>{};
  final prepared = <(String, String)>[];
  for (final email in input.emails) {
    final values = prepareContactEmail(email.address);
    if (!seen.add(values.$2)) {
      throw MailValidationError(
        'Duplicate email address: ${email.address.trim()}',
      );
    }
    prepared.add(values);
  }
  return prepared;
}

bool contactRecordsEqual(ContactRecord a, ContactRecord b) {
  if (a.id != b.id ||
      a.displayName != b.displayName ||
      a.notes != b.notes ||
      a.isFavorite != b.isFavorite ||
      a.createdAt != b.createdAt ||
      a.updatedAt != b.updatedAt ||
      a.emails.length != b.emails.length) {
    return false;
  }
  for (var i = 0; i < a.emails.length; i++) {
    final x = a.emails[i];
    final y = b.emails[i];
    if (x.id != y.id ||
        x.address != y.address ||
        x.label != y.label ||
        x.isPrimary != y.isPrimary) {
      return false;
    }
  }
  return true;
}

class ContactEmailInput {
  const ContactEmailInput({
    this.id,
    required this.address,
    this.label = 'other',
    required this.isPrimary,
  });

  final String? id;
  final String address;

  /// 'work' | 'personal' | 'other'.
  final String label;
  final bool isPrimary;
}

class ContactInput {
  const ContactInput({
    this.id,
    required this.displayName,
    this.notes = '',
    this.isFavorite = false,
    required this.emails,
  });

  final String? id;
  final String displayName;
  final String notes;
  final bool isFavorite;
  final List<ContactEmailInput> emails;
}

class ContactSuggestion {
  const ContactSuggestion({
    required this.contactId,
    required this.name,
    required this.address,
    required this.source,
    required this.isFavorite,
    required this.lastInteractionAt,
  });

  final String? contactId;
  final String? name;
  final String address;

  /// 'saved' | 'recent'.
  final String source;
  final bool isFavorite;
  final int? lastInteractionAt;
}

class KnownContact {
  const KnownContact({required this.name, required this.address});

  final String? name;
  final String address;
}

class _RecentCandidate {
  _RecentCandidate({
    required this.name,
    required this.address,
    required this.lastInteractionAt,
  });

  String? name;
  final String address;
  final int lastInteractionAt;
}

final String _likeBs = String.fromCharCode(92);
