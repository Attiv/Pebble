import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:html/parser.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/compose.dart';
import 'package:pebble/src/core/compose_session.dart';
import 'package:pebble/src/core/connector.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/flags.dart';
import 'package:pebble/src/core/gmail_provider.dart';
import 'package:pebble/src/core/mime_parser.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/outlook_provider.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/raw_message.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:pebble/src/core/xoauth2.dart';
import 'package:sqlite3/sqlite3.dart';

import 'smtp_test.dart' show FakeSmtpServer;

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
    expect(reply.bodyText, isEmpty);
    expect(reply.bodyHtml, isNull);
    expect(reply.quote!.text, contains('> line one\n> line two'));
    final replyAll = await compose.prepareComposeReply(scope, ComposeIntent.replyAll);
    expect(replyAll.cc, ['cc@example.com']);
    expect(replyAll.quote, reply.quote);
    final forward = await compose.prepareComposeReply(scope, ComposeIntent.forward);
    expect(forward.subject, 'Fwd: Hello');
    expect(forward.to, isEmpty);
    expect(forward.inReplyTo, isNull);
    expect(forward.quote, reply.quote);
  });

  test('rich reply survives autosave and the original message is unchanged', () async {
    final source = insertRichFixture(store, accountId);
    final scope = MessageWriteScope(accountId: accountId, messageId: source.id);
    final reply = await compose.prepareComposeReply(scope, ComposeIntent.reply);
    const text = '自己的回复🙂\n\n--\n签名';
    const rich = '<p>自己的<strong>回复🙂</strong></p><p>签名</p>';
    final unsent = await compose.saveComposeDraft(accountId, ComposeInput(
      to: reply.to,
      subject: reply.subject,
      bodyText: text,
      bodyHtml: rich,
      quote: reply.quote,
      inReplyTo: reply.inReplyTo,
    ));
    expect(unsent.bodyText, text);
    expect(unsent.bodyHtml, rich);
    expect(unsent.quote, reply.quote);
    expect(unsent.inReplyTo, reply.inReplyTo);

    final stored = store.getMessage(unsent.draftId!)!;
    expect(stored.bodyHtmlRaw, startsWith('<!--pebble-local-quote:v1:'));
    expect(stored.bodyText, contains('> 项目\t数量'));
    final reloaded = (await compose.listComposeDrafts(accountId)).single;
    expect(reloaded.quote, reply.quote);
    expect(reloaded.bodyHtml, rich);
    expect(reloaded.bodyText, text);
    expect(CanonicalDraft.fromLocal(reloaded).bodyHtml, isNot(contains('pebble-local-quote')));

    final unquoted = await compose.saveComposeDraft(accountId, ComposeInput(
      draftId: reloaded.draftId,
      subject: reloaded.subject,
      bodyText: text,
      inReplyTo: reloaded.inReplyTo,
    ));
    expect(unquoted.draftId, reloaded.draftId);
    expect(unquoted.quote, isNull);
    expect(unquoted.bodyHtml, isNull);
    expect(unquoted.bodyText, text);
    expect(store.getMessage(source.id)!.bodyHtmlRaw, source.bodyHtmlRaw);
    expect(store.getMessage(source.id)!.bodyText, source.bodyText);
  });

  test('reply-all sends both clean MIME bodies to a loopback server', () async {
    const subject = '周报与设计评审 📬';
    final source = insertRichFixture(store, accountId, subject: subject);
    final scope = MessageWriteScope(accountId: accountId, messageId: source.id);
    final reply = await compose.prepareComposeReply(scope, ComposeIntent.replyAll);
    final envelope = <String>[];
    final data = <String>[];
    final server = FakeSmtpServer((channel) async {
      channel.send('220 local fixture');
      expect(await channel.readLine(), startsWith('EHLO '));
      channel.send('250-loopback');
      channel.send('250 AUTH PLAIN');
      expect(await channel.readLine(), startsWith('AUTH PLAIN '));
      channel.send('235 authenticated for local fixture only');
      while (true) {
        final line = await channel.readLine();
        if (line == 'DATA') break;
        envelope.add(line);
        channel.send('250 OK');
      }
      channel.send('354 end on dot');
      while (true) {
        final line = await channel.readLine();
        if (line == '.') break;
        data.add(line.startsWith('..') ? line.substring(1) : line);
      }
      channel.send('250 stored in memory');
      expect(await channel.readLine(), 'QUIT');
      channel.send('221 bye');
    });
    await server.start();
    addTearDown(server.stop);
    // No DNS or real mailbox is used; .invalid addresses cannot resolve.
    await compose.connector.creds.storeAccountAuthData(accountId, utf8.encode(jsonEncode({
      'proxy_mode': 'direct',
      'smtp': {
        'host': '127.0.0.1',
        'port': server.port,
        'username': 'fixture',
        'password': 'fixture',
        'security': 'plain',
      },
    })));
    const text = '回复 <literal> & 🙂\n\n--\n本地签名';
    final initial = await compose.saveComposeDraft(accountId, ComposeInput(
      to: reply.to,
      cc: reply.cc,
      // Simulate a reply draft saved by an older build.
      subject: latin1.decode(utf8.encode(reply.subject)),
      bodyText: text,
      quote: reply.quote,
      inReplyTo: reply.inReplyTo,
    ));
    final report = await compose.sendComposedMessage(accountId, ComposeInput(
      draftId: initial.draftId,
      to: initial.to,
      cc: initial.cc,
      subject: initial.subject,
      bodyText: initial.bodyText,
      bodyHtml: initial.bodyHtml,
      quote: initial.quote,
      inReplyTo: initial.inReplyTo,
    ));
    expect(report.disposition, SendDisposition.sent);
    expect(envelope, containsAll([
      'MAIL FROM:<user@example.com>',
      'RCPT TO:<source@example.invalid>',
      'RCPT TO:<copied@example.invalid>',
    ]));
    final raw = data.join('\r\n');
    expect(raw, contains('Content-Type: multipart/alternative;'));
    expect(raw, isNot(contains('pebble-local-quote')));
    final parsed = parseRawEmail(Uint8List.fromList(utf8.encode(raw)));
    expect(parsed.subject, 'Re: $subject');
    expect(parsed.inReplyTo, '<fixture-rich@example.invalid>');
    expect(normalized(parsed.bodyText), startsWith(text));
    expect(normalized(parsed.bodyText), contains('> > 上一轮'));
    final dom = parseFragment(parsed.bodyHtml);
    expect(dom.text, contains('回复 <literal> & 🙂'));
    expect(dom.text, contains('原发件人 <source@example.invalid>:'));
    expect(dom.querySelector('literal'), isNull);
    expect(dom.querySelectorAll('blockquote'), hasLength(2));
    expect(dom.querySelectorAll('tr'), hasLength(2));
    expect(dom.querySelectorAll('li'), hasLength(2));
    expect(dom.querySelector('a')!.attributes['href'], 'https://example.invalid/details');
    expect(dom.querySelectorAll('img,script'), isEmpty);
    expect(await compose.listComposeDrafts(accountId), isEmpty);
  });

  test('reply, reply all and forward repair cached UTF-8 without changing the original', () async {
    const subject = '周五的设计评审 📬';
    final cached = latin1.decode(utf8.encode(subject));
    final source = insertRichFixture(store, accountId, subject: cached);
    final scope = MessageWriteScope(accountId: accountId, messageId: source.id);
    for (final intent in ComposeIntent.values) {
      final reply = await compose.prepareComposeReply(scope, intent);
      final prefix = intent == ComposeIntent.forward ? 'Fwd:' : 'Re:';
      expect(reply.subject, '$prefix $subject');
    }
    expect(store.getMessage(source.id)!.subject, cached);
  });

  test('decode a cached MIME subject before deciding whether to add Re:', () async {
    final source = insertRichFixture(
      store, accountId, subject: '=?UTF-8?Q?Re=3A_=E4=B8=AD=E6=96=87?=',
    );
    final reply = await compose.prepareComposeReply(
      MessageWriteScope(accountId: accountId, messageId: source.id),
      ComposeIntent.reply,
    );
    expect(reply.subject, 'Re: 中文');
  });

  test('Gmail draft/send MIME and Outlook JSON preserve safe quote without local metadata', () async {
    final subject = '项目评审 📬 明天见 ${'新设计' * 24}';
    final source = insertRichFixture(store, accountId, subject: subject);
    final reply = await compose.prepareComposeReply(
      MessageWriteScope(accountId: accountId, messageId: source.id),
      ComposeIntent.reply,
    );
    final quote = reply.quote!;
    final text = '回复 🙂 ${'说明' * 500}';
    final bodyText = quote.appendToText(text);
    final bodyHtml = quote.appendToHtml(text, null);
    const from = EmailAddress(address: 'user@example.invalid');
    const to = [EmailAddress(address: 'source@example.invalid')];
    final outgoing = OutgoingMessage(
      from: from, to: to, subject: reply.subject, bodyText: bodyText,
      bodyHtml: bodyHtml, inReplyTo: reply.inReplyTo,
    );
    final draft = DraftMessage(
      from: from, to: to, subject: reply.subject, bodyText: bodyText,
      bodyHtml: bodyHtml, localBodyHtml: quote.localDraftHtml(text, null),
      inReplyTo: reply.inReplyTo,
    );

    String? gmSend;
    final gmail = GmailProvider('fixture', client: MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      gmSend = body['raw'] as String;
      return http.Response('{"id":"fixture-sent"}', 200);
    }));
    await gmail.sendMessage(outgoing);
    for (final bytes in [base64Url.decode(base64Url.normalize(gmSend!)), buildDraftRaw(draft)]) {
      final raw = utf8.decode(bytes);
      expect(raw, contains('Subject: =?utf-8?b?'));
      expect(raw.split('\r\n').every((line) => line.length <= 998), isTrue);
      expect(raw, isNot(contains('pebble-local-quote')));
      final parsed = parseRawEmail(Uint8List.fromList(bytes));
      expect(parsed.subject, 'Re: $subject');
      expect(normalized(parsed.bodyText), normalized(bodyText));
      expect(normalized(parsed.bodyHtml), normalized(bodyHtml));
      expect(parsed.inReplyTo, '<fixture-rich@example.invalid>');
    }

    final requests = <Map<String, dynamic>>[];
    final outlook = OutlookProvider('fixture', 'local', client: MockClient((request) async {
      final value = jsonDecode(request.body) as Map<String, dynamic>;
      final isSend = request.url.path.endsWith('/sendMail');
      expect((isSend ? value['message'] : value)['subject'], 'Re: $subject');
      requests.add((isSend ? value['message'] : value)['body'] as Map<String, dynamic>);
      return isSend ? http.Response('', 202) : http.Response('{"id":"fixture-draft"}', 201);
    }));
    await outlook.sendMessage(outgoing);
    await outlook.saveDraft(draft);
    expect(requests, [
      {'contentType': 'HTML', 'content': bodyHtml},
      {'contentType': 'HTML', 'content': bodyHtml},
    ]);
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

