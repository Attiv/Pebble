import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/credentials.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/network_proxy.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/raw_message.dart';
import 'package:pebble/src/core/pop3_provider.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:pebble/src/core/xoauth2.dart';
import 'package:sqlite3/sqlite3.dart';

List<String> splitSchema(String sql) {
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in sql.split('\n')) {
    if (line.trimLeft().startsWith('--')) continue;
    buffer.writeln(line);
    final trimmed = line.trimRight();
    if (trimmed.toUpperCase().startsWith('CREATE TRIGGER')) inTrigger = true;
    if (trimmed.endsWith(';')) {
      if (inTrigger && !trimmed.toUpperCase().endsWith('END;')) continue;
      inTrigger = false;
      statements.add(buffer.toString());
      buffer.clear();
    }
  }
  final rest = buffer.toString().trim();
  if (rest.isNotEmpty) statements.add(rest);
  return statements;
}

Map<String, dynamic> configJson() => {
      'host': 'mail.example.invalid',
      'port': 993,
      'username': 'fixture',
      'password': 'fixture secret',
      'security': 'starttls',
      'accept_invalid_certs': true,
    };

class Fixture {
  late final Directory dir;
  late final PebbleStoreWriter store;
  late final PebbleCrypto crypto;
  late final CredentialStore creds;

