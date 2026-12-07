import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/connector.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/raw_message.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:pebble/src/core/trash.dart';
import 'package:pebble/src/core/xoauth2.dart';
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

MailMessage message(String id, String accountId) => MailMessage(
      id: id, accountId: accountId, remoteId: 'r-$id', subject: 'S',
      snippet: '', fromAddress: 'sender@example.com', fromName: 'Sender',
      bodyText: 'body', bodyHtmlRaw: '', hasAttachments: false,
      isRead: true, isStarred: false, isDraft: false, date: 100,
      isDeleted: false, createdAt: 100, updatedAt: 100,
    );

void main() {
  late Directory dir;
  late PebbleStoreWriter store;
  late TrashService trash;
  late String accountId;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_trash');
    final dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.dispose();
    store = PebbleStoreWriter.open(dbPath);
    final crypto = PebbleCrypto.fromKeyHex('07' * 32);
    final creds = CredentialStore(store, crypto);
    final admin = AccountAdminService(store, creds, crypto);
    final account = await admin.addAccount(const AddAccountRequest(
      email: 'user@example.com',
      displayName: 'User',
      provider: 'pop3',
      imapHost: 'pop.example.com',
      imapPort: 995,
      smtpHost: 'smtp.example.com',
      smtpPort: 465,
      username: '',
      password: 'secret',
      imapSecurity: 'tls',
      smtpSecurity: 'tls',
    ));
    accountId = account.id;
    store.insertFolder(FolderRecord(
      id: 'trash-a', accountId: accountId, remoteId: '__local_trash__',
      name: 'Trash', role: 'trash', isSystem: true, sortOrder: 5,
    ));
    store.insertFolder(FolderRecord(
      id: 'inbox-a', accountId: accountId, remoteId: 'INBOX', name: 'Inbox',
      role: 'inbox', isSystem: true, sortOrder: 0,
    ));
    final connector = PebbleMailConnector(
      creds: creds,
      oauth: OAuthService(creds),
      xoauth2: XOAuth2Service(creds),
      configFor: (_) => throw StateError('no oauth in tests'),
    );
    trash = TrashService(
      store: store,
      connector: connector,
      profileDir: dir.path,
      attachmentsDir: dir.path,
    );
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  test('prepare guards the mailbox and snapshots the trash', () {
    store.insertMessage(message('m1', accountId), ['trash-a']);
    expect(
      () => trash.prepareEmptyTrash(accountId, 'other@example.com'),
      throwsA(isA<MailValidationError>()),
    );
    final snapshot = trash.prepareEmptyTrash(accountId, 'user@example.com');
    expect(snapshot.messages, [('m1', 'r-m1')]);
    expect(snapshot.folderRemoteId, '__local_trash__');
  });

  test('empty deletes local trash and skips messages that left', () async {
    store.insertMessage(message('m1', accountId), ['trash-a']);
    store.insertMessage(message('m2', accountId), ['trash-a']);
    final attachmentDir = Directory('${dir.path}/m1')
      ..createSync()
      ..listSync();
    File('${attachmentDir.path}/a.bin').writeAsBytesSync([1, 2, 3]);
    final snapshot = trash.prepareEmptyTrash(accountId, 'user@example.com');
    // m2 leaves the trash after the snapshot.
    store.moveMessageToFolderWithRemoteId('m2', 'inbox-a', remoteId: null);
    final result = await trash.emptyTrash(snapshot);
    expect(result.deleted, 1);
    expect(result.skipped, 1);
    expect(result.queued, 0);
    expect(store.getMessage('m1'), isNull);
    expect(store.getMessage('m2'), isNotNull);
    expect(Directory('${dir.path}/m1').existsSync(), isFalse);
  });

  test('empty rejects a changed scope', () async {
    store.insertMessage(message('m1', accountId), ['trash-a']);
    final snapshot = trash.prepareEmptyTrash(accountId, 'user@example.com');
    final stale = TrashSnapshot(
      profileDir: '/somewhere/else',
      accountId: snapshot.accountId,
      expectedEmail: snapshot.expectedEmail,
      provider: snapshot.provider,
      folderId: snapshot.folderId,
      folderRemoteId: snapshot.folderRemoteId,
      messages: snapshot.messages,
    );
    await expectLater(
      trash.emptyTrash(stale),
      throwsA(isA<MailValidationError>()),
    );
    expect(store.getMessage('m1'), isNotNull);
  });
}
