import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/search.dart';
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

MailMessage message(
  String id,
  String accountId, {
  String subject = '',
  String body = '',
  String from = 'alice@example.com',
  String fromName = 'Alice',
  List<EmailAddress> to = const [],
  bool hasAttachments = false,
  int date = 1700000000,
}) {
  return MailMessage(
    id: id,
    accountId: accountId,
    remoteId: 'remote-$id',
    subject: subject,
    snippet: '',
    fromAddress: from,
    fromName: fromName,
    toList: to,
    bodyText: body,
    bodyHtmlRaw: '',
    hasAttachments: hasAttachments,
    isRead: true,
    isStarred: false,
    isDraft: false,
    date: date,
    isDeleted: false,
    createdAt: date,
    updatedAt: date,
  );
}

void main() {
  late Directory dir;
  late PebbleStoreWriter store;
  late String profileDir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_search');
    profileDir = dir.path;
    final dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.dispose();
    store = PebbleStoreWriter.open(dbPath);
    for (final id in ['account-a', 'account-b']) {
      store.insertFullAccount(FullAccountRecord(
        id: id,
        email: '$id@example.com',
        displayName: 'User',
        color: '#0ea5e9',
        provider: 'imap',
        createdAt: 1,
        updatedAt: 1,
        accountLabel: null,
        providerDisplayName: null,
      ));
    }
    store.insertFolder(FolderRecord(
      id: 'folder-a',
      accountId: 'account-a',
      remoteId: 'INBOX',
      name: 'Inbox',
      role: 'inbox',
    ));
    store.insertMessage(
      message('m1', 'account-a',
          subject: 'Quarterly invoice 1042',
          body: 'Please find the invoice attached. Payment due in 30 days.',
          hasAttachments: true,
          date: 1700000100),
      ['folder-a'],
    );
    store.insertMessage(
      message('m2', 'account-a',
          subject: '增值税发票通知',
          body: '您有一张新的增值税电子发票，请及时查收。',
          from: 'billing@example.cn',
          fromName: 'Billing',
          date: 1700000200),
      ['folder-a'],
    );
    store.insertMessage(
      message('m3', 'account-b',
          subject: 'Invoice from another account',
          body: 'A different mailbox invoice body.',
          from: 'carol@example.com',
          fromName: 'Carol',
          date: 1700000300),
      ['folder-a'],
    );
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  test('rebuild indexes everything and search scopes by account', () {
    final count = refreshSearchIndex(store, profileDir);
    expect(count, 3);
    final index = FtsSearchIndex.open('$profileDir/search_index');
    addTearDown(index.close);
    expect(index.docCount(), 3);

    final invoice = index.search('invoice', 10);
    expect(invoice.map((h) => h.messageId), containsAll(['m1', 'm3']));
    expect(
      index.search('invoice', 10, accountId: 'account-a').map((h) => h.messageId),
      ['m1'],
    );
    // Substring + case-insensitive (ngram parity).
    expect(index.search('VOICE', 10).map((h) => h.messageId), contains('m1'));
    expect(index.search('quarterly invoice', 10).map((h) => h.messageId),
        contains('m1'));
    // Chinese: trigram for long terms, LIKE fallback for 2 chars.
    expect(index.search('增值税发票', 10).map((h) => h.messageId), ['m2']);
    expect(index.search('发票', 10).map((h) => h.messageId), ['m2']);
    expect(index.search('电子发票', 10).map((h) => h.messageId), ['m2']);
    // Fielded terms.
    expect(index.search('subject:invoice', 10).map((h) => h.messageId),
        contains('m1'));
    expect(index.search('from:billing', 10).map((h) => h.messageId), ['m2']);
    // Snippet comes from the body.
    final hit = index.search('invoice', 10, accountId: 'account-a').single;
    expect(hit.snippet, contains('Payment due'));
    expect(hit.subject, 'Quarterly invoice 1042');
    expect(hit.date, 1700000100);
  });

  test('advanced search filters combine', () {
    refreshSearchIndex(store, profileDir);
    final index = FtsSearchIndex.open('$profileDir/search_index');
    addTearDown(index.close);
    expect(
      index
          .advancedSearch(const AdvancedSearchParams(
              hasAttachment: true, limit: 10))
          .map((h) => h.messageId),
      ['m1'],
    );
    expect(
      index
          .advancedSearch(const AdvancedSearchParams(
              dateFrom: 1700000150, limit: 10))
          .map((h) => h.messageId),
      containsAll(['m2', 'm3']),
    );
    expect(
      index
          .advancedSearch(const AdvancedSearchParams(
              folderId: 'folder-a', text: 'invoice', limit: 10))
          .map((h) => h.messageId),
      containsAll(['m1', 'm3']),
    );
    expect(
      index
          .advancedSearch(const AdvancedSearchParams(
              from: 'alice', accountId: 'account-b', limit: 10)),
      isEmpty,
    );
    expect(
      index.advancedSearch(const AdvancedSearchParams(limit: 10)),
      isEmpty,
    );
  });

  test('incremental refresh applies pending markers only', () {
    refreshSearchIndex(store, profileDir);
    // No pending work: refresh is a no-op.
    expect(refreshSearchIndex(store, profileDir), 0);
    // A deletion queues a remove marker through the store.
    store.softDeleteMessage('m1');
    expect(refreshSearchIndex(store, profileDir), 1);
    final index = FtsSearchIndex.open('$profileDir/search_index');
    addTearDown(index.close);
    expect(index.search('invoice', 10, accountId: 'account-a'), isEmpty);
    expect(index.docCount(), 2);
    // Markers were cleared with their exact stamps.
    expect(store.listSearchPending(), isEmpty);
  });

  test('deleteAccountFromExisting removes one account', () {
    refreshSearchIndex(store, profileDir);
    FtsSearchIndex.deleteAccountFromExisting(
        '$profileDir/search_index', 'account-b');
    final index = FtsSearchIndex.open('$profileDir/search_index');
    addTearDown(index.close);
    expect(index.search('invoice', 10).map((h) => h.messageId), ['m1']);
    // Missing index directories are fine.
    FtsSearchIndex.deleteAccountFromExisting(
        '${profileDir}_missing/search_index', 'account-a');
  });

  test('snippet truncates at 150 utf-8 bytes on a boundary', () {
    final body = 'a' * 149 + '增值税发票';
    final snippet = makeSearchSnippet(body);
    expect(snippet.endsWith('…'), isTrue);
    expect(snippet.length, lessThanOrEqualTo(151));
    expect(makeSearchSnippet('short'), 'short');
    final exact = 'x' * 150;
    expect(makeSearchSnippet(exact), exact);
  });
}
