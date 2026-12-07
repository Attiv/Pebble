import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/pop3_provider.dart';
import 'package:pebble/src/core/pop3_sync.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:pebble/src/core/sync_common.dart';
import 'package:sqlite3/sqlite3.dart';

import 'outlook_sync_e2e_test.dart' show splitSchema;

Uint8List rawMail(String header, String subject, String body) =>
    Uint8List.fromList(
      utf8.encode(
        'Message-ID: $header\r\n'
        'Subject: $subject\r\n'
        'From: a@example.com\r\n'
        'Date: Mon, 15 Jan 2024 10:30:00 +0000\r\n'
        'Content-Type: text/plain; charset=utf-8\r\n'
        '\r\n'
        '$body\r\n',
      ),
    );

final rawWithAttachment = Uint8List.fromList(
  utf8.encode(
    'Message-ID: <patt@x>\r\n'
    'Subject: WithAtt\r\n'
    'From: a@example.com\r\n'
    'Date: Mon, 15 Jan 2024 10:30:00 +0000\r\n'
    'MIME-Version: 1.0\r\n'
    'Content-Type: multipart/mixed; boundary="BB"\r\n'
    '\r\n'
    '--BB\r\n'
    'Content-Type: text/plain; charset=utf-8\r\n'
    '\r\n'
    'body\r\n'
    '--BB\r\n'
    'Content-Type: application/octet-stream; name="data.bin"\r\n'
    'Content-Disposition: attachment; filename="data.bin"\r\n'
    'Content-Transfer-Encoding: base64\r\n'
    '\r\n'
    'AAECAw==\r\n'
    '--BB--\r\n',
  ),
);

class FakePop3Provider implements Pop3SyncProvider {
  final mailbox = <int, (String, Uint8List)>{}; // number -> (uidl, raw)
  var retrieveCount = 0;

  @override
  Pop3Config get config => const Pop3Config(
    host: 'fake',
    port: 995,
    username: 'u',
    password: 'p',
  );

  @override
  Future<(List<Pop3MessageRef>, List<(Pop3MessageRef, Uint8List)>)>
  listAndRetrieveSelected(
    List<Pop3MessageRef> Function(List<Pop3MessageRef> refs) select,
  ) async {
    final numbers = mailbox.keys.toList()..sort();
    final refs = [
      for (final n in numbers)
        Pop3MessageRef(number: n, uid: mailbox[n]!.$1, size: mailbox[n]!.$2.length),
    ];
    final selected = select(refs);
    retrieveCount += selected.length;
    return (
      refs,
      [for (final ref in selected) (ref, mailbox[ref.number]!.$2)],
    );
  }
}

void main() {
  test('POP3 worker: download, dedup via seen list, limit, attachment repair', () async {
    final dir = await Directory.systemTemp.createTemp('pebble_pop3_e2e');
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
      "VALUES ('acct', 'p@example.com', 'P', 'pop3', 0, 0)",
    );
    db.dispose();

    final provider = FakePop3Provider();
    provider.mailbox[1] = ('uid-a', rawMail('<p1@x>', 'First', 'hello one'));
    provider.mailbox[2] = ('uid-b', rawMail('<p2@x>', 'Second', 'hello two'));

    final store = PebbleStoreWriter.open(dbPath);
    final events = <StoredMessageEvent>[];
    final worker = Pop3SyncWorker(
      accountId: 'acct',
      provider: provider,
      store: store,
      attachmentsDir: '${dir.path}/attachments',
      onMessage: events.add,
    );

    await worker.syncOnce(limit: 50, notifyNew: false);
    final folders = store.listFoldersFull('acct');
    expect(folders.map((f) => f.role), containsAll(['inbox', 'archive', 'trash']));
    final inbox = folders.firstWhere((f) => f.role == 'inbox');
    expect(inbox.remoteId, 'INBOX');
    var stored = store.listRemoteIdsByFolder('acct', inbox.id);
    expect(stored.map((s) => s.remoteId), containsAll(['uid-a', 'uid-b']));
    expect(store.getPop3SeenUidls('acct'), ['uid-a', 'uid-b']);
    expect(provider.retrieveCount, 2);
    expect(events.every((e) => !e.notify), isTrue);

    // Second pass downloads nothing: both UIDLs are known.
    await worker.syncOnce(limit: 50, notifyNew: true);
    expect(provider.retrieveCount, 2);

    // A new message arrives; the limit keeps only the newest unknown.
    provider.mailbox[3] = ('uid-c', rawMail('<p3@x>', 'Third', 'hello three'));
    provider.mailbox[4] = ('uid-d', rawMail('<p4@x>', 'Fourth', 'hello four'));
    await worker.syncOnce(limit: 1, notifyNew: true);
    expect(provider.retrieveCount, 3);
    stored = store.listRemoteIdsByFolder('acct', inbox.id);
    expect(stored.map((s) => s.remoteId), containsAll(['uid-a', 'uid-b', 'uid-d']));
    // The unfetched uid-c must not enter the seen list.
    expect(store.getPop3SeenUidls('acct'), ['uid-a', 'uid-b', 'uid-d']);
    final newEvent = events.last;
    expect(newEvent.notify, isTrue);
    expect(newEvent.message.remoteId, 'uid-d');

    await worker.syncOnce(limit: 50, notifyNew: true);
    stored = store.listRemoteIdsByFolder('acct', inbox.id);
    expect(stored.length, 4);
    expect(store.getPop3SeenUidls('acct'), ['uid-a', 'uid-b', 'uid-c', 'uid-d']);

    // Attachment repair: store a message with an attachment, mark it
    // read, delete its attachment records; the next pass refetches it,
    // preserving the local id and read state without notifying.
    provider.mailbox[5] = ('uid-att', rawWithAttachment);
    await worker.syncOnce(limit: 50, notifyNew: true);
    stored = store.listRemoteIdsByFolder('acct', inbox.id);
    final attId = stored.firstWhere((s) => s.remoteId == 'uid-att').id;
    expect(store.listAttachmentsByMessage(attId), hasLength(1));
    store.updateMessageFlags(attId, isRead: true);
    final raw = sqlite3.open(dbPath);
    raw.execute('DELETE FROM attachments WHERE message_id = ?', [attId]);
    raw.dispose();
    events.clear();
    await worker.syncOnce(limit: 50, notifyNew: true);
    final repaired = store.getMessage(attId);
    expect(repaired?.isRead, isTrue);
    expect(store.listAttachmentsByMessage(attId), hasLength(1));
    expect(events, hasLength(1));
    expect(events.single.reconciliation, isTrue);
    expect(events.single.notify, isFalse);

    store.close();
  });
}
