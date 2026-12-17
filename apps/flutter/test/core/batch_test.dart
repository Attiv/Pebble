import 'dart:io';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'imap_mailbox_encoding_test.dart' show MailboxServer;

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/batch.dart';
import 'package:pebble/src/core/flags.dart';
import 'package:pebble/src/core/gmail_provider.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/outlook_provider.dart';
import 'package:pebble/src/core/pending_remote.dart';
import 'package:pebble/src/core/raw_message.dart';
import 'package:pebble/src/core/session.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

List<String> splitSchema(String sql) {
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

class _NoRemoteConnector extends MailConnector {
  @override
  Future<GmailProvider> connectGmail(String accountId) =>
      throw StateError('no remote in fixture');
  @override
  Future<OutlookProvider> connectOutlook(String accountId) =>
      throw StateError('no remote in fixture');
  @override
  Future<ImapWriteProvider> connectImap(String accountId) =>
      throw StateError('no remote in fixture');
}

class _FixtureConnector extends _NoRemoteConnector {
  _FixtureConnector({this.config, this.gmail});
  final ImapConfig? config;
  final GmailProvider? gmail;
  int connects = 0;
  @override
  Future<GmailProvider> connectGmail(String accountId) async {
    connects++;
    return gmail!;
  }

  @override
  Future<ImapWriteProvider> connectImap(String accountId) async {
    connects++;
    final provider = ImapProvider(config!);
    await provider.connect();
    return provider;
  }

  @override
  Future<void> releaseImap(ImapWriteProvider provider) async =>
      (provider as ImapProvider).disconnect();
}

MailMessage msg(String id, {bool read = false}) => MailMessage(
  id: id,
  accountId: 'a1',
  remoteId: 'r-$id',
  subject: 'S$id',
  snippet: '',
  fromAddress: 's@example.com',
  fromName: '',
  bodyText: '',
  bodyHtmlRaw: '',
  hasAttachments: false,
  isRead: read,
  isStarred: false,
  isDraft: false,
  date: 100,
  isDeleted: false,
  createdAt: 1,
  updatedAt: 1,
);

void main() {
  late Directory dir;
  late PebbleStoreWriter store;
  late BatchService batch;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_batch');
    final dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.execute(
      'INSERT INTO accounts (id, email, display_name, color, provider, '
      'auth_data, sync_state, created_at, updated_at, account_label, '
      'provider_display_name, oauth_subject) VALUES '
      "('a1', 'a1@example.com', 'Name', '', 'pop3', NULL, NULL, 1, 1, NULL, NULL, NULL)",
    );
    db.dispose();
    store = PebbleStoreWriter.open(dbPath);
    store.insertFolder(
      const FolderRecord(
        id: 'inbox-a',
        accountId: 'a1',
        remoteId: 'INBOX',
        name: 'Inbox',
        role: 'inbox',
      ),
    );
    store.insertFolder(
      const FolderRecord(
        id: 'arch-a',
        accountId: 'a1',
        remoteId: 'Archive',
        name: 'Archive',
        role: 'archive',
      ),
    );
    store.insertMessage(msg('m1'), ['inbox-a']);
    store.insertMessage(msg('m2'), ['inbox-a']);
    store.insertMessage(msg('m3', read: true), ['arch-a']);
    final session = MailSession(
      store: store,
      connector: _NoRemoteConnector(),
      loadImapConfig: (_) => throw StateError('no imap in fixture'),
    );
    batch = BatchService(session);
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  MessageWriteScope scope(String id, [String? folder]) =>
      MessageWriteScope(accountId: 'a1', folderId: folder, messageId: id);

  test('batch read completes locally for pop3 and reports unread', () async {
    final result = await batch.batchMail([
      scope('m1', 'inbox-a'),
      scope('m2', 'inbox-a'),
    ], BatchAction.read);
    expect(result.completed, ['m1', 'm2']);
    expect(result.queued, isEmpty);
    expect(result.failed, isEmpty);
    expect(result.unreadCount, 0);
    expect(store.getMessage('m1')!.isRead, isTrue);
  });

  test('batch validates the selection before touching anything', () async {
    await expectLater(
      batch.batchMail([], BatchAction.read),
      throwsA(isA<MailValidationError>()),
    );
    await expectLater(
      batch.batchMail([scope('m1'), scope('m1')], BatchAction.read),
      throwsA(isA<MailValidationError>()),
    );
    expect(store.getMessage('m1')!.isRead, isFalse);
  });

  test('archive of an already archived message completes as a no-op', () async {
    final result = await batch.batchMail([
      scope('m3', 'arch-a'),
    ], BatchAction.archive);
    expect(result.completed, ['m3']);
    expect(store.getMessageFolderIds('m3'), ['arch-a']);
  });

  test(
    'an unfiled unread row does not cancel other messages in mark all',
    () async {
      store.insertMessage(msg('orphan'), []);
      final result = await batch.markAllRead(accountId: 'a1');
      expect(result.completed.toSet(), {'m1', 'm2'});
      expect(result.failed, ['orphan']);
      expect(result.unreadCount, 0);
      expect(store.getMessage('orphan')!.isRead, isFalse);
    },
  );

  void prepareRemote(String provider) {
    final db = sqlite3.open('${dir.path}/pebble.db');
    try {
      db.execute('UPDATE accounts SET provider=? WHERE id=?', [provider, 'a1']);
      db.execute(
        "UPDATE messages SET remote_id=CASE id WHEN 'm1' THEN '41' WHEN 'm2' THEN '42' ELSE '43' END",
      );
    } finally {
      db.dispose();
    }
  }

  MailSession live(_FixtureConnector wire) => MailSession(
    store: store,
    connector: wire,
    loadImapConfig: (_) async => wire.config!,
  );
  test('IMAP sends one scoped UID STORE on one connection and records only ACKed flags', () async {
    prepareRemote('imap');
    final peer = await MailboxServer.start(targetMailbox: 'Archive');
    addTearDown(peer.close);
    final wire = _FixtureConnector(
      config: ImapConfig(
        host: '127.0.0.1',
        port: peer.server.port,
        username: 'fixture',
        password: 'fixture',
        security: ImapSecurity.plain,
      ),
    );
    final result = await BatchService(live(wire)).markAllRead(accountId: 'a1');
    expect(result.completed.toSet(), {'m1', 'm2'});
    expect(result.unreadCount, 0);
    expect(wire.connects, 1);
    final writes = peer.commands
        .where((s) => s.contains('UID STORE '))
        .toList();
    expect(writes, hasLength(1));
    expect(writes.single, contains(r'UID STORE 41:42 +FLAGS (\Seen)'));
  });
  test(
    'IMAP tagged NO remains unread and retry commits only after server OK',
    () async {
      prepareRemote('imap');
      final peer = await MailboxServer.start(targetMailbox: 'Archive');
      addTearDown(peer.close);
      peer.rejectReadStores = true;
      final wire = _FixtureConnector(
        config: ImapConfig(
          host: '127.0.0.1',
          port: peer.server.port,
          username: 'fixture',
          password: 'fixture',
          security: ImapSecurity.plain,
        ),
      );
      final client = live(wire);
      final result = await BatchService(client).markAllRead(accountId: 'a1');
      expect(result.queued.toSet(), {'m1', 'm2'});
      expect(result.completed, isEmpty);
      expect(result.unreadCount, 2);
      expect(store.getMessage('m1')!.isRead, isFalse);
      peer.rejectReadStores = false;
      final db = sqlite3.open('${dir.path}/pebble.db');
      db.execute('UPDATE pending_mail_ops SET next_retry_at=0');
      db.dispose();
      final retry = await client.retryMailMutations();
      expect(retry.completed, 2);
      expect(client.unreadCount(), 0);
      expect(store.getMessage('m1')!.isRead, true);
    },
  );
  test('Gmail batches only UNREAD removal and a failed response is not local success', () async {
    prepareRemote('gmail');
    int status = 403;
    final requests = <http.Request>[];
    final provider = GmailProvider(
      'fixture-only',
      client: MockClient((r) async {
        requests.add(r);
        return http.Response('', status);
      }),
    );
    final wire = _FixtureConnector(gmail: provider);
    final client = live(wire);
    final service = BatchService(client);
    final result = await service.markAllRead(accountId: 'a1');
    expect(result.queued.toSet(), {'m1', 'm2'});
    expect(result.completed, isEmpty);
    expect(result.unreadCount, 2);
    expect(wire.connects, 1);
    expect(
      requests.single.url.path,
      endsWith('/users/me/messages/batchModify'),
    );
    final body = jsonDecode(requests.single.body) as Map;
    expect(body.keys.toSet(), {'ids', 'removeLabelIds'});
    expect((body['ids'] as List).toSet(), {'41', '42'});
    expect(body['removeLabelIds'], ['UNREAD']);
    status = 204;
    final db = sqlite3.open('${dir.path}/pebble.db');
    db.execute('UPDATE pending_mail_ops SET next_retry_at=0');
    db.dispose();
    final r = await client.retryMailMutations();
    expect(r.completed, 2);
    expect(client.unreadCount(), 0);
    expect(requests.where((r) => r.url.path.endsWith('/modify')).length, 2);
    store.updateMessageFlags('m2', isRead: false);
    final success = await service.markAllRead(accountId: 'a1');
    expect(success.completed, ['m2']);
    expect(success.queued, isEmpty);
    expect(client.unreadCount(), 0);
  });

  test(
    'queued bulk flags never follow a changed remote message identity',
    () async {
      prepareRemote('gmail');
      final calls = <http.Request>[];
      final client = live(
        _FixtureConnector(
          gmail: GmailProvider(
            'fixture',
            client: MockClient((r) async {
              calls.add(r);
              return http.Response(
                '',
                r.url.path.endsWith('/batchModify') ? 403 : 204,
              );
            }),
          ),
        ),
      );
      final result = await BatchService(client).markAllRead(accountId: 'a1');
      expect(result.queued.length, 2);
      final db = sqlite3.open('${dir.path}/pebble.db');
      db.execute("UPDATE messages SET remote_id='changed' WHERE id='m1'");
      db.execute('UPDATE pending_mail_ops SET next_retry_at=0');
      db.dispose();
      final retry = await client.retryMailMutations();
      expect(retry.completed, 1);
      expect(store.getMessage('m1')!.isRead, false);
      expect(store.getMessage('m2')!.isRead, true);
      expect(calls.any((r) => r.url.path.contains('/changed/')), false);
    },
  );

  test('markAllRead sweeps the account', () async {
    final result = await batch.markAllRead(accountId: 'a1');
    expect(result.completed.toSet(), {'m1', 'm2'});
    expect(result.unreadCount, 0);
    await expectLater(
      batch.markAllRead(accountId: 'nope'),
      throwsA(isA<MailValidationError>()),
    );
  });
}
