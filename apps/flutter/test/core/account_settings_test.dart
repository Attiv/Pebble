import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/account_settings.dart';
import 'package:pebble/src/core/connector.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/network_proxy.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/pending.dart';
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
  late CredentialStore creds;
  late PebbleCrypto crypto;
  late AccountAdminService admin;
  late ManualSettingsService settings;
  late FullAccountRecord account;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_settings');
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
    settings = ManualSettingsService(store, creds, crypto);
    account = await admin.addAccount(AddAccountRequest(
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
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  Future<Map<String, dynamic>> authJson(String accountId) async {
    final bytes = await creds.loadAccountAuthData(accountId);
    return jsonDecode(utf8.decode(bytes!)) as Map<String, dynamic>;
  }

  test('manual incoming settings read, update, and CAS guards', () async {
    final current = await settings.getManualIncomingSettings(account.id);
    expect(current.host, 'imap.example.com');
    expect(current.port, 993);
    expect(current.username, 'user@example.com');
    expect(current.security, ImapSecurity.tls);

    final moved = ManualIncomingSettings(
      host: current.host,
      port: 143,
      username: current.username,
      security: ImapSecurity.startTls,
    );
    await settings.updateManualIncomingSettings(
        account.id, current, moved, 'new-secret');
    final after = await settings.getManualIncomingSettings(account.id);
    expect(after.port, 143);
    expect(after.security, ImapSecurity.startTls);
    final auth = await authJson(account.id);
    expect(auth['imap']['password'], 'new-secret');
    expect(auth['imap'].containsKey('use_tls'), isFalse);
    // The SMTP slot is untouched by incoming edits.
    expect(auth['smtp']['password'], 'secret');

    // Host is identity for incoming settings and cannot change.
    await expectLater(
      settings.updateManualIncomingSettings(
        account.id,
        after,
        ManualIncomingSettings(
          host: 'other.example.com',
          port: 143,
          username: after.username,
          security: ImapSecurity.startTls,
        ),
        'pw',
      ),
      throwsA(isA<MailValidationError>()),
    );
    // A stale editor snapshot is rejected.
    await expectLater(
      settings.updateManualIncomingSettings(
          account.id, current, moved, 'pw'),
      throwsA(predicate((e) =>
          e is MailValidationError &&
          e.message.contains('reopen the editor'))),
    );
    // Token-shaped and empty passwords are rejected.
    await expectLater(
      settings.updateManualIncomingSettings(
          account.id, after, moved, 'eyJhbGciOiJIUzI1NiJ9.payload.sig'),
      throwsA(isA<MailValidationError>()),
    );
    await expectLater(
      settings.updateManualIncomingSettings(account.id, after, moved, ''),
      throwsA(isA<MailValidationError>()),
    );
    // Plain security is rejected for new settings.
    await expectLater(
      settings.updateManualIncomingSettings(
        account.id,
        after,
        ManualIncomingSettings(
          host: after.host,
          port: 143,
          username: after.username,
          security: ImapSecurity.plain,
        ),
        'pw',
      ),
      throwsA(isA<MailValidationError>()),
    );
  });

  test('manual smtp settings retarget smtp only', () async {
    final current = await settings.getManualSmtpSettings(account.id);
    expect(current.host, 'smtp.example.com');
    expect(current.port, 465);
    final moved = ManualSmtpSettings(
      host: 'relay.example.com',
      port: 587,
      username: 'relay-user',
      security: ImapSecurity.startTls,
    );
    await settings.updateManualSmtpSettings(
        account.id, current, moved, 'smtp-secret');
    final after = await settings.getManualSmtpSettings(account.id);
    expect(after, moved);
    final auth = await authJson(account.id);
    expect(auth['smtp']['password'], 'smtp-secret');
    expect(auth['imap']['host'], 'imap.example.com');
    expect(auth['imap']['password'], 'secret');
  });

  test('oauth proxy setting round trip and guards', () async {
    final gmail = FullAccountRecord(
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
          subject: 'gmail:sub-1', email: 'user@gmail.com'),
      StoredOAuthAuthData(accessToken: 'token-1'),
    );
    final service = OAuthProxyService(store, crypto, OAuthService(creds));
    final initial = await service.getOAuthAccountProxySetting('g1');
    expect(initial.mode, AccountProxyMode.inherit);
    expect(initial.proxy, isNull);

    await service.updateOAuthAccountProxySetting(
        'g1', AccountProxyMode.custom, 'proxy.example.com', 8080);
    final custom = await service.getOAuthAccountProxySetting('g1');
    expect(custom.mode, AccountProxyMode.custom);
    expect(custom.proxy, const HttpProxyConfig(host: 'proxy.example.com', port: 8080));
    var auth = await authJson('g1');
    expect(auth['proxy_mode'], 'custom');
    expect(auth['access_token'], 'token-1');

    await service.updateOAuthAccountProxySetting(
        'g1', AccountProxyMode.inherit, null, null);
    auth = await authJson('g1');
    expect(auth.containsKey('proxy_mode'), isFalse);
    expect(auth.containsKey('proxy'), isFalse);

    // Custom without a complete proxy is rejected.
    await expectLater(
      service.updateOAuthAccountProxySetting(
          'g1', AccountProxyMode.custom, 'proxy.example.com', null),
      throwsA(isA<StateError>()),
    );
    // Manual accounts and missing accounts are rejected.
    await expectLater(service.getOAuthAccountProxySetting(account.id),
        throwsA(isA<UnsupportedProviderError>()));
    await expectLater(service.getOAuthAccountProxySetting('missing'),
        throwsA(isA<StateError>()));
  });

  test('connection test validation paths need no network', () async {
    final connector = PebbleMailConnector(
      creds: creds,
      oauth: OAuthService(creds),
      xoauth2: XOAuth2Service(creds),
      configFor: (_) => throw StateError('no oauth config'),
    );
    final service = ConnectionTestService(store, creds, connector);
    // Plain IMAP to a remote host without opt-in is rejected.
    await expectLater(
      service.testImapConnection(const TestConnectionRequest(
        host: 'imap.example.com',
        port: 143,
        security: ImapSecurity.plain,
      )),
      throwsA(isA<MailValidationError>()),
    );
    // POP3 tests require credentials.
    await expectLater(
      service.testPop3Connection(const TestPop3ConnectionRequest(
        host: 'pop.example.com',
        port: 995,
        security: ImapSecurity.tls,
      )),
      throwsA(predicate((e) =>
          e is MailValidationError &&
          e.message.contains('username and password are required'))),
    );
    await expectLater(service.testAccountConnection('missing'),
        throwsA(isA<StateError>()));
  });

  test('imap diagnostic against a local plain server', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sub = server.listen((socket) {
      socket.write('* OK Fake IMAP ready\r\n');
      socket.listen((_) {}, onDone: () => socket.destroy());
    });
    try {
      final report = await imapTestConnection(ImapConfig(
        host: '127.0.0.1',
        port: server.port,
        username: '',
        password: '',
        security: ImapSecurity.plain,
      ));
      expect(report, contains('TCP direct to 127.0.0.1:${server.port}'));
      expect(report, contains('Plain greeting'));
      expect(report, contains('* OK Fake IMAP ready'));
      expect(report, endsWith('Connection test: PASSED'));
    } finally {
      await sub.cancel();
      await server.close();
    }
  });
}
