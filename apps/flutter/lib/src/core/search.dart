// Full-text search on SQLite FTS5 (port of pebble-search's
// Tantivy index and pebble-mail session/search.rs).
//
// The index is derived data and lives beside the profile at
// `<profile>/search_index/index.db`; switching from Tantivy
// discards the old index directory contents (they are ignored —
// a missing FTS database marks the index for a full rebuild).
//
// Field/tokenizer mapping: Tantivy indexed subject/from with a
// 2-3 gram analyzer (substring search, case-insensitive) and the
// body with a word/CJK-char analyzer. FTS5's trigram tokenizer
// gives substring search across all text fields including CJK.
// Accepted differences (see DART_CORE_PLAN.md): query terms of
// one or two characters cannot form trigrams, so they fall back
// to LIKE scans over the stored columns; the query language is
// a pragmatic subset of Tantivy's (plain terms, "phrases" and
// subject:/from:/to:/body: field prefixes, AND between terms);
// ranking is FTS5 bm25 instead of Tantivy's.
import 'dart:convert';
import 'dart:io';
import 'ios_read_guard.dart';

import 'package:sqlite3/sqlite3.dart';

import 'models.dart';
import 'store_write.dart';

const searchIndexVersion = 1;
const snippetMaxBytes = 150;

class SearchHit {
  const SearchHit({
    required this.messageId,
    required this.score,
    required this.snippet,
    this.subject,
    this.fromAddress,
    this.date,
  });

  final String messageId;
  final double score;
  final String snippet;
  final String? subject;
  final String? fromAddress;
  final int? date;
}

class AdvancedSearchParams {
  const AdvancedSearchParams({
    this.text,
    this.from,
    this.to,
    this.subject,
    this.dateFrom,
    this.dateTo,
    this.hasAttachment,
    this.folderId,
    this.accountId,
    required this.limit,
  });

  final String? text;
  final String? from;
  final String? to;
  final String? subject;
  final int? dateFrom;
  final int? dateTo;
  final bool? hasAttachment;
  final String? folderId;
  final String? accountId;
  final int limit;
}

/// make_snippet: the body prefix capped at 150 UTF-8 bytes on a
/// character boundary, with an ellipsis when truncated.
String makeSearchSnippet(String body) {
  final bytes = utf8.encode(body);
  if (bytes.length <= snippetMaxBytes) return body;
  var end = snippetMaxBytes;
  while (end > 0 && (bytes[end] & 0xC0) == 0x80) {
    end--;
  }
  return '${utf8.decode(bytes.sublist(0, end))}…';
}

String _toAddressesText(MailMessage message) {
  String format(EmailAddress address) => address.name == null
      ? address.address
      : '${address.name} ${address.address}';
  return [
    for (final a in message.toList) format(a),
    for (final a in message.ccList) format(a),
    for (final a in message.bccList) format(a),
  ].join(' ');
}

class _QueryTerm {
  const _QueryTerm(this.text, {this.field});
  final String text;

  /// FTS column name for fielded terms, else null (any of the
  /// four default fields).
  final String? field;
}

