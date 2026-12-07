import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/network_proxy.dart';
import 'package:pebble/src/core/oauth.dart';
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

AddAccountRequest manualRequest({String email = 'user@example.com', String security = 'tls', bool allowPlaintext = false}) =>
    AddAccountRequest(
      email: email,
      displayName: 'User',
      provider: 'imap',
      imapHost: 'imap.example.com',
      imapPort: 993,
      smtpHost: 'smtp.example.com',
      smtpPort: 465,
      username: '',
      password: 'secret',
      imapSecurity: security,
      smtpSecurity: 'tls',
      allowPlaintext: allowPlaintext,
    );

void main() {
  late Directory dir;
  late PebbleStoreWriter store;
  late CredentialStore creds;
  late PebbleCrypto crypto;
  late AccountAdminService admin;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_accounts');
    final dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.dispose();
    store = PebbleStoreWriter.open(dbPath);
    crypto = PebbleCrypto.fromKeyHex('07' * 32);
    creds = CredentialStore(store, crypto);
    admin = AccountAdminService(store, creds, crypto);
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  Future<Map<String, dynamic>> authJson(String accountId) async {
    final bytes = await creds.loadAccountAuthData(accountId);
    return jsonDecode(utf8.decode(bytes!)) as Map<String, dynamic>;
  }

  test('addAccount stores encrypted credentials and sync state', () async {
    final account = await admin.addAccount(manualRequest());
    expect(account.color, '#0ea5e9');
    expect(account.provider, 'imap');
    final auth = await authJson(account.id);
    expect(auth['imap']['host'], 'imap.example.com');
    expect(auth['imap']['username'], 'user@example.com');
    expect(auth['imap']['security'], 'tls');
    expect(auth['smtp']['port'], 465);
    expect(auth.containsKey('proxy_mode'), isFalse);
    final sync = store.getSyncStateRaw(account.id)!;
    expect(sync['provider'], 'imap');
    expect(sync['selected_imap_folder_remote_ids'], isEmpty);
    final second = await admin.addAccount(manualRequest(email: 'two@example.com'));
    expect(second.color, '#22c55e');
  });

  test('addAccount rejects remote plaintext without opt-in', () async {
    await expectLater(
      admin.addAccount(manualRequest(security: 'plain')),
      throwsA(isA<MailValidationError>()),
    );
    final ok = await admin.addAccount(manualRequest(security: 'plain', allowPlaintext: true));
    expect(ok.provider, 'imap');
  });

  test('updateAccount metadata-only path sets and clears the label', () async {
    final account = await admin.addAccount(manualRequest());
    await admin.updateAccount(
      account.id,
      const UpdateAccountRequest(
        email: 'user@example.com', displayName: 'Renamed', accountLabel: '  Work  ',
      ),
    );
    var saved = store.getFullAccount(account.id)!;
    expect(saved.displayName, 'Renamed');
    expect(saved.accountLabel, 'Work');
    await admin.updateAccount(
      account.id,
      const UpdateAccountRequest(
        email: 'user@example.com', displayName: 'Renamed', accountLabel: '   ',
      ),
    );
    saved = store.getFullAccount(account.id)!;
    expect(saved.accountLabel, isNull);
  });

  test('credential edits preserve sibling keys in the auth blob', () async {
    final account = await admin.addAccount(manualRequest());
    // Seed a sibling xoauth2 section the credential editor must keep.
    final original = await authJson(account.id);
    original['xoauth2'] = {'refresh_token': 'keep-me'};
    await creds.storeAccountAuthData(account.id, utf8.encode(jsonEncode(original)));
    await admin.updateAccount(
      account.id,
      const UpdateAccountRequest(
        email: 'user@example.com',
        displayName: 'User',
        imapHost: 'imap2.example.com',
        password: 'new-secret',
      ),
    );
    final auth = await authJson(account.id);
    expect(auth['imap']['host'], 'imap2.example.com');
    expect(auth['imap']['password'], 'new-secret');
    expect(auth['smtp']['password'], 'new-secret');
    expect(auth['xoauth2']['refresh_token'], 'keep-me');
  });

  test('replaceManualPassword changes only the selected slot', () async {
    final account = await admin.addAccount(manualRequest());
    await admin.replaceManualPassword(account.id, ManualPasswordSlot.smtp, 'smtp-only');
    final auth = await authJson(account.id);
    expect(auth['smtp']['password'], 'smtp-only');
    expect(auth['imap']['password'], 'secret');
    await expectLater(
      admin.replaceManualPassword(account.id, ManualPasswordSlot.incoming, 'eyJtoken'),
      throwsA(isA<MailValidationError>()),
    );
    final plain = await admin.addAccount(manualRequest(
      email: 'plain@example.com', security: 'plain', allowPlaintext: true,
    ));
    await expectLater(
      admin.replaceManualPassword(plain.id, ManualPasswordSlot.incoming, 'whatever1'),
      throwsA(isA<MailValidationError>()),
    );
  });

  test('proxy setting round trip and provider guard', () async {
    final account = await admin.addAccount(manualRequest());
    await admin.updateAccountProxySetting(
      account.id, AccountProxyMode.custom, 'proxy.example.com', 8080,
    );
    final setting = await admin.getAccountProxySetting(account.id);
    expect(setting.mode, AccountProxyMode.custom);
    expect(setting.proxy?.host, 'proxy.example.com');
    await admin.updateAccountProxySetting(account.id, AccountProxyMode.inherit, null, null);
    final cleared = await admin.getAccountProxySetting(account.id);
    expect(cleared.mode, AccountProxyMode.inherit);
    expect(cleared.proxy, isNull);
  });

  test('color compare-exchange and expected deletion', () async {
    final account = await admin.addAccount(manualRequest());
    final updated = admin.updateAccountColor(account.id, 'user@example.com', '#0ea5e9', '#f59e0b');
    expect(updated.color, '#f59e0b');
    expect(
      () => admin.updateAccountColor(account.id, 'user@example.com', '#0ea5e9', '#22c55e'),
      throwsA(isA<MailValidationError>()),
    );
    expect(
      () => admin.deleteAccountExpected(account.id, 'other@example.com'),
      throwsA(isA<MailValidationError>()),
    );
    expect(admin.deleteAccountExpected(account.id, 'user@example.com'), isEmpty);
    expect(store.getFullAccount(account.id), isNull);
    expect(admin.deleteAccountExpected('missing', 'x@example.com'), isEmpty);
  });

  group('oauth identity', () {
    late FullAccountRecord gmail;
    late OAuthIdentityService identityService;
    OAuthMailboxIdentity fetched = const OAuthMailboxIdentity(
      subject: 'gmail:sub-1', email: 'user@gmail.com', displayName: 'Verified Name',
    );

    setUp(() async {
      gmail = FullAccountRecord(
        id: 'g1',
        email: 'user@gmail.com',
        displayName: 'User',
        color: '#0ea5e9',
        provider: 'gmail',
        createdAt: 1,
        updatedAt: 1,
        accountLabel: null,
        providerDisplayName: null,
      );
      await admin.createOAuthAccount(
        gmail,
        const OAuthMailboxIdentity(
          subject: 'gmail:sub-1', email: 'user@gmail.com', displayName: 'Verified Name',
        ),
        StoredOAuthAuthData(accessToken: 'token-1'),
      );
      identityService = OAuthIdentityService(
        store,
        OAuthService(creds),
        loadConfig: (_) => throw StateError('no refresh expected'),
        fetcher: (_, __) async => fetched,
      );
    });

    test('preview then apply binds the verified identity', () async {
      final preview = await identityService.previewOAuthIdentity('g1');
      expect(preview.previousEmail, 'user@gmail.com');
      final applied = await identityService.applyOAuthIdentity(preview);
      expect(applied.providerDisplayName, 'Verified Name');
    });

    test('apply rejects a mailbox that changed since the preview', () async {
      final preview = await identityService.previewOAuthIdentity('g1');
      fetched = const OAuthMailboxIdentity(
        subject: 'gmail:sub-2', email: 'user@gmail.com', displayName: 'Other',
      );
      await expectLater(
        identityService.applyOAuthIdentity(preview),
        throwsA(isA<MailValidationError>()),
      );
    });

    test('a bound subject cannot be rebound to another mailbox', () async {
      fetched = const OAuthMailboxIdentity(
        subject: 'gmail:sub-1', email: 'user@gmail.com', displayName: 'Verified Name',
      );
      final preview = await identityService.previewOAuthIdentity('g1');
      await identityService.applyOAuthIdentity(preview);
      fetched = const OAuthMailboxIdentity(
        subject: 'gmail:sub-9', email: 'user@gmail.com', displayName: 'Nope',
      );
      final second = await identityService.previewOAuthIdentity('g1');
      await expectLater(
        identityService.applyOAuthIdentity(second),
        throwsA(isA<MailValidationError>()),
      );
    });
  });
}
