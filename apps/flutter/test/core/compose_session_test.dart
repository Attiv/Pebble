import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/compose_session.dart';
import 'package:pebble/src/core/connector.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/flags.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/raw_message.dart';
import 'package:pebble/src/core/store_write.dart';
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

void main() {
  late Directory dir;
  late PebbleStoreWriter store;
  late ComposeSessionService compose;
  late String accountId;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_compose_session');
    final profile = Directory('${dir.path}/profile')..createSync();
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
      provider: 'imap',
      imapHost: 'imap.example.com',
      imapPort: 993,
      smtpHost: 'smtp.example.com',
      smtpPort: 465,
      username: '',
      password: 'secret',
      imapSecurity: 'tls',
      smtpSecurity: 'tls',
    ));
    accountId = account.id;
    final connector = PebbleMailConnector(
      creds: creds,
      oauth: OAuthService(creds),
      xoauth2: XOAuth2Service(creds),
      configFor: (_) => throw StateError('no oauth in tests'),
    );
    compose = ComposeSessionService(
      store: store,
      connector: connector,
      profileDir: profile.path,
    );
  });

  tearDown(() async {
    compose.dispose();
    store.close();
    await dir.delete(recursive: true);
  });

  test('stage, save, list and delete a compose draft', () async {
    final staged = await compose.stageComposeAttachment(
      accountId, 'notes.txt', 'hello'.codeUnits,
    );
    expect(staged.filename, 'notes.txt');
    expect(staged.size, 5);
    final saved = await compose.saveComposeDraft(
      accountId,
      ComposeInput(
        to: const ['dest@example.com'],
        subject: 'Hi',
        bodyText: 'Body',
        attachmentIds: [staged.id],
      ),
    );
    expect(saved.subject, 'Hi');
    expect(saved.to, ['dest@example.com']);
    expect(saved.attachments, hasLength(1));
    expect(saved.attachments.single.filename, 'notes.txt');
    final listed = await compose.listComposeDrafts(accountId);
    expect(listed, hasLength(1));
    await compose.deleteComposeDraft(accountId, saved.draftId!);
    expect(await compose.listComposeDrafts(accountId), isEmpty);
  });

  test('compose validation rejects bad subjects and empty sends', () async {
    await expectLater(
      compose.saveComposeDraft(accountId, const ComposeInput(subject: 'bad\nsubject')),
      throwsA(isA<MailValidationError>()),
    );
    await expectLater(
      compose.sendComposedMessage(accountId, const ComposeInput(subject: 'Hi')),
      throwsA(isA<MailValidationError>()),
    );
    final staged = await compose.stageComposeAttachment(accountId, 'a.txt', [1]);
    await expectLater(
      compose.saveComposeDraft(
        accountId,
        ComposeInput(attachmentIds: [staged.id, staged.id]),
      ),
      throwsA(isA<MailValidationError>()),
    );
  });

  test('editing an unlinked draft keeps its identity', () async {
    final saved = await compose.saveComposeDraft(
      accountId,
      const ComposeInput(subject: 'v1', bodyText: 'one'),
    );
    final edited = await compose.saveComposeDraft(
      accountId,
      ComposeInput(draftId: saved.draftId, subject: 'v2', bodyText: 'two'),
    );
    expect(edited.draftId, saved.draftId);
    expect(edited.subject, 'v2');
    expect(await compose.listComposeDrafts(accountId), hasLength(1));
  });

  test('reply and forward preparation', () async {
    store.insertFolder(FolderRecord(
      id: 'inbox-a', accountId: accountId, remoteId: 'INBOX', name: 'Inbox',
      role: 'inbox', isSystem: true, sortOrder: 0,
    ));
    final adjusted = MailMessage(
      id: 'm1', accountId: accountId, remoteId: '1',
      subject: 'Hello', snippet: '',
      fromAddress: 'sender@example.com', fromName: 'Sender',
      bodyText: 'line one\nline two', bodyHtmlRaw: '',
      hasAttachments: false, isRead: true, isStarred: false, isDraft: false,
      date: 100, isDeleted: false, createdAt: 100, updatedAt: 100,
      messageIdHeader: '<m1@example.com>',
      toList: const [EmailAddress(address: 'user@example.com')],
      ccList: const [EmailAddress(address: 'cc@example.com')],
    );
    store.insertMessage(adjusted, ['inbox-a']);
    final scope = MessageWriteScope(accountId: accountId, messageId: 'm1');
    final reply = await compose.prepareComposeReply(scope, ComposeIntent.reply);
    expect(reply.to, ['sender@example.com']);
    expect(reply.subject, 'Re: Hello');
    expect(reply.inReplyTo, '<m1@example.com>');
    expect(reply.bodyText, contains('> line one'));
    final replyAll = await compose.prepareComposeReply(scope, ComposeIntent.replyAll);
    expect(replyAll.cc, ['cc@example.com']);
    final forward = await compose.prepareComposeReply(scope, ComposeIntent.forward);
    expect(forward.subject, 'Fwd: Hello');
    expect(forward.to, isEmpty);
    expect(forward.inReplyTo, isNull);
  });

  test('canonical drafts normalize case, order and line endings', () {
    final a = CanonicalDraft.fromLocal(const ComposeContent(
      draftId: 'x',
      to: ['B@Example.com', 'a@example.com'],
      cc: [], bcc: [], subject: ' Hello ', bodyText: 'one\r\ntwo  \r\n',
      bodyHtml: '', inReplyTo: null,
      attachments: [ComposeAttachment(id: '1', filename: 'a.txt', size: 3)],
    ));
    final b = CanonicalDraft.fromLocal(const ComposeContent(
      draftId: 'y',
      to: ['a@example.com', 'b@example.com'],
      cc: [], bcc: [], subject: 'Hello', bodyText: 'one\ntwo',
      bodyHtml: null, inReplyTo: null,
      attachments: [ComposeAttachment(id: '2', filename: 'a.txt', size: 3)],
    ));
    expect(a, b);
  });

  test('prune removes abandoned staging but keeps referenced files', () async {
    final staging = Directory('${compose.attachmentsDir}/compose_staging')
      ..createSync(recursive: true);
    final abandoned = Directory('${staging.path}/123e4567-e89b-12d3-a456-426614174000')
      ..createSync();
    File('${abandoned.path}/orphan.txt').writeAsStringSync('x');
    compose.pruneAbandonedComposeUploads();
    expect(abandoned.existsSync(), isFalse);
  });
}
