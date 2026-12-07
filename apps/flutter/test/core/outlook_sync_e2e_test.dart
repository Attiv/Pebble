import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/outlook_provider.dart';
import 'package:pebble/src/core/outlook_sync.dart';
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

Map<String, dynamic> completeMessage(String id) => {
  'id': id,
  'subject': 'Outlook mail',
  'bodyPreview': 'preview',
  'body': {'contentType': 'text', 'content': 'hello from graph'},
  'from': {
    'emailAddress': {'name': 'Carol', 'address': 'carol@example.com'},
  },
  'toRecipients': <dynamic>[],
  'ccRecipients': <dynamic>[],
  'isRead': false,
  'flag': {'flagStatus': 'notFlagged'},
  'isDraft': false,
  'receivedDateTime': '2024-01-15T10:30:00Z',
  'internetMessageId': '<$id@example.com>',
  'conversationId': 'conv-$id',
  'hasAttachments': false,
  'categories': <dynamic>[],
};

String deltaLink(String token) =>
    'https://graph.microsoft.com/v1.0/me/mailFolders/f-inbox/messages/delta?\$deltatoken=$token';

void main() {
  test('Outlook worker: initial delta sync, then tombstone delta', () async {
    final dir = await Directory.systemTemp.createTemp('pebble_outlook_e2e');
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
      "VALUES ('acct', 'o@example.com', 'O', 'outlook', 0, 0)",
    );
    db.dispose();

    final client = MockClient((request) async {
      final path = request.url.path;
      final token = request.url.queryParameters['\$deltatoken'];
      if (path.endsWith('/mailFolders')) {
        return http.Response(
          jsonEncode({
            'value': [
              {'id': 'f-inbox', 'displayName': 'Inbox', 'wellKnownName': 'inbox'},
              {
                'id': 'f-sent',
                'displayName': 'Sent Items',
                'wellKnownName': 'sentitems',
              },
              {'id': 'f-outbox', 'displayName': 'Outbox', 'wellKnownName': 'outbox'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/mailFolders/f-inbox/messages/delta')) {
        if (token == 'tok1') {
          return http.Response(
            jsonEncode({
              'value': [
                {
                  'id': 'om1',
                  '@removed': {'reason': 'deleted'},
                },
              ],
              '@odata.deltaLink': deltaLink('tok2'),
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'value': [completeMessage('om1')],
            '@odata.deltaLink': deltaLink('tok1'),
          }),
          200,
        );
      }
      if (path.endsWith('/mailFolders/f-sent/messages/delta')) {
        return http.Response(
          jsonEncode({
            'value': <dynamic>[],
            '@odata.deltaLink':
                'https://graph.microsoft.com/v1.0/me/mailFolders/f-sent/messages/delta?\$deltatoken=sent1',
          }),
          200,
        );
      }
      return http.Response('not found', 404);
    });

    final provider = OutlookProvider('token', 'acct', client: client);
    final store = PebbleStoreWriter.open(dbPath);
    final events = <String>[];
    final worker = OutlookSyncWorker(
      accountId: 'acct',
      provider: provider,
      store: store,
      attachmentsDir: '${dir.path}/attachments',
      onMessage: (e) => events.add('${e.message.remoteId}:${e.notify}'),
    );

    final failures1 = await worker.syncPass();
    expect(failures1, 0);

    final reader = PebbleStore.openReadOnly(dbPath);
    final folders = reader.listFolders('acct');
    expect(folders.map((f) => f.name), containsAll(['Inbox', 'Sent Items']));
    expect(folders.any((f) => f.name == 'Outbox'), isFalse);
    final page = reader.listMessages(accountId: 'acct', limit: 10, offset: 0);
    expect(page.messages.length, 1);
    expect(page.messages.first.subject, 'Outlook mail');
    final localId = page.messages.first.id;
    final inboxLocalId = folders.firstWhere((f) => f.name == 'Inbox').id;
    reader.close();

    // First pass is an initial sync: no notification, cursor stored as
    // keyed JSON in folder_sync_state.
    expect(events, ['om1:false']);
    final state1 = store.getFolderSyncState('acct', inboxLocalId);
    expect(parseOutlookDeltaCursor('f-inbox', state1), deltaLink('tok1'));

    final failures2 = await worker.syncPass();
    expect(failures2, 0);
    final after = store.getMessage(localId);
    expect(after?.isDeleted, isTrue);
    final state2 = store.getFolderSyncState('acct', inboxLocalId);
    expect(parseOutlookDeltaCursor('f-inbox', state2), deltaLink('tok2'));

    store.close();
  });
}
