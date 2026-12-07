import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:pebble/rust_api.dart';
import 'package:pebble/src/core/profile.dart' as core_profile;
import 'package:pebble/src/core/store_write.dart';
import 'package:pebble/src/core/models.dart' as core_models;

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

const dekHex =
    '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory profile;

  setUp(() async {
    // Desktop DEK resolution goes through the profile channel; serve
    // the fixture key so the writable session can open.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.vitta.pebble/profile'),
      (call) async {
        if (call.method == 'getMasterDekHex') return dekHex;
        if (call.method == 'getProfileDirectory') return '/fixture/profile';
        throw MissingPluginException();
      },
    );
    profile = await Directory.systemTemp.createTemp('pebble_facade');
    Directory('${profile.path}/db').createSync();
    File('${profile.path}/profile-id').writeAsStringSync('facade-profile-1');
    final dbPath = '${profile.path}/db/pebble.db';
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
      "('a1', 'a1@example.com', 'Alice', '', 'pop3', NULL, NULL, 1, 1, NULL, NULL, NULL)",
    );
    db.dispose();
    final store = PebbleStoreWriter.open(dbPath);
    store.insertFolder(const core_models.FolderRecord(
      id: 'inbox-a',
      accountId: 'a1',
      remoteId: 'INBOX',
      name: 'Inbox',
      role: 'inbox',
    ));
    store.insertMessage(
        const core_models.MailMessage(
          id: 'm1',
          accountId: 'a1',
          remoteId: 'r-m1',
          threadId: 't1',
          subject: 'Hello facade',
          snippet: 'Body text here',
          fromAddress: 'sender@example.com',
          fromName: 'Sender',
          bodyText: 'Body text here',
          bodyHtmlRaw: '<p>Body text here</p>',
          hasAttachments: false,
          isRead: false,
          isStarred: true,
          isDraft: false,
          date: 100,
          isDeleted: false,
          createdAt: 1,
          updatedAt: 1,
        ),
        ['inbox-a']);
    store.close();
  });

  tearDown(() async {
    await profile.delete(recursive: true);
  });

  test('bootstrap reads: accounts, namespace, folders, counts', () async {
    final accounts = await listAccountsFromProfile(profileDir: profile.path);
    expect(accounts, hasLength(1));
    expect(accounts.single.email, 'a1@example.com');
    expect(accounts.single.provider, 'pop3');

    final namespace =
        await getProfileStorageNamespace(profileDir: profile.path);
    expect(namespace, core_profile.profileStorageNamespace('facade-profile-1'));

    final folders =
        await listFoldersFromProfile(profileDir: profile.path, accountId: 'a1');
    expect(folders.single.name, 'Inbox');

    final counts = await getMailboxUnreadCountsFromProfile(
      profileDir: profile.path,
      accountId: 'a1',
    );
    expect(counts.accounts, {'a1': 1});
    expect(counts.folders, {'inbox-a': 1});
  });

  test('message page, starred page, threads and detail', () async {
    final page = await listMessagesFromProfile(
      profileDir: profile.path,
      limit: 50,
      offset: 0,
    );
    expect(page.hasMore, isFalse);
    expect(page.messages.single.id, 'm1');
    expect(page.messages.single.readerFolderId, 'inbox-a');
    expect(page.messages.single.isStarred, isTrue);

    final starred = await listStarredMessagesFromProfile(
      profileDir: profile.path,
      limit: 50,
      offset: 0,
    );
    expect(starred.messages.single.id, 'm1');

    final threads = await listThreadsFromProfile(
      profileDir: profile.path,
      limit: 50,
      offset: 0,
    );
    expect(threads.threads.single.threadId, 't1');
    expect(threads.threads.single.messageCount, 1);

    final threadMessages = await listThreadMessagesFromProfile(
      profileDir: profile.path,
      accountId: 'a1',
      threadId: 't1',
      limit: 50,
      offset: 0,
    );
    expect(threadMessages.messages.single.id, 'm1');

    final detail = await getMessageDetailFromProfile(
      profileDir: profile.path,
      accountId: 'a1',
      messageId: 'm1',
      privacyMode: MessagePrivacyMode.strict,
    );
    expect(detail, isNotNull);
    expect(detail!.subject, 'Hello facade');
    expect(detail.bodyHtml, contains('Body text here'));
    expect(detail.remoteImagesAllowed, isFalse);
    expect(detail.threadId, 't1');
  });

  test('search without an index reports it unavailable', () async {
    await expectLater(
      searchMessagesFromProfile(profileDir: profile.path, query: 'hello'),
      throwsA('Existing local search index is unavailable'),
    );
  });

  test('writable session: flags, suspend/resume, manual account', () async {
    final writable = await openWritableMailProfile(profileDir: profile.path);
    addTearDown(writable.dispose);

    final update = await writable.updateMessageFlags(
      accountId: 'a1',
      messageId: 'm1',
      isRead: true,
    );
    expect(update.isRead, isTrue);
    expect(update.unreadCount, 0);

    await writable.suspendProfileEditing();
    await expectLater(
      writable.updateMessageFlags(accountId: 'a1', messageId: 'm1', isRead: false),
      throwsA(
          'Profile editing is paused. Return to the app and retry after the other writer finishes.'),
    );
    await writable.resumeProfileEditing();
    final restored = await writable.updateMessageFlags(
      accountId: 'a1',
      messageId: 'm1',
      isRead: false,
    );
    expect(restored.unreadCount, 1);

    final added = await writable.addManualAccount(
      request: const ManualAccountRequest(
        protocol: DraftIncomingProtocol.imap,
        email: 'second@example.com',
        displayName: 'Second',
        username: 'second@example.com',
        password: 'secret',
        imapHost: 'imap.example.com',
        imapPort: 993,
        imapSecurity: DraftConnectionSecurity.tls,
        smtpHost: 'smtp.example.com',
        smtpPort: 465,
        smtpSecurity: DraftConnectionSecurity.tls,
      ),
    );
    expect(added.email, 'second@example.com');
    final accounts = await listAccountsFromProfile(profileDir: profile.path);
    expect(accounts, hasLength(2));
  });
}
