import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/gmail_provider.dart';
import 'package:pebble/src/core/gmail_sync.dart';
import 'package:pebble/src/core/store.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

/// Split a schema dump into statements, keeping CREATE TRIGGER bodies
/// (BEGIN ... END;) intact.
List<String> splitSchema(String sql) {
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in sql.split('\n')) {
    if (line.trimLeft().startsWith('--')) continue;
    buffer.writeln(line);
    final trimmed = line.trimRight();
    if (trimmed.toUpperCase().startsWith('CREATE TRIGGER')) inTrigger = true;
    if (trimmed.endsWith(';')) {
      if (inTrigger && !trimmed.toUpperCase().endsWith('END;')) continue;
      inTrigger = false;
      statements.add(buffer.toString());
      buffer.clear();
    }
  }
  final rest = buffer.toString().trim();
  if (rest.isNotEmpty) statements.add(rest);
  return statements;
}

void main() {
  test('Gmail worker: initial sync then history delta against a fresh DB', () async {
    final dir = await Directory.systemTemp.createTemp('pebble_gmail_e2e');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.execute(
      'INSERT INTO accounts (id, email, display_name, provider, created_at, updated_at) '
      "VALUES ('acct', 'g@example.com', 'G', 'gmail', 0, 0)",
    );
    db.dispose();

    final textBody = base64Url.encode(utf8.encode('Hello body')).replaceAll('=', '');
    final messageJson = {
      'id': 'gm1',
      'threadId': 'th1',
      'labelIds': ['INBOX', 'UNREAD'],
      'snippet': 'snip',
      'internalDate': '1420070400000',
      'payload': {
        'mimeType': 'text/plain',
        'headers': [
          {'name': 'Subject', 'value': 'First mail'},
          {'name': 'From', 'value': 'Alice <alice@example.com>'},
          {'name': 'Message-ID', 'value': '<gm1@example.com>'},
        ],
        'body': {'size': 10, 'data': textBody},
      },
    };

    var historyMode = false;
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/labels')) {
        return http.Response(
          jsonEncode({
            'labels': [
              {'id': 'INBOX', 'name': 'Inbox', 'type': 'system'},
              {'id': 'SENT', 'name': 'Sent', 'type': 'system'},
              {'id': 'Label_9', 'name': 'Projects', 'type': 'user'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/profile')) {
        return http.Response(
          jsonEncode({'emailAddress': 'g@example.com', 'historyId': 777}),
          200,
        );
      }
      if (path.endsWith('/history')) {
        return http.Response(
          jsonEncode({
            'historyId': '778',
            'history': [
              {
                'labelsRemoved': [
                  {
                    'message': {'id': 'gm1'},
                    'labelIds': ['UNREAD'],
                  },
                ],
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/messages/gm1')) {
        return http.Response(jsonEncode(messageJson), 200);
      }
      if (path.endsWith('/messages')) {
        final label = request.url.queryParameters['labelIds'];
        if (label == 'INBOX' && !historyMode) {
          return http.Response(
            jsonEncode({
              'messages': [
                {'id': 'gm1', 'threadId': 'th1'},
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({}), 200);
      }
      return http.Response('not found', 404);
    });

    final provider = GmailProvider('token', client: client);
    final store = PebbleStoreWriter.open(dbPath);
    final worker = GmailSyncWorker(
      accountId: 'acct',
      provider: provider,
      store: store,
      attachmentsDir: '${dir.path}/attachments',
    );

    await worker.initialSync();

    final reader = PebbleStore.openReadOnly(dbPath);
    final folders = reader.listFolders('acct');
    expect(folders.any((f) => f.name == 'Inbox' && f.role == 'inbox'), isTrue);
    // No archive label came from the API, so an archive-role folder can
    // only be the locally synthesized one.
    expect(folders.any((f) => f.role == 'archive'), isTrue);
    final page = reader.listMessages(accountId: 'acct', limit: 10, offset: 0);
    expect(page.messages.length, 1);
    expect(page.messages.first.subject, 'First mail');
    expect(page.messages.first.isRead, isFalse);
    expect(store.getSyncCursor('acct'), '777');
    reader.close();

    historyMode = true;
    await worker.pollChanges();
    expect(store.getSyncCursor('acct'), '778');
    final detail = store.getMessage(page.messages.first.id);
    expect(detail?.isRead, isTrue);

    store.close();
  });
}
