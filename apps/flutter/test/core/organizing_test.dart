import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/flags.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/organizing.dart';
import 'package:pebble/src/core/raw_message.dart';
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

void main() {
  late Directory dir;
  late String dbPath;
  late PebbleStoreWriter store;
  late OrganizingService service;

  const scope = MessageWriteScope(accountId: 'a1', messageId: 'm1');

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_organizing');
    dbPath = '${dir.path}/pebble.db';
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
    store.insertMessage(const MailMessage(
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
    ), ['inbox-a']);
    service = OrganizingService(store);
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  test('label change validates the name and round-trips', () {
    service.changeMessageLabel(scope, '  news  ', true);
    expect(service.messageOrganization(scope).labels.map((l) => l.name), ['news']);
    expect(
      () => service.changeMessageLabel(scope, '   ', true),
      throwsA(isA<MailValidationError>()),
    );
    expect(
      () => service.changeMessageLabel(scope, 'x' * 129, true),
      throwsA(isA<MailValidationError>()),
    );
    service.changeMessageLabel(scope, 'news', false);
    expect(service.messageOrganization(scope).labels, isEmpty);
  });

  test('snooze records the scope folder and wakes when due', () {
    final now = PebbleStoreWriter.nowSeconds();
    expect(
      () => service.setMessageSnooze(scope, now - 5),
      throwsA(isA<MailValidationError>()),
    );
    service.setMessageSnooze(scope, now + 3600);
    final org = service.messageOrganization(scope);
    expect(org.snoozedUntil, now + 3600);
    expect(store.getSnoozedMessage('m1')!.returnTo, 'inbox-a');
    expect(service.wakeDueSnoozes(), 0);
    // Force the snooze due and wake it.
    store.snoozeMessage(SnoozedMessageRecord(
      messageId: 'm1', snoozedAt: now - 10, unsnoozedAt: now - 1, returnTo: 'inbox-a',
    ));
    expect(service.wakeDueSnoozes(), 1);
    expect(store.getSnoozedMessage('m1'), isNull);
    service.setMessageSnooze(scope, null);
  });

  test('sender trust: strongest wins, one row per address, removal', () {
    service.trustMessageSender(scope, 'images');
    expect(service.messageOrganization(scope).senderTrust, 'images');
    // Trusting from a second account keeps one row for the address.
    store.trustSender(const TrustedSenderRecord(
      accountId: 'a1', email: 'sender@example.com', trustType: 'all', createdAt: 1,
    ));
    expect(service.trustedSenders(), hasLength(1));
    expect(service.messageOrganization(scope).senderTrust, 'all');
    service.trustMessageSender(scope, null);
    expect(service.messageOrganization(scope).senderTrust, isNull);
    expect(
      () => service.removeSenderTrust('bad\u0001@example.com'),
      throwsA(isA<MailValidationError>()),
    );
  });
}