  Future<void> setUp() async {
    dir = await Directory.systemTemp.createTemp('pebble_credentials_test');
    final dbPath = '${dir.path}/pebble.db';
    final db = sqlite3.open(dbPath);
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    for (final statement in splitSchema(schema)) {
      if (statement.trim().isEmpty) continue;
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.execute(
      'INSERT INTO accounts (id, email, display_name, provider, created_at, updated_at) '
      "VALUES ('account', 'account@example.invalid', 'account', 'imap', 1, 1), "
      "('other', 'other@example.invalid', 'other', 'imap', 1, 1)",
    );
    db.dispose();
    store = PebbleStoreWriter.open(dbPath);
    crypto = PebbleCrypto.fromKeyHex('09' * 32);
    creds = CredentialStore(store, crypto);
  }

  Future<void> tearDown() async {
    try {
      store.close();
    } catch (_) {}
    await dir.delete(recursive: true);
  }

  Future<void> saveAuth(Map<String, dynamic> auth) =>
      creds.storeAccountAuthData('account', utf8.encode(jsonEncode(auth)));

  void rawExec(String sql, List<Object?> params) {
    final db = sqlite3.open('${dir.path}/pebble.db');
    db.execute(sql, params);
    db.dispose();
  }
}

void main() {
  late Fixture fx;
  setUp(() async {
    fx = Fixture();
    await fx.setUp();
  });
  tearDown(() async => fx.tearDown());

  group('credentials', () {
    test('flat and wrapped encrypted configs preserve settings', () async {
      for (final wrapped in [false, true]) {
        final auth = wrapped
            ? {
                'imap': configJson(),
                'smtp': {'password': 'separate SMTP secret'},
                'xoauth2': {'refresh_token': 'separate refresh secret'},
              }
            : configJson();
        await fx.saveAuth(auth);
        final before = fx.store.getAuthDataCiphertext('account');
        final imap = await loadImapConfig(fx.creds, 'account');
        final pop3 = await loadPop3Config(fx.creds, 'account');
        for (final (host, port, username, password, acceptInvalid) in [
          (imap.host, imap.port, imap.username, imap.password, imap.acceptInvalidCerts),
          (pop3.host, pop3.port, pop3.username, pop3.password, pop3.acceptInvalidCerts),
        ]) {
          expect(host, 'mail.example.invalid');
          expect(port, 993);
          expect(username, 'fixture');
          expect(password, 'fixture secret');
          expect(acceptInvalid, isTrue);
        }
        expect(imap.security, ImapSecurity.startTls);
        expect(pop3.security, Pop3Security.startTls);
        expect(fx.store.getAuthDataCiphertext('account'), before);
        expect(fx.store.getAuthDataCiphertext('other'), isNull);
      }
    });

    test('proxy modes keep legacy precedence', () async {
      await setGlobalProxy(
        fx.creds,
        const HttpProxyConfig(host: '127.0.0.1', port: 1080),
      );
      final cases = <(String?, bool, int?)>[
        (null, false, 1080),
        (null, true, 1081),
        ('inherit', true, 1081),
        ('disabled', true, null),
        ('custom', true, 1081),
        ('custom', false, null),
        ('unknown-legacy-value', false, 1080),
      ];
      for (final (mode, accountProxy, expectedPort) in cases) {
        final imapJson = configJson();
        if (accountProxy) {
          imapJson['proxy'] = {'host': '127.0.0.2', 'port': 1081};
        }
        final auth = <String, dynamic>{'imap': imapJson};
        if (mode != null) auth['proxy_mode'] = mode;
        await fx.saveAuth(auth);
        final imap = await loadImapConfig(fx.creds, 'account');
        final pop3 = await loadPop3Config(fx.creds, 'account');
        expect(imap.proxyPort, expectedPort, reason: 'mode=$mode');
        expect(pop3.proxyPort, expectedPort, reason: 'mode=$mode');
        if (expectedPort != null) {
          expect(imap.proxyHost, accountProxy ? '127.0.0.2' : '127.0.0.1');
        }
      }
    });

    test('only imap accepts the legacy sync-state config', () async {
      final legacy = configJson()
        ..remove('security')
        ..['use_tls'] = false;
      fx.rawExec(
        'UPDATE accounts SET sync_state = ? WHERE id = ?',
        [jsonEncode({'imap': legacy}), 'account'],
      );
      await setGlobalProxy(
        fx.creds,
        const HttpProxyConfig(host: '127.0.0.1', port: 1080),
      );
      final imap = await loadImapConfig(fx.creds, 'account');
      expect(imap.security, ImapSecurity.plain);
      expect(imap.proxyPort, 1080);
      await expectLater(loadPop3Config(fx.creds, 'account'), throwsStateError);
      // Encrypted auth takes precedence once present.
      final auth = configJson()..['host'] = 'encrypted.example.invalid';
      await fx.saveAuth(auth);
      final upgraded = await loadImapConfig(fx.creds, 'account');
      expect(upgraded.host, 'encrypted.example.invalid');
    });

    test('invalid encrypted auth fails without falling back', () async {
      fx.rawExec(
        'UPDATE accounts SET sync_state = ? WHERE id = ?',
        [jsonEncode({'imap': configJson()}), 'account'],
      );
      for (final plaintext in ['invalid JSON', '{}', '{"imap":null}']) {
        await fx.creds.storeAccountAuthData('account', utf8.encode(plaintext));
        final before = fx.store.getAuthDataCiphertext('account');
        await expectLater(loadImapConfig(fx.creds, 'account'), throwsStateError);
        await expectLater(loadPop3Config(fx.creds, 'account'), throwsStateError);
        expect(fx.store.getAuthDataCiphertext('account'), before);
      }
    });

    test('legacy ciphertext upgrades without losing sibling secrets', () async {
      final auth = {
        'imap': configJson(),
        'smtp': {'password': 'SMTP secret'},
        'xoauth2': {'refresh_token': 'refresh secret'},
      };
      final legacy = await fx.crypto.encrypt(utf8.encode(jsonEncode(auth)));
      fx.store.setAuthDataCiphertext('account', legacy);
      final imap = await loadImapConfig(fx.creds, 'account');
      expect(imap.host, 'mail.example.invalid');
      final upgraded = fx.store.getAuthDataCiphertext('account')!;
      expect(PebbleCrypto.ciphertextNeedsMigration(upgraded), isFalse);
      final roundTrip = await loadAuthJson(fx.creds, 'account');
      expect(roundTrip, auth);
    });
  });

  group('oauth', () {
    OAuthConfig config(String tokenUrl) => OAuthConfig(
          clientId: 'fixture-client',
          authUrl: 'https://auth.example.invalid/authorize',
          tokenUrl: tokenUrl,
        );

    test('valid or unrefreshable tokens do not load config or rewrite auth', () async {
      final now = nowSeconds();
      for (final (refresh, expiry) in <(String?, int?)>[
        (null, 0),
        ('r0', null),
        ('r0', now + 3600),
      ]) {
        final service = OAuthService(fx.creds);
        await service.persistStored(
          'account',
          StoredOAuthAuthData(
            accessToken: 'old-access',
            refreshToken: refresh,
            expiresAt: expiry,
            scopes: const ['old-scope'],
          ),
        );
        final before = fx.store.getAuthDataCiphertext('account');
        final auth = await service.ensureAuth(
          'account',
          () => throw StateError('configuration must stay lazy'),
        );
        expect(auth.tokens.accessToken, 'old-access');
        expect(auth.tokens.refreshToken, refresh);
        expect(fx.store.getAuthDataCiphertext('account'), before);
      }
      final refresher = OAuthService(fx.creds).buildTokenRefresher(
        'other',
        config('not a URL'),
        'fallback',
        null,
      );
      expect(await refresher(), ('fallback', null));
      expect(fx.store.getAuthDataCiphertext('other'), isNull);
    });

    test('expired token refreshes once and preserves proxy policy', () async {
      final requests = <String>[];
      final client = MockClient((request) async {
        requests.add(request.body);
        return http.Response(
          '{"access_token":"a1","refresh_token":"r1","token_type":"Bearer","expires_in":3600,"scope":"mail read"}',
          200,
        );
      });
      final service = OAuthService(fx.creds, client: client);
      await setGlobalProxy(
        fx.creds,
        const HttpProxyConfig(host: '127.0.0.1', port: 9),
      );
      await service.persistStored(
        'account',
        StoredOAuthAuthData(
          accessToken: 'old-access',
          refreshToken: 'r0',
          expiresAt: 0,
          scopes: const ['old-scope'],
          proxyMode: AccountProxyMode.disabled,
          proxy: const HttpProxyConfig(host: '127.0.0.2', port: 1081),
        ),
      );
      final auth = await service.ensureAuth(
        'account',
        () => config('https://token.example.invalid/token'),
      );
      expect(auth.tokens.accessToken, 'a1');
      expect(auth.tokens.refreshToken, 'r1');
      expect(auth.tokens.scopes, ['mail', 'read']);
      expect(auth.proxy, isNull);
      expect(requests, hasLength(1));
      expect(requests.single, contains('refresh_token=r0'));
      final saved = await service.readStored('account');
      expect(saved!.proxyMode, AccountProxyMode.disabled);
      expect(saved.proxy, const HttpProxyConfig(host: '127.0.0.2', port: 1081));
    });

    test('token refresher re-reads the rotated refresh token', () async {
      final bodies = <String>[];
      final responses = [
        '{"access_token":"a1","refresh_token":"r1","expires_in":3600}',
        '{"access_token":"a2","expires_in":3600}',
      ];
      final client = MockClient((request) async {
        bodies.add(request.body);
        return http.Response(responses.removeAt(0), 200);
      });
      final service = OAuthService(fx.creds, client: client);
      await service.persistStored(
        'account',
        StoredOAuthAuthData(
          accessToken: 'old-access',
          refreshToken: 'r0',
          expiresAt: 0,
        ),
      );
      final refresher = service.buildTokenRefresher(
        'account',
        config('https://token.example.invalid/token'),
        'old-access',
        'r0',
      );
      expect((await refresher()).$1, 'a1');
      expect((await refresher()).$1, 'a2');
      expect(bodies[0], contains('refresh_token=r0'));
      expect(bodies[1], contains('refresh_token=r1'));
      final saved = await service.readStored('account');
      expect(saved!.refreshToken, 'r1');
    });

    test('mailbox identity parsing', () {
      final gmail = parseMailboxIdentity('gmail', {
        'id': 'g123',
        'email': 'me@gmail.example',
        'name': 'Me',
        'verified_email': true,
      });
      expect(gmail.subject, 'gmail:g123');
      expect(gmail.email, 'me@gmail.example');
      expect(gmail.displayName, 'Me');
      // Outlook requires the real mail address; a UPN is not enough.
      expect(
        () => parseMailboxIdentity('outlook', {
          'id': 'o123',
          'userPrincipalName': 'me@outlook.example',
        }),
        throwsA(isA<MailValidationError>()),
      );
      expect(
        () => parseMailboxIdentity('gmail', {
          'id': 'g123',
          'email': 'me@gmail.example',
          'verified_email': false,
        }),
        throwsA(isA<MailValidationError>()),
      );
    });
  });

  group('xoauth2', () {
    Map<String, dynamic> xoauth2Auth(int expiresAt) => {
          'imap': {'host': 'imap.example.invalid', 'password': 'old-access'},
          'smtp': {'host': 'smtp.example.invalid', 'password': 'smtp-secret'},
          'proxy_mode': 'disabled',
          'other_setting': 'preserved',
          'xoauth2': {
            'tenant': 'fixture-tenant',
            'client_id': 'fixture-client',
            'client_secret': 'fixture-secret',
            'refresh_token': 'r0',
            'expires_at': expiresAt,
          },
        };

    test('fresh accounts skip the network', () async {
      await fx.saveAuth(xoauth2Auth(nowSeconds() + 3600));
      final before = fx.store.getAuthDataCiphertext('account');
      final service = XOAuth2Service(
        fx.creds,
        client: MockClient((request) async => throw StateError('no network')),
      );
      await service.ensureFresh('account');
      expect(fx.store.getAuthDataCiphertext('account'), before);
    });

    test('refresh rotates tokens and rewrites only the imap password', () async {
      final original = xoauth2Auth(0);
      await fx.saveAuth(original);
      final bodies = <String>[];
      final service = XOAuth2Service(
        fx.creds,
        client: MockClient((request) async {
          bodies.add(request.body);
          return http.Response(
            '{"access_token":"a1","refresh_token":"r1","expires_in":3600}',
            200,
          );
        }),
      );
      await service.ensureFresh(
        'account',
        tokenUrlOverride: (creds) => 'https://token.example.invalid/token',
      );
      expect(bodies, hasLength(1));
      expect(bodies.single, contains('refresh_token=r0'));
      expect(bodies.single, contains('client_secret=fixture-secret'));
      expect(bodies.single, isNot(contains('scope=')));
      final saved = await loadAuthJson(fx.creds, 'account');
      final expected = jsonDecode(jsonEncode(original)) as Map<String, dynamic>;
      (expected['imap'] as Map)['password'] = 'a1';
      (expected['xoauth2'] as Map)['refresh_token'] = 'r1';
      final expiry = (saved!['xoauth2'] as Map)['expires_at'] as int;
      expect(expiry, inInclusiveRange(nowSeconds() + 3500, nowSeconds() + 3600));
      (expected['xoauth2'] as Map)['expires_at'] = expiry;
      expect(saved, expected);
    });

    test('rejection explains the tenant field and preserves ciphertext', () async {
      await fx.saveAuth(xoauth2Auth(0));
      final before = fx.store.getAuthDataCiphertext('account');
      final service = XOAuth2Service(
        fx.creds,
        client: MockClient((request) async => http.Response(
              '{"error":"invalid_request","error_description":"AADSTS50194: not multi-tenant"}',
              400,
            )),
      );
      await expectLater(
        service.ensureFresh(
          'account',
          tokenUrlOverride: (creds) => 'https://token.example.invalid/token',
        ),
        throwsA(
          isA<XOAuth2AuthError>().having(
            (e) => e.message,
            'message',
            contains('Tenant ID'),
          ),
        ),
      );
      expect(fx.store.getAuthDataCiphertext('account'), before);
    });

    test('status reports token usage without decrypting by hand', () async {
      final auth = xoauth2Auth(nowSeconds() + 600);
      (auth['imap'] as Map)['password'] =
          'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.signature';
      await fx.saveAuth(auth);
      final status = await XOAuth2Service(fx.creds).status('account');
      expect(status.imapUsesToken, isTrue);
      expect(status.smtpUsesToken, isFalse);
      expect(status.hasRefreshToken, isTrue);
      expect(status.tenant, 'fixture-tenant');
      expect(status.clientId, 'fixture-client');
      expect(status.hasClientSecret, isTrue);
    });
  });
}
