import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/contacts.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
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

ContactInput input(String name, String address, {bool favorite = false}) =>
    ContactInput(
      displayName: name,
      isFavorite: favorite,
      emails: [
        ContactEmailInput(address: address, label: 'work', isPrimary: true),
      ],
    );

void main() {
  late Directory dir;
  late PebbleStoreWriter store;
  late ContactsService contacts;
  late String accountId;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_contacts');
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
      email: 'me@example.com',
      displayName: 'Me',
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
    contacts = ContactsService(store);
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  test('contact CRUD validates and enforces optimistic concurrency', () {
    expect(
      () => store.saveContact(input('Bad', 'not-an-email')),
      throwsA(isA<MailValidationError>()),
    );
    expect(
      () => store.saveContact(const ContactInput(
        displayName: 'NoPrimary',
        emails: [
          ContactEmailInput(address: 'a@example.com', isPrimary: false),
        ],
      )),
      throwsA(isA<MailValidationError>()),
    );
    final saved = contacts.saveContact(null, input('Alice', 'alice@example.com'));
    expect(saved.emails.single.address, 'alice@example.com');
    expect(store.getContactByEmail('ALICE@example.com')?.id, saved.id);
    // A stale snapshot cannot edit.
    final edited = ContactInput(
      id: saved.id,
      displayName: 'Alice Cooper',
      emails: saved.emails
          .map((e) => ContactEmailInput(
              id: e.id, address: e.address, label: e.label, isPrimary: e.isPrimary))
          .toList(),
    );
    final updated = contacts.saveContact(saved, edited);
    expect(updated.displayName, 'Alice Cooper');
    expect(updated.createdAt, saved.createdAt);
    expect(
      () => contacts.saveContact(saved, edited),
      throwsA(isA<MailValidationError>()),
    );
    final fav = contacts.setContactFavorite(updated, true);
    expect(fav.isFavorite, isTrue);
    contacts.deleteContact(fav, false);
    expect(store.getContact(saved.id), isNull);
  });

  test('suggestions rank saved favorites first and honor suppression', () {
    contacts.saveContact(null, input('Fav', 'fav@example.com', favorite: true));
    contacts.saveContact(null, input('Plain', 'plain@example.com'));
    MailMessage msg(String id, String from, int date) => MailMessage(
          id: id, accountId: accountId, remoteId: id, subject: '', snippet: '',
          fromAddress: from, fromName: '', bodyText: '', bodyHtmlRaw: '',
          hasAttachments: false, isRead: true, isStarred: false,
          isDraft: false, date: date, isDeleted: false,
          createdAt: date, updatedAt: date,
          toList: const [EmailAddress(address: 'recent@example.com')],
        );
    store.insertMessage(msg('m1', 'fav@example.com', 300), const []);
    store.insertMessage(msg('m2', 'recent@example.com', 200), const []);
    var suggestions = contacts.searchContactSuggestions(accountId, '');
    expect(suggestions.first.address, 'fav@example.com');
    expect(suggestions.first.source, 'saved');
    expect(suggestions.first.lastInteractionAt, 300);
    final recentOnes =
        suggestions.where((s) => s.address == 'recent@example.com');
    expect(recentOnes.single.source, 'recent');
    contacts.suppressContactSuggestion(accountId, 'recent@example.com');
    suggestions = contacts.searchContactSuggestions(accountId, '');
    expect(
      suggestions.where((s) => s.address == 'recent@example.com'),
      isEmpty,
    );
    // The account's own address never appears.
    store.insertMessage(msg('m3', 'me@example.com', 400), const []);
    suggestions = contacts.searchContactSuggestions(accountId, '');
    expect(suggestions.where((s) => s.address == 'me@example.com'), isEmpty);
  });

  test('vCard export/import round trip with folding and escapes', () {
    const card = 'BEGIN:VCARD\r\n'
        'VERSION:3.0\r\n'
        'FN:张三\r\n'
        'EMAIL;TYPE=WORK,PREF:Zhang.San@example.com\r\n'
        'EMAIL;TYPE=HOME:zhang@example.net\r\n'
        'NOTE:第一行\\n第二行\\,有逗号\\;有分号并且很\r\n'
        ' 长\r\n'
        'END:VCARD\r\n';
    final result = contacts.importContactsVcard(card);
    expect(result.created, 1);
    expect(result.invalid, 0);
    final saved = store.getContactByEmail('zhang.san@example.com')!;
    expect(saved.displayName, '张三');
    expect(saved.emails.length, 2);
    expect(saved.emails.first.label, 'work');
    expect(saved.emails.first.isPrimary, isTrue);
    expect(saved.notes, contains('有分号并且很长'));
    // Re-importing the same card is a no-op skip.
    final again = contacts.importContactsVcard(card);
    expect(again.skipped, 1);
    // Export produces a parseable card.
    final exported = contacts.exportContactsVcard();
    expect(exported, contains('VERSION:3.0'));
    expect(exported, contains('Zhang.San@example.com'));
    final reimported = contacts.importContactsVcard(exported);
    expect(reimported.skipped, 1);
    // vCard 4.0 is rejected per card.
    final v4 = contacts.importContactsVcard(
        'BEGIN:VCARD\nVERSION:4.0\nFN:X\nEMAIL:x@example.com\nEND:VCARD\n');
    expect(v4.invalid, 1);
    expect(v4.errors.single, contains('Only vCard 3.0 is supported'));
    // Oversize files are rejected wholesale.
    expect(
      () => contacts.importContactsVcard('x' * (5 * 1024 * 1024 + 1)),
      throwsA(isA<MailValidationError>()),
    );
    expect(jsonEncode(saved.toJson()), contains('zhang@example.net'));
  });
}
