import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/store_write.dart';

List<String> splitProfileSchema(String sql) {
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in sql.split('\n')) {
    if (line.trim().startsWith('--')) continue;
    buffer.writeln(line);
    if (line.contains('CREATE TRIGGER')) inTrigger = true;
    if (inTrigger) {
      if (line.trim() == 'END;') {
        statements.add(buffer.toString());
        buffer.clear();
        inTrigger = false;
      }
    } else if (line.trim().endsWith(';')) {
      statements.add(buffer.toString());
      buffer.clear();
    }
  }
  final rest = buffer.toString().trim();
  if (rest.isNotEmpty) statements.add(rest);
  return statements;
}

/// Builds a real on-disk profile whose archive folder holds one
/// message with one attachment (report.pdf, bytes [1, 2, 3]), for
/// tests that exercise the Dart-core profile reads end to end.
/// Returns the canonical profile directory.
Future<Directory> buildAttachmentProfile() async {
  final created = await Directory.systemTemp.createTemp('pebble_test_profile');
  final canonical = created.resolveSymbolicLinksSync();
  final profile = Directory(canonical);
  Directory('$canonical/db').createSync(recursive: true);
  Directory('$canonical/attachments').createSync(recursive: true);
  final dbPath = '$canonical/db/pebble.db';
  final schema = await File('FINAL_SCHEMA.sql').readAsString();
  final db = sqlite3.open(dbPath);
  for (final statement in splitProfileSchema(schema)) {
    db.execute(statement);
  }
  db.execute('PRAGMA user_version = 20');
  db.execute(
    'INSERT INTO accounts (id, email, display_name, color, provider, '
    'auth_data, sync_state, created_at, updated_at, account_label, '
    'provider_display_name, oauth_subject) VALUES '
    "('work', 'work@example.com', 'Work', '', 'imap', NULL, NULL, 1, 1, NULL, NULL, NULL)",
  );
  db.dispose();
  final store = PebbleStoreWriter.open(dbPath);
  store.insertFolder(const FolderRecord(
    id: 'archive',
    accountId: 'work',
    remoteId: 'Archive',
    name: 'Archive',
    role: 'archive',
  ));
  store.insertMessage(
      const MailMessage(
        id: 'message',
        accountId: 'work',
        remoteId: 'r-1',
        subject: 'Report',
        snippet: '',
        fromAddress: 'sender@example.com',
        fromName: 'Sender',
        bodyText: '',
        bodyHtmlRaw: '',
        hasAttachments: true,
        isRead: false,
        isStarred: false,
        isDraft: false,
        date: 100,
        isDeleted: false,
        createdAt: 1,
        updatedAt: 1,
      ),
      ['archive']);
  store.close();
  await File('$canonical/attachments/report.pdf').writeAsBytes([1, 2, 3]);
  final attachmentsDb = sqlite3.open(dbPath);
  attachmentsDb.execute(
    'INSERT INTO attachments (id, message_id, filename, mime_type, size, '
    'local_path, content_id, is_inline) VALUES '
    "('attachment', 'message', 'report.pdf', 'application/pdf', 3, "
    "'$canonical/attachments/report.pdf', NULL, 0)",
  );
  attachmentsDb.dispose();
  return profile;
}
