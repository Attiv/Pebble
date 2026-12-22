import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/connector.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/gmail_provider.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/mobile_google_oauth.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/outlook_provider.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:pebble/src/core/sync_runtime.dart';
import 'package:pebble/src/core/xoauth2.dart';
import 'package:sqlite3/sqlite3.dart';

List<String> _splitSchema(String sql) {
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
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Gmail requests time out instead of stalling a sync pass', () async {
    final never = Completer<http.Response>();
    final provider = GmailProvider(
      'token',
      client: MockClient((_) => never.future),
      requestTimeout: const Duration(milliseconds: 20),
    );
    await expectLater(
      provider.get('https://gmail.example.invalid/profile'),
      throwsA(
        isA<GmailException>()
            .having((e) => e.transport, 'transport', isTrue)
            .having((e) => e.message, 'message', contains('TimeoutException')),
      ),
    );
  });

  test('Outlook requests time out instead of stalling a sync pass', () async {
    final never = Completer<http.Response>();
    final provider = OutlookProvider(
      'token',
      'account',
      client: MockClient((_) => never.future),
      requestTimeout: const Duration(milliseconds: 20),
    );
    await expectLater(
      provider.get('https://graph.example.invalid/me'),
      throwsA(isA<OutlookException>()),
    );
  });

  test('OAuth token refresh times out as a network issue', () async {
    final never = Completer<http.Response>();
    final manager = OAuthManager(
      const OAuthConfig(
        clientId: 'client',
        authUrl: 'https://auth.example.invalid/authorize',
        tokenUrl: 'https://auth.example.invalid/token',
      ),
      client: MockClient((_) => never.future),
      requestTimeout: const Duration(milliseconds: 20),
    );
    await expectLater(
      manager.refreshToken('refresh'),
      throwsA(SignInIssue.network),
    );
  });

  test('IMAP connect times out when the server never greets', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <Socket>[];
    server.listen(sockets.add);
    addTearDown(() async {
      for (final socket in sockets) {
        socket.destroy();
      }
      await server.close();
    });
    final provider = ImapProvider(
      ImapConfig(
        host: InternetAddress.loopbackIPv4.address,
        port: server.port,
        username: 'user',
        password: 'secret',
        security: ImapSecurity.plain,
      ),
      connectTimeout: const Duration(milliseconds: 150),
      responseTimeout: const Duration(milliseconds: 150),
      writeTimeout: const Duration(milliseconds: 150),
    );
    await expectLater(
      provider.connect().timeout(const Duration(seconds: 3)),
      throwsA(
        isA<ImapMailException>().having(
          (e) => e.message,
          'message',
          contains('timed out'),
        ),
      ),
    );
  });

  test('network availability repeats trigger recovery only after cooldown', () {
    final t0 = DateTime(2026, 12, 22, 10);
    // First event after subscribing is the baseline.
    expect(
      shouldRecoverNetworkOnAvailability(
        previous: null,
        available: true,
        lastRecovery: null,
        now: t0,
      ),
      isFalse,
    );
    // Offline events never trigger by themselves.
    expect(
      shouldRecoverNetworkOnAvailability(
        previous: true,
        available: false,
        lastRecovery: null,
        now: t0,
      ),
      isFalse,
    );
    // Offline -> online always triggers.
    expect(
      shouldRecoverNetworkOnAvailability(
        previous: false,
        available: true,
        lastRecovery: t0,
        now: t0,
      ),
      isTrue,
    );
    // Interface switch while still online: first repeat triggers...
    expect(
      shouldRecoverNetworkOnAvailability(
        previous: true,
        available: true,
        lastRecovery: null,
        now: t0,
      ),
      isTrue,
    );
    // ...and duplicates for the same switch coalesce.
    expect(
      shouldRecoverNetworkOnAvailability(
        previous: true,
        available: true,
        lastRecovery: t0,
        now: t0.add(const Duration(seconds: 2)),
      ),
      isFalse,
    );
    // A later switch triggers again once the cooldown has passed.
    expect(
      shouldRecoverNetworkOnAvailability(
        previous: true,
        available: true,
        lastRecovery: t0,
        now: t0.add(const Duration(seconds: 30)),
      ),
      isTrue,
    );
  });

  group('sync circuit breaker', () {
    late Directory dir;
    late PebbleStoreWriter store;
    late PebbleMailConnector connector;
    late String accountId;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('pebble_network_resilience');
      final dbPath = '${dir.path}/pebble.db';
      final schema = await File('FINAL_SCHEMA.sql').readAsString();
      final db = sqlite3.open(dbPath);
      for (final statement in _splitSchema(schema)) {
        db.execute(statement);
      }
      db.execute('PRAGMA user_version = 20');
      db.dispose();
      store = PebbleStoreWriter.open(dbPath);
      final crypto = PebbleCrypto.fromKeyHex('07' * 32);
      final creds = CredentialStore(store, crypto);
      final admin = AccountAdminService(store, creds, crypto);
      final account = await admin.addAccount(
        const AddAccountRequest(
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
        ),
      );
      accountId = account.id;
      connector = PebbleMailConnector(
        creds: creds,
        oauth: OAuthService(creds),
        xoauth2: XOAuth2Service(creds),
        configFor: (_) => throw StateError('no oauth in tests'),
      );
      store.insertFolder(
        FolderRecord(
          id: 'inbox-a',
          accountId: accountId,
          remoteId: 'INBOX',
          name: 'Inbox',
          role: 'inbox',
          isSystem: true,
          sortOrder: 0,
        ),
      );
    });

    tearDown(() async {
      store.close();
      await dir.delete(recursive: true);
    });

    test('a recovery trigger probes through an open failure circuit', () async {
      var passes = 0;
      final runtime = SyncRuntimeService(
        store: store,
        connector: connector,
        attachmentsDir: dir.path,
        passExecutor: (id, phase, handler) async {
          passes++;
          handler.onProgress(id, 'started', phase);
          handler.onProgress(id, 'error', phase);
          return false;
        },
      );
      Future<void> waitFor(int count) async {
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (passes < count) {
          if (DateTime.now().isAfter(deadline)) {
            fail('timed out waiting for pass $count');
          }
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
      }

      final worker = await runtime.startSync(accountId, 60);
      final run = runtime.runSync(worker, (_) => true);
      try {
        await waitFor(1);
        // Four more failures open the five-failure circuit breaker.
        for (var i = 0; i < 4; i++) {
          final next = passes + 1;
          await runtime.networkOnline(worker);
          await waitFor(next);
        }
        expect(passes, 5);
        // A network-recovery trigger still gets a probe pass while the
        // breaker is open instead of waiting out the five-minute cooldown.
        final next = passes + 1;
        await runtime.networkOnline(worker);
        await waitFor(next);
        expect(passes, 6);
      } finally {
        await worker.stop();
        await run.timeout(const Duration(seconds: 5));
      }
    });
  });
}