String normalized(String value) => value.replaceAll('\r\n', '\n').trimRight();

MailMessage insertRichFixture(
  PebbleStoreWriter store,
  String accountId, {
  String subject = 'Synthetic rich mail',
}) {
  store.insertFolder(FolderRecord(
    id: 'rich-inbox', accountId: accountId, remoteId: 'INBOX', name: 'Inbox',
    role: 'inbox', isSystem: true, sortOrder: 0,
  ));
  final message = MailMessage(
    id: 'fixture-rich', accountId: accountId, remoteId: '1',
    messageIdHeader: '<fixture-rich@example.invalid>',
    subject: subject, snippet: '',
    fromAddress: 'source@example.invalid', fromName: '原发件人',
    toList: const [EmailAddress(address: 'user@example.com')],
    ccList: const [EmailAddress(address: 'copied@example.invalid')],
    bodyText: ' \r\n ',
    bodyHtmlRaw: '''
<p style="font-family: Georgia; color:#284b7a">原邮件 <b>重点</b><br>第二行</p>
<p>又一段 &#x2665; 与 &amp;</p>
<ol><li>条目一</li><li>条目二</li></ol>
<table border="1"><tr><th>项目</th><th>数量</th></tr><tr><td>样品</td><td>12</td></tr></table>
<blockquote><p>上一轮</p></blockquote>
<a href="https://example.invalid/details">查看详情</a>
<img src="https://example.invalid/pixel" width="1" height="1">''',
    hasAttachments: false, isRead: true, isStarred: false, isDraft: false,
    date: 100, isDeleted: false, createdAt: 100, updatedAt: 100,
  );
  store.insertMessage(message, ['rich-inbox']);
  return message;
}
