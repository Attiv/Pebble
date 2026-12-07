import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/profile_settings.dart';
import 'package:pebble/src/core/raw_message.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:pebble/src/core/user_data.dart';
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
  late CredentialStore creds;
  late UserDataService userData;
  late ProfileSettingsService settings;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_userdata');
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
    creds = CredentialStore(store, PebbleCrypto.fromKeyHex('09' * 32));
    userData = UserDataService(creds);
    settings = ProfileSettingsService(store, creds);
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  group('templates', () {
    test('save trims the name, dedupes by content, updates, deletes', () async {
      const request = SaveEmailTemplateRequest(
        name: '  Greeting  ',
        subject: 'Hi',
        body: '<p>Hello</p>',
        deduplicateByContent: true,
      );
      final saved = await userData.saveTemplate(request);
      expect(saved.name, 'Greeting');
      final dupe = await userData.saveTemplate(request);
      expect(dupe.id, saved.id);
      expect(await userData.listTemplates(), hasLength(1));
      final updated = await userData.updateTemplate(
        saved.id,
        const SaveEmailTemplateRequest(name: 'Greeting 2', subject: 'Hi', body: 'x'),
      );
      expect(updated.createdAt, saved.createdAt);
      expect(updated.name, 'Greeting 2');
      await userData.deleteTemplate(saved.id);
      expect(await userData.listTemplates(), isEmpty);
      expect(await creds.loadSecureUserData(emailTemplatesKey), isNull);
    });

    test('empty names and missing templates are validation errors', () async {
      await expectLater(
        userData.saveTemplate(
          const SaveEmailTemplateRequest(name: '   ', subject: '', body: ''),
        ),
        throwsA(isA<MailValidationError>()),
      );
      await expectLater(
        userData.updateTemplate(
          'missing',
          const SaveEmailTemplateRequest(name: 'x', subject: '', body: ''),
        ),
        throwsA(isA<MailValidationError>()),
      );
    });
  });

  group('signatures', () {
    test('content round trip; html only while the text matches', () async {
      await userData.setSignatureContent('a1', 'Regards', '<b>Regards</b>');
      var content = await userData.getSignatureContent('a1');
      expect(content.bodyText, 'Regards');
      expect(content.bodyHtml, '<b>Regards</b>');
      await userData.setSignature('a1', 'Other');
      content = await userData.getSignatureContent('a1');
      expect(content.bodyText, 'Other');
      expect(content.bodyHtml, isNull);
    });

    test('cleared signatures stay cleared for legacy migration', () async {
      await userData.setSignature('a1', '');
      expect(await userData.migrateSignatureIfAbsent('a1', 'Legacy'), '');
      expect(await userData.migrateSignatureIfAbsent('a2', 'Legacy'), 'Legacy');
      expect(await userData.getSignature('a2'), 'Legacy');
    });

    test('template body helpers', () {
      expect(templateBodyFromText('a<b>&\nnext'), '<pre>a&lt;b&gt;&amp;<br>next</pre>');
      const template = EmailTemplate(
        id: 't', name: 'n', subject: '', body: '<p>Hello <b>world</b></p>',
        bodyText: null, createdAt: 0,
      );
      expect(templateBodyText(template).toLowerCase(), contains('hello'));
    });
  });

  group('profile settings', () {
    const conditions =
        '{"operator":"and","conditions":[{"field":"from","op":"contains","value":"news"}]}';

    test('rule save/edit/delete with optimistic concurrency', () {
      final created = settings.saveMailRule(
        name: ' News ',
        priority: 1,
        conditions: conditions,
        actions: '[{"type":"MarkRead"}]',
        isEnabled: true,
      );
      expect(created.name, 'News');
      final edited = settings.saveMailRule(
        expected: created,
        name: 'News v2',
        priority: 1,
        conditions: conditions,
        actions: '[{"type":"MarkRead"}]',
        isEnabled: true,
      );
      expect(edited.id, created.id);
      expect(edited.createdAt, created.createdAt);
      // The stale copy no longer matches the stored row.
      expect(
        () => settings.deleteMailRule(created),
        throwsA(isA<MailValidationError>()),
      );
      settings.deleteMailRule(edited);
      expect(store.listRules(), isEmpty);
    });

    test('rule validation rejects bad payloads and unknown folders', () {
      expect(
        () => settings.saveMailRule(
          name: 'x', priority: 1, conditions: 'nope',
          actions: '[{"type":"MarkRead"}]', isEnabled: true,
        ),
        throwsA(isA<MailValidationError>()),
      );
      expect(
        () => settings.saveMailRule(
          name: 'x', priority: 1, conditions: conditions,
          actions: '[{"type":"MoveToFolder","value":"missing-folder"}]',
          isEnabled: true,
        ),
        throwsA(isA<MailValidationError>()),
      );
    });

    test('global proxy parts validation and round trip', () async {
      await expectLater(
        settings.updateGlobalProxy('proxy.example.com', null),
        throwsA(isA<StateError>()),
      );
      await settings.updateGlobalProxy(' proxy.example.com ', 8080);
      var snapshot = await settings.profileSettings();
      expect(snapshot.proxy?.host, 'proxy.example.com');
      expect(snapshot.proxy?.port, 8080);
      await settings.updateGlobalProxy(null, null);
      snapshot = await settings.profileSettings();
      expect(snapshot.proxy, isNull);
    });

    test('dismiss failed operations validates the account', () {
      expect(
        () => settings.dismissFailedOperations(accountId: 'nope'),
        throwsA(isA<MailValidationError>()),
      );
      expect(settings.dismissFailedOperations(accountId: 'a1'), 0);
    });
  });
}
