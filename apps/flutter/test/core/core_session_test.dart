import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:pebble/src/core/access.dart';
import 'package:pebble/src/core/core_session.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/store_write.dart';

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
  late Directory profile;
  late String dbPath;

  setUp(() async {
    profile = await Directory.systemTemp.createTemp('pebble_core_session');
    Directory('${profile.path}/db').createSync();
    dbPath = '${profile.path}/db/pebble.db';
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
    final store = PebbleStoreWriter.open(dbPath);
    store.insertFolder(const FolderRecord(
      id: 'inbox-a',
      accountId: 'a1',
      remoteId: 'INBOX',
      name: 'Inbox',
      role: 'inbox',
    ));
    store.insertMessage(
        const MailMessage(
          id: 'm1',
          accountId: 'a1',
          remoteId: 'r-m1',
          subject: 'Hi',
          snippet: '',
          fromAddress: 'sender@example.com',
          fromName: '',
          bodyText: '',
          bodyHtmlRaw: '',
          hasAttachments: false,
          isRead: false,
          isStarred: false,
          isDraft: false,
          date: 100,
          isDeleted: false,
          createdAt: 1,
          updatedAt: 1,
        ),
        ['inbox-a']);
    final now = PebbleStoreWriter.nowSeconds();
    store.snoozeMessage(SnoozedMessageRecord(
      messageId: 'm1',
      snoozedAt: now - 10,
      unsnoozedAt: now - 1,
      returnTo: 'inbox-a',
    ));
    store.close();
  });

  tearDown(() async {
    await profile.delete(recursive: true);
  });

  test('pass wakes due snoozes and completes', () async {
    final outcome = await runUnattendedMaintenancePass(
      profileDir: profile.path,
      dekHex: dekHex,
    );
    expect(outcome.deferred, isFalse);
    expect(outcome.report!.wokenSnoozes, 1);
    expect(outcome.report!.tokenRenewed, isFalse);
    expect(outcome.report!.backupRan, isFalse);
    final store = PebbleStoreWriter.open(dbPath);
    expect(store.getSnoozedMessage('m1'), isNull);
    store.close();
  });

  test('busy writer lease defers the pass', () async {
    final guard = await ProfileWriterGuard.tryAcquire(profile.path);
    expect(guard, isNotNull);
    final outcome = await runUnattendedMaintenancePass(
      profileDir: profile.path,
      dekHex: dekHex,
    );
    expect(outcome.deferred, isTrue);
    expect(outcome.report, isNull);
    await guard!.release();
  });

  test('missing database is an error, not a deferral', () async {
    final empty = await Directory.systemTemp.createTemp('pebble_no_db');
    addTearDown(() => empty.delete(recursive: true));
    await expectLater(
      runUnattendedMaintenancePass(profileDir: empty.path, dekHex: dekHex),
      throwsA(predicate((Object? e) =>
          e is StateError &&
          e.message ==
              'An existing profile is required for background maintenance.')),
    );
  });

  test('bad DEK surfaces as an open failure', () async {
    await expectLater(
      runUnattendedMaintenancePass(profileDir: profile.path, dekHex: 'nope'),
      throwsA(predicate((Object? e) =>
          e is StateError &&
          e.message == 'Background maintenance could not open this profile.')),
    );
  });

  test('assembled session serves the push settings face', () async {
    final store = PebbleStoreWriter.open(dbPath);
    final session = assembleCoreSession(
      profileDir: profile.path,
      store: store,
      crypto: PebbleCrypto.fromKeyHex(dekHex),
    );
    final settings = await session.push.pushSettings();
    expect(settings, isNotNull);
    session.close();
  });
}
