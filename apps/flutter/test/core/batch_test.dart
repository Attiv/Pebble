import 'dart:io';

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
    store.insertFolder(const FolderRecord(
      id: 'inbox-a', accountId: 'a1', remoteId: 'INBOX', name: 'Inbox', role: 'inbox',
    ));
    store.insertFolder(const FolderRecord(
      id: 'arch-a', accountId: 'a1', remoteId: 'Archive', name: 'Archive', role: 'archive',
    ));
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
    final result = await batch.batchMail(
      [scope('m1', 'inbox-a'), scope('m2', 'inbox-a')],
      BatchAction.read,
    );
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
    final result = await batch.batchMail([scope('m3', 'arch-a')], BatchAction.archive);
    expect(result.completed, ['m3']);
    expect(store.getMessageFolderIds('m3'), ['arch-a']);
  });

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
