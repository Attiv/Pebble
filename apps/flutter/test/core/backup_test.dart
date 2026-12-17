import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/backup.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/passphrase.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/oauth_interactive.dart';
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

Future<(PebbleStoreWriter, CredentialStore, PebbleCrypto)> fixture(
  Directory dir,
  String name,
) async {
  final dbPath = '${dir.path}/$name.db';
  final schema = await File('FINAL_SCHEMA.sql').readAsString();
  final db = sqlite3.open(dbPath);
  for (final statement in splitSchema(schema)) {
    db.execute(statement);
  }
  db.execute('PRAGMA user_version = 20');
  db.dispose();
  final store = PebbleStoreWriter.open(dbPath);
  final crypto = PebbleCrypto.fromKeyHex('07' * 32);
  return (store, CredentialStore(store, crypto), crypto);
}

void main() {
  late Directory dir;
  late PebbleStoreWriter store;
  late CredentialStore creds;
  late PebbleCrypto crypto;
  late BackupCoreService core;
  late String accountId;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_backup');
    (store, creds, crypto) = await fixture(dir, 'main');
    core = BackupCoreService(store: store, creds: creds, crypto: crypto);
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
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  test('passphrase secrets round trip without plaintext leaks', () async {
    final secrets = BackupSecrets(accountAuth: [
      {
        'account_id': 'imap-account',
        'provider': 'imap',
        'auth_data': {
          'imap': {'password': 'imap-secret'},
          'smtp': {'password': 'smtp-secret'},
        },
      },
    ], translateConfig: '{"api_key":"deepl-secret"}');
    final blob = await encryptWithPassphrase(
      utf8.encode(jsonEncode(secrets.toJson())),
      'backup passphrase',
    );
    final serialized = jsonEncode(blob.toJson());
    expect(serialized.contains('imap-secret'), isFalse);
    expect(serialized.contains('deepl-secret'), isFalse);
    final ciphertext = [
      for (var i = 0; i < blob.ciphertextHex.length; i += 2)
        int.parse(blob.ciphertextHex.substring(i, i + 2), radix: 16),
    ];
    expect(ciphertext.sublist(0, 8),
        [0x50, 0x45, 0x42, 0x42, 0x4c, 0x45, 0x00, 0x01]);
    final decrypted = await decryptWithPassphrase(blob, 'backup passphrase');
    expect(jsonDecode(utf8.decode(decrypted)), secrets.toJson());
    await expectLater(
      decryptWithPassphrase(blob, 'wrong passphrase'),
      throwsA(anything),
    );
  });

  test('preview rejects empty and page payloads with guidance', () {
    expect(
      () => previewBackup(Uint8List(0)),
      throwsA(predicate(
          (e) => e.toString().contains('Remote WebDAV backup file is empty'))),
    );
    expect(
      () => previewBackup(utf8.encode('<html></html>')),
      throwsA(predicate(
          (e) => e.toString().contains('directory listing'))),
    );
    final v2 = utf8.encode(jsonEncode({
      'version': 2,
      'exported_at': 1,
      'accounts': [],
      'rules': [],
      'kanban_cards': [],
      'kanban_context_notes': {},
      'translate_config': null,
    }));
    expect(() => previewBackup(Uint8List.fromList(v2)),
        throwsA(isA<MailValidationError>()));
    final withSecrets = utf8.encode(jsonEncode({
      'version': 1,
      'exported_at': 1,
      'accounts': [],
      'rules': [],
      'kanban_cards': [],
      'kanban_context_notes': {},
      'translate_config': null,
      'secret_summary': {'account_auth_count': 2, 'has_translate_config': true},
      'encrypted_secrets': {'algorithm': 'aes-256-gcm'},
    }));
    final preview = previewBackup(Uint8List.fromList(withSecrets));
    expect(preview.hasEncryptedSecrets, isTrue);
    expect(preview.secretAccountCount, 2);
    expect(preview.hasTranslateSecret, isTrue);
  });

  test('export/import round trip redacts translate config', () async {
    store.insertRule(const RuleRecord(
      id: 'rule-1', name: 'Auto-archive', priority: 10,
      conditions: '{}', actions: '[]', isEnabled: true,
      createdAt: 1, updatedAt: 1,
    ));
    store.saveTranslateConfigRecord(const TranslateConfigRecord(
      id: 'active', providerType: 'deeplx',
      config: '{"endpoint":"http://localhost:1188/translate"}',
      isEnabled: true, createdAt: 1, updatedAt: 1,
    ));
    store.replaceContacts(const [
      ContactRecord(
        id: 'contact-1', displayName: 'Alice Example', notes: 'Met at conf',
        isFavorite: true,
        emails: [
          ContactEmailRecord(
            id: 'email-1', address: 'alice@example.com',
            label: 'work', isPrimary: true,
          ),
        ],
        createdAt: 1, updatedAt: 1,
      ),
    ]);
    final data = await core.buildBackupData(null);
    final payload = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
    expect(payload['version'], 3);
    expect((payload['translate_config'] as Map)['config'], '');
    final (store2, creds2, crypto2) = await fixture(dir, 'second');
    final core2 = BackupCoreService(store: store2, creds: creds2, crypto: crypto2);
    final message = await core2.restoreBackupData(data, null);
    expect(message, contains('Reconnect accounts'));
    expect(store2.listFullAccounts().single.email, 'user@example.com');
    expect(store2.listRules().single.name, 'Auto-archive');
    final contacts = store2.listAllContactsForBackup();
    expect(contacts.single.displayName, 'Alice Example');
    expect(contacts.single.emails.single.address, 'alice@example.com');
    expect(store2.getTranslateConfig(), isNull);
    final syncState = store2.getSyncStateRaw(accountId);
    expect(syncState?['needs_reauth'], isTrue);
    store2.close();
  });

  test('iPhone encrypted restore skips desktop/unbound Gmail tokens but accepts matching iOS only',() async {
    for(final (id,binding) in [('old',null),('mac','desktop'),('ios','phone')]) {
      store.insertFullAccount(FullAccountRecord(id:id,email:'$id@example.invalid',displayName:id,provider:'gmail',color:null,providerDisplayName:null,accountLabel:null,createdAt:1,updatedAt:1));
      await creds.storeAccountAuthData(id,utf8.encode(jsonEncode({'access_token':'fixture',if(binding!=null)'oauth_client_id':binding})));
    }
    final backup=await core.buildBackupData('test-passphrase');
    final (other,otherCreds,otherCrypto)=await fixture(dir,'phone');
    addTearDown(other.close);
    final target=BackupCoreService(store:other,creds:otherCreds,crypto:otherCrypto,iosGoogleClient:()=>'phone');
    await target.restoreBackupData(backup,'test-passphrase');
    for(final id in ['old','mac']){
      expect(await otherCreds.loadAccountAuthData(id),isNull);expect(other.getSyncStateRaw(id)?['needs_reauth'],isTrue);
    }
    final rebound=await VerifiedOAuthRegistration(provider:'gmail',displayName:'',accountLabel:null,identity:const OAuthMailboxIdentity(subject:'gmail:v',email:'mac@example.invalid'), credentials:StoredOAuthAuthData(accessToken:'new',oauthClientId:'phone')).save(AccountAdminService(other,otherCreds,otherCrypto),other,reconnectAccountId:'mac');
    expect(rebound.id,'mac');
    expect(other.getSyncStateRaw('mac')?['needs_reauth'],isNull);
    expect(await otherCreds.loadAccountAuthData('ios'),isNotNull);
    expect(await otherCreds.loadAccountAuthData(accountId),isNotNull,reason:'unrelated IMAP unaffected');
  });

  test('encrypted restore carries credentials and rejects retargeting',
      () async {
    final data = await core.buildBackupData('fixture-backup-key');
    expect(utf8.decode(data).contains('"password":"secret"'), isFalse);
    expect(utf8.decode(data).contains('"password": "secret"'), isFalse);
    final (store2, creds2, crypto2) = await fixture(dir, 'third');
    final core2 = BackupCoreService(store: store2, creds: creds2, crypto: crypto2);
    final message = await core2.restoreBackupData(data, 'fixture-backup-key');
    expect(message, contains('with saved credentials'));
    final restored = await creds2.loadAccountAuthData(accountId);
    final authJson = jsonDecode(utf8.decode(restored!)) as Map<String, dynamic>;
    expect((authJson['imap'] as Map)['password'], 'secret');
    // Retargeting a bound mailbox is rejected and changes nothing.
    final tampered = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
    (tampered['accounts'] as List)[0]['email'] = 'other@example.com';
    final before = store.getAuthDataCiphertext(accountId);
    await expectLater(
      core.restoreBackupData(serializeBackup(tampered), 'fixture-backup-key'),
      throwsA(isA<MailValidationError>()),
    );
    expect(store.getAuthDataCiphertext(accountId), before);
    store2.close();
  });

  test('offline WebDAV round-trip checks, uploads and previews a settings backup', () async {
    final methods = <String>[];
    late Uint8List uploaded;
    final session = BackupSessionService(
      store: store, creds: creds, core: core,
      client: MockClient((req) async {
        methods.add(req.method);
        expect(req.url.host, 'pebble.invalid');
        switch (req.method) {
          case 'PROPFIND':
            expect(req.headers['Depth'], '0');
            return http.Response('', 207);
          case 'PUT':
            expect(req.url.path, '/test/$settingsBackupFilename');
            uploaded = Uint8List.fromList(req.bodyBytes);
            return http.Response('', 201);
          case 'GET':
            expect(req.url.path, '/test/$settingsBackupFilename');
            return http.Response.bytes(uploaded, 200);
          default:
            throw StateError('Unexpected mock request');
        }
      }),
    );
    const request = WebDavRequest(url: 'https://pebble.invalid/test',
        username: 'fixture', password: 'fixture-only');
    await session.testWebdavConnection(request);
    await session.backupToWebdav(request, const BackupEncryption(includeCredentials: false));
    final downloaded = await session.downloadWebdavBackup(request);
    expect(downloaded, orderedEquals(uploaded));
    expect(session.previewSettingsBackup(downloaded).accountCount, 1);
    expect(methods, ['PROPFIND', 'PUT', 'GET']);
  });

  test('auto-backup settings validate and run on interval', () async {
    final requests = <http.BaseRequest>[];
    final session = BackupSessionService(
      store: store,
      creds: creds,
      core: core,
      client: MockClient((request) async {
        requests.add(request);
        return http.Response('', 201);
      }),
    );
    await session.saveBackupSettings(
      const WebDavRequest(
        url: 'https://dav.example.com/folder/',
        username: 'fixture',
        password: 'dav-secret',
      ),
      includeCredentials: false,
      passphrase: null,
      intervalMinutes: 60,
      enabled: true,
    );
    final saved = await session.backupSettings();
    expect(saved!.url, 'https://dav.example.com/folder');
    expect(saved.password, 'dav-secret');
    final rawConfig = store.getSecureUserDataCiphertext(autoBackupConfigKey);
    expect(rawConfig, isNotNull);
    await expectLater(
      session.saveBackupSettings(
        const WebDavRequest(
          url: 'http://dav.example.com/',
          username: 'fixture',
          password: 'dav-secret',
        ),
        includeCredentials: false,
        passphrase: null,
        intervalMinutes: 60,
        enabled: true,
      ),
      throwsA(isA<MailValidationError>()),
    );
    expect(store.getSecureUserDataCiphertext(autoBackupConfigKey), rawConfig);
    expect(await session.runDueAutoBackup(), isTrue);
    expect(requests.single.method, 'PUT');
    expect(await session.runDueAutoBackup(), isFalse);
    await session.deleteBackupSettings();
    expect(await session.backupSettings(), isNull);
  });
}