/// Splits a query into terms, honoring "quoted phrases" and
/// field: prefixes. Unknown field names stay literal text.
List<_QueryTerm> _parseQueryTerms(String query) {
  const fieldColumns = {
    'subject': 'subject',
    'body': 'body_text',
    'to': 'to_addresses',
  };
  final terms = <_QueryTerm>[];
  final buffer = StringBuffer();
  var inQuotes = false;
  void flush() {
    final raw = buffer.toString();
    buffer.clear();
    if (raw.isEmpty) return;
    final colon = raw.indexOf(':');
    if (colon > 0) {
      final name = raw.substring(0, colon).toLowerCase();
      final value = raw.substring(colon + 1);
      if (value.isNotEmpty && name == 'from') {
        terms.add(_QueryTerm(value, field: 'from'));
        return;
      }
      if (value.isNotEmpty && fieldColumns.containsKey(name)) {
        terms.add(_QueryTerm(value, field: fieldColumns[name]));
        return;
      }
    }
    terms.add(_QueryTerm(raw));
  }

  for (var i = 0; i < query.length; i++) {
    final ch = query[i];
    if (ch == '"') {
      if (inQuotes) {
        flush();
        inQuotes = false;
      } else {
        flush();
        inQuotes = true;
      }
    } else if (!inQuotes && (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r')) {
      flush();
    } else {
      buffer.write(ch);
    }
  }
  flush();
  return terms;
}

final _likeEscape = String.fromCharCode(92);

String _likePattern(String term) {
  final escaped = term
      .replaceAll(_likeEscape, _likeEscape + _likeEscape)
      .replaceAll('%', _likeEscape + '%')
      .replaceAll('_', _likeEscape + '_');
  return '%$escaped%';
}

/// Builds the WHERE/MATCH fragments for one field-group query.
/// Long terms (>= 3 chars) go into the FTS5 MATCH string; short
/// terms become LIKE conditions (trigram cannot index them).
({String? match, List<String> likes, List<Object?> likeArgs}) _termFragments(
  List<_QueryTerm> terms,
  List<String> defaultColumns,
) {
  final matchParts = <String>[];
  final likes = <String>[];
  final likeArgs = <Object?>[];
  for (final term in terms) {
    final List<String> columns;
    if (term.field == 'from') {
      columns = const ['from_address', 'from_name'];
    } else if (term.field != null) {
      columns = [term.field!];
    } else {
      columns = defaultColumns;
    }
    if (term.text.runes.length >= 3) {
      final quoted = '"${term.text.replaceAll('"', '""')}"';
      matchParts.add('{${columns.join(' ')}} : $quoted');
    } else {
      final pattern = _likePattern(term.text);
      likes.add(
          '(${columns.map((c) => "$c LIKE ? ESCAPE '\\'").join(' OR ')})');
      for (var i = 0; i < columns.length; i++) {
        likeArgs.add(pattern);
      }
    }
  }
  return (
    match: matchParts.isEmpty ? null : matchParts.join(' '),
    likes: likes,
    likeArgs: likeArgs,
  );
}

/// The FTS5 search index for one profile.
class FtsSearchIndex {
  FtsSearchIndex._(this._db, this.needsReindex);

  final Database _db;
  final bool needsReindex;
  bool _closed = false;

  static String dbPathFor(String indexDir) => '$indexDir/index.db';

  /// Opens (creating when absent) the FTS database inside
  /// [indexDir]. A directory without an FTS database — a fresh
  /// profile or a leftover Tantivy index — reports
  /// [needsReindex] so the caller rebuilds from the store.
  static FtsSearchIndex openExistingReadOnly(String indexDir) {
    final db = sqlite3.open(dbPathFor(indexDir), mode: OpenMode.readOnly);
    try {
      IosSqliteReadPermit.current?.install(db);
      return FtsSearchIndex._(db, db.userVersion != searchIndexVersion);
    } catch (_) {db.dispose(); rethrow;}
  }

  static FtsSearchIndex open(String indexDir) {
    final dir = Directory(indexDir);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    final path = dbPathFor(indexDir);
    final fresh = !File(path).existsSync();
    final db = sqlite3.open(path);
    var version = 0;
    try {
      version = db.userVersion;
    } catch (_) {}
    final needsReindex = fresh || version != searchIndexVersion;
    if (needsReindex) {
      db.execute('DROP TABLE IF EXISTS messages_fts');
      db.execute('DROP TABLE IF EXISTS message_folders_fts');
    }
    db.execute('''
      CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
        message_id UNINDEXED,
        subject,
        body_text,
        from_address,
        from_name,
        to_addresses,
        date UNINDEXED,
        account_id UNINDEXED,
        has_attachment UNINDEXED,
        tokenize='trigram'
      )''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS message_folders_fts (
        message_id TEXT NOT NULL,
        folder_id TEXT NOT NULL
      )''');
    db.execute('CREATE INDEX IF NOT EXISTS idx_mff_message '
        'ON message_folders_fts(message_id)');
    db.execute('CREATE INDEX IF NOT EXISTS idx_mff_folder '
        'ON message_folders_fts(folder_id)');
    if (needsReindex) db.userVersion = searchIndexVersion;
    return FtsSearchIndex._(db, needsReindex);
  }

  /// delete_account_from_existing: removes one account's
  /// documents without creating an index that does not exist.
  static void deleteAccountFromExisting(String indexDir, String accountId) {
    final type = FileSystemEntity.typeSync(indexDir, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.directory) {
      throw StateError('Unsafe search index directory');
    }
    if (!File(dbPathFor(indexDir)).existsSync()) return;
    final index = open(indexDir);
    try {
      index.deleteByAccount(accountId);
    } finally {
      index.close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _db.dispose();
  }

  int docCount() {
    final rows = _db.select('SELECT COUNT(*) AS c FROM messages_fts');
    return (rows.first['c'] as num).toInt();
  }

  void _indexRow(MailMessage message, List<String> folderIds) {
    _db.execute('DELETE FROM messages_fts WHERE message_id = ?', [message.id]);
    _db.execute(
      'INSERT INTO messages_fts (message_id, subject, body_text, '
      'from_address, from_name, to_addresses, date, account_id, '
      'has_attachment) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        message.id,
        message.subject,
        message.bodyText,
        message.fromAddress,
        message.fromName,
        _toAddressesText(message),
        message.date,
        message.accountId,
        message.hasAttachments ? 'true' : 'false',
      ],
    );
    _db.execute(
        'DELETE FROM message_folders_fts WHERE message_id = ?', [message.id]);
    for (final folderId in folderIds) {
      _db.execute(
        'INSERT INTO message_folders_fts (message_id, folder_id) VALUES (?, ?)',
        [message.id, folderId],
      );
    }
  }

  void indexMessage(MailMessage message, List<String> folderIds) {
    _db.execute('BEGIN');
    try {
      _indexRow(message, folderIds);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void indexMessagesBatch(List<(MailMessage, List<String>)> batch) {
    _db.execute('BEGIN');
    try {
      for (final (message, folderIds) in batch) {
        _indexRow(message, folderIds);
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void removeMessage(String messageId) {
    _db.execute('BEGIN');
    try {
      _db.execute('DELETE FROM messages_fts WHERE message_id = ?', [messageId]);
      _db.execute(
          'DELETE FROM message_folders_fts WHERE message_id = ?', [messageId]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void deleteByAccount(String accountId) {
    _db.execute('BEGIN');
    try {
      _db.execute(
        'DELETE FROM message_folders_fts WHERE message_id IN '
        '(SELECT message_id FROM messages_fts WHERE account_id = ?)',
        [accountId],
      );
      _db.execute('DELETE FROM messages_fts WHERE account_id = ?', [accountId]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void clearIndex() {
    _db.execute('DELETE FROM messages_fts');
    _db.execute('DELETE FROM message_folders_fts');
  }

  List<SearchHit> _runQuery({
    required List<List<_QueryTerm>> termGroups,
    required List<String> extraConditions,
    required List<Object?> extraArgs,
    required int limit,
  }) {
    final matchParts = <String>[];
    final conditions = <String>[];
    final conditionArgs = <Object?>[];
    for (final group in termGroups) {
      final fragments = _termFragments(
          group, const ['subject', 'body_text', 'from_address', 'from_name']);
      if (fragments.match != null) matchParts.add(fragments.match!);
      conditions.addAll(fragments.likes);
      conditionArgs.addAll(fragments.likeArgs);
    }
    final hasMatch = matchParts.isNotEmpty;
    final where = <String>[
      if (hasMatch) 'messages_fts MATCH ?',
      ...extraConditions,
      ...conditions,
    ];
    final args = <Object?>[
      if (hasMatch) matchParts.join(' '),
      ...extraArgs,
      ...conditionArgs,
    ];
    final sql = StringBuffer(
        'SELECT message_id, subject, body_text, from_address, date');
    if (hasMatch) sql.write(', bm25(messages_fts) AS rank');
    sql.write(' FROM messages_fts');
    if (where.isNotEmpty) sql.write(' WHERE ${where.join(' AND ')}');
    sql.write(hasMatch ? ' ORDER BY rank' : ' ORDER BY date DESC');
    sql.write(' LIMIT ?');
    args.add(limit);
    final rows = _db.select(sql.toString(), args);
    return [
      for (final row in rows)
        SearchHit(
          messageId: row['message_id'] as String,
          score: hasMatch ? -(row['rank'] as num).toDouble() : 0,
          snippet: makeSearchSnippet(row['body_text'] as String? ?? ''),
          subject: row['subject'] as String?,
          fromAddress: row['from_address'] as String?,
          date: (row['date'] as num?)?.toInt(),
        ),
    ];
  }

  /// Full-text search over subject/body/sender, optionally
  /// scoped to one account.
  List<SearchHit> search(String queryText, int limit, {String? accountId}) {
    final terms = _parseQueryTerms(queryText);
    if (terms.isEmpty) return const [];
    final conditions = <String>[];
    final args = <Object?>[];
    if (accountId != null && accountId.isNotEmpty) {
      conditions.add('account_id = ?');
      args.add(accountId);
    }
    return _runQuery(
      termGroups: [terms],
      extraConditions: conditions,
      extraArgs: args,
      limit: limit,
    );
  }

  /// advanced_search: every supplied filter must match.
  List<SearchHit> advancedSearch(AdvancedSearchParams params) {
    final groups = <List<_QueryTerm>>[];
    void addGroup(String? text, String? forcedField) {
      if (text == null || text.isEmpty) return;
      final terms = _parseQueryTerms(text);
      if (forcedField == null) {
        groups.add(terms);
      } else {
        groups.add([
          for (final term in terms)
            _QueryTerm(term.text, field: term.field ?? forcedField),
        ]);
      }
    }

    addGroup(params.text, null);
    addGroup(params.from, 'from');
    addGroup(params.to, 'to_addresses');
    addGroup(params.subject, 'subject');
    final conditions = <String>[];
    final args = <Object?>[];
    if (params.dateFrom != null || params.dateTo != null) {
      if (params.dateFrom != null) {
        conditions.add('date >= ?');
        args.add(params.dateFrom);
      }
      if (params.dateTo != null) {
        conditions.add('date <= ?');
        args.add(params.dateTo);
      }
    }
    if (params.hasAttachment != null) {
      conditions.add('has_attachment = ?');
      args.add(params.hasAttachment! ? 'true' : 'false');
    }
    if (params.folderId != null && params.folderId!.isNotEmpty) {
      conditions.add('message_id IN (SELECT message_id FROM '
          'message_folders_fts WHERE folder_id = ?)');
      args.add(params.folderId);
    }
    if (params.accountId != null && params.accountId!.isNotEmpty) {
      conditions.add('account_id = ?');
      args.add(params.accountId);
    }
    if (groups.isEmpty && conditions.isEmpty) return const [];
    return _runQuery(
      termGroups: groups,
      extraConditions: conditions,
      extraArgs: args,
      limit: params.limit,
    );
  }
}

/// refresh_search_index (session/search.rs): applies the
/// store's search_pending markers incrementally, or rebuilds
/// the whole index when it is missing/stale or [rebuild] is
/// set. Returns the number of messages (re)indexed.
int refreshSearchIndex(
  PebbleStoreWriter store,
  String profileDir, {
  bool rebuild = false,
}) {
  final indexDir = '$profileDir/search_index';
  final dirType = FileSystemEntity.typeSync(indexDir, followLinks: false);
  final missing = dirType == FileSystemEntityType.notFound;
  if (!missing && dirType != FileSystemEntityType.directory) {
    throw StateError('Unsafe search index directory');
  }
  final pending = store.listSearchPending();
  if (!missing && !rebuild && pending.isEmpty) return 0;
  final markers = <(String, String, int)>[];
  for (final (id, _) in pending) {
    final marker = store.searchPendingMarker(id);
    if (marker != null) markers.add((id, marker.$1, marker.$2));
  }
  final index = FtsSearchIndex.open(indexDir);
  try {
    var count = 0;
    if (missing || rebuild || index.needsReindex) {
      index.clearIndex();
      for (final account in store.listFullAccounts()) {
        var offset = 0;
        while (true) {
          final messages =
              store.listFullMessagesByAccount(account.id, 200, offset);
          if (messages.isEmpty) break;
          final folders = store.getMessageFolderIdsBatch(
              [for (final message in messages) message.id]);
          final batch = <(MailMessage, List<String>)>[
            for (final message in messages)
              if (!message.isDeleted &&
                  (folders[message.id]?.isNotEmpty ?? false))
                (message, folders[message.id]!),
          ];
          index.indexMessagesBatch(batch);
          count += batch.length;
          offset += messages.length;
          if (messages.length < 200) break;
        }
      }
    } else {
      for (final (id, _, _) in markers) {
        final message = store.getMessage(id);
        final folders = store.getMessageFolderIds(id);
        if (message != null && !message.isDeleted && folders.isNotEmpty) {
          index.indexMessage(message, folders);
        } else {
          index.removeMessage(id);
        }
        count++;
      }
    }
    store.clearSearchPendingMarkers(markers);
    return count;
  } finally {
    index.close();
  }
}
