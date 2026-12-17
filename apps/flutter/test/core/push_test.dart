import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/maintenance.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/organizing.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/push.dart';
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
  late PushService push;
  late String accountId;
  late List<http.BaseRequest> requests;

  http.Response Function(http.BaseRequest)? gmailFixture;
  http.Response respond(http.BaseRequest request) {
    requests.add(request);
    final path = request.url.path;
    if (path.startsWith('/v1/gmail/connection/') && gmailFixture != null) return gmailFixture!(request);
    if (request.method == 'POST' && path.endsWith('/v1/devices/register')) {
      return http.Response(jsonEncode({'device_secret': 's3cret'}), 200);
    }
    if (request.method == 'GET' && path.endsWith('/v1/watches')) {
      return http.Response('not supported', 404);
    }
    if (request.method == 'PUT' && path.contains('/v1/watches/')) {
      return http.Response('', 200);
    }
    if (request.method == 'DELETE') {
      return http.Response('', 200);
    }
    return http.Response('unexpected', 500);
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_push');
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
    requests = [];
    gmailFixture=null;
    push = PushService(
      store: store,
      creds: creds,
      crypto: crypto,
      oauth: OAuthService(creds),
      configFor: (_) => throw StateError('no oauth in tests'),
      client: MockClient((request) async => respond(request)),
    );
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  Future<PushSettings> enabledRegistered() async {
    var settings = await push.pushSettings();
    settings = await push.savePushSettings(settings, true, settings.serverUrl);
    return push.registerPushDevice(
      settings, 'ios', 'token-1', 'com.example.pebble',
    );
  }

  test('Gmail mobile pairing binds a registered account and safe browser destination without device mailbox credentials', () async {
    final settings = await enabledRegistered();
    final db = sqlite3.open('${dir.path}/pebble.db');
    db.execute("INSERT INTO accounts(id,email,provider,created_at,updated_at) VALUES('synthetic-gmail','nobody@example.invalid','gmail',0,0)");
    db.dispose();
    const account = 'synthetic-gmail';
    final fakeFlow = 'x' * 43;
    final params = {'response_type':'code','client_id':'synthetic.apps.googleusercontent.com','redirect_uri':'${Uri.parse(settings.serverUrl).origin}/v1/gmail/oauth/callback','scope':'https://www.googleapis.com/auth/gmail.metadata','state':'s'*43,'code_challenge':'c'*43,'code_challenge_method':'S256'};
    bool enabled = false;
    gmailFixture = (req) {
      expect(req.method,'POST'); expect(req.followRedirects,isFalse);
      expect(req.headers['authorization'],startsWith('Bearer '));
      final body=jsonDecode((req as http.Request).body) as Map<String,dynamic>;
      expect(body['account_id'],account);
      expect(body.keys.toSet().difference({'account_id','address','flow','code'}), isEmpty);
      final action=req.url.pathSegments.last;
      expect(body['address'],action=='start'?'nobody@example.invalid':null);
      if(action=='start')return http.Response(jsonEncode({'flow':fakeFlow,'url':Uri.https('accounts.google.com','/o/oauth2/v2/auth',params).toString()}),200);
      if(action=='finish'){expect(body['flow'],fakeFlow);expect(body['code'],'12345678');enabled=true;}
      if(action=='remove')enabled=false;
      return http.Response(jsonEncode({'enabled':enabled}),200);
    };
    expect((await push.gmailRelayConnection(settings,account,'status'))['enabled'],'false');
    expect((await push.gmailRelayConnection(settings,account,'start'))['flow'],fakeFlow);
    expect((await push.gmailRelayConnection(settings,account,'finish',flow:fakeFlow,code:'12345678'))['enabled'],'true');
    expect((await push.gmailRelayConnection(settings,account,'remove'))['enabled'],'false');
    for(final kv in {'scope':'https://mail.google.com/','redirect_uri':'https://wrong.invalid/callback','state':'','code_challenge_method':'plain'}.entries){
      final old=params[kv.key]!;params[kv.key]=kv.value;
      await expectLater(push.gmailRelayConnection(settings,account,'start'),throwsA(isA<MailValidationError>()));params[kv.key]=old;
    }
    final before=requests.length;
    await expectLater(push.gmailRelayConnection(settings,accountId,'start'),throwsA(isA<MailValidationError>()));
    expect(requests.length,before);
  });

  test('server URL validation mirrors the Rust rules', () {
    expect(validatePushServerUrl('https://relay.example.com/'),
        'https://relay.example.com');
    expect(validatePushServerUrl('http://127.0.0.1:8080'),
        'http://127.0.0.1:8080');
    expect(() => validatePushServerUrl('http://relay.example.com'),
        throwsA(isA<MailValidationError>()));
    expect(() => validatePushServerUrl('https://relay.example.com/?x=1'),
        throwsA(isA<MailValidationError>()));
  });

  test('inventory page validation ports the Rust cases', () {
    validateInventoryPage(const ['account', 'orphan'], 'orphan', null);
    validateInventoryPage(const ['second'], null, 'orphan');
    expect(() => validateInventoryPage(const ['same', 'same'], null, null),
        throwsA(isA<PushException>()));
    expect(() => validateInventoryPage(const ['z', 'a'], null, null),
        throwsA(isA<PushException>()));
    expect(() => validateInventoryPage(const ['account'], 'elsewhere', null),
        throwsA(isA<PushException>()));
    expect(
      () => validateInventoryPage(
          [for (var i = 0; i < 65; i++) 'account-$i'], null, null),
      throwsA(isA<PushException>()),
    );
    expect(deletableWatchId('../account'), isTrue);
    expect(deletableWatchId('..'), isFalse);
    expect(deletableWatchId('has space'), isFalse);
    expect(deletableWatchId('user@example.com'), isTrue);
  });

  test('settings persist the device id and guard snapshots', () async {
    final first = await push.pushSettings();
    final second = await push.pushSettings();
    expect(second.deviceId, first.deviceId);
    expect(first.registered, isFalse);
    await expectLater(
      push.savePushSettings(
        PushSettings(
          enabled: true, serverUrl: first.serverUrl, deviceId: 'other',
          platform: null, registered: false, hasPushToken: false,
          lastSyncedAt: null,
        ),
        true,
        first.serverUrl,
      ),
      throwsA(isA<MailValidationError>()),
    );
    final enabled = await push.savePushSettings(first, true, first.serverUrl);
    expect(enabled.enabled, isTrue);
  });

  test('registration and consented watch sync upload credentials', () async {
    final settings = await enabledRegistered();
    expect(settings.registered, isTrue);
    expect(settings.hasPushToken, isTrue);
    final result = await push.syncPushWatches(settings);
    expect(result.syncedCount, 1);
    expect(result.failedCount, 0);
    final put = requests.firstWhere(
      (r) => r.method == 'PUT' && r.url.path.contains('/v1/watches/'),
    );
    expect(put.url.path.endsWith('/v1/watches/$accountId'), isTrue);
    expect(put.headers['authorization'], startsWith('Bearer '));
    final body = jsonDecode((put as http.Request).body) as Map<String, dynamic>;
    expect(body['provider'], 'imap');
    final watchSecret = body['watch_secret'] as Map<String, dynamic>;
    expect(watchSecret['password'], 'secret');
    final after = await push.pushSettings();
    expect(after.lastSyncedAt, isNotNull);
  });

  test('token renewal only renews an existing registration', () async {
    await enabledRegistered();
    requests.clear();
    expect(await push.renewUnattendedPushToken('token-1'), isFalse);
    expect(requests, isEmpty);
    expect(await push.renewUnattendedPushToken('token-2'), isTrue);
    expect(requests.single.method, 'POST');
    expect(await push.renewUnattendedPushToken(null), isFalse);
  });

  test('discovered orphan cleanup deletes the relay watch once', () async {
    final settings = await enabledRegistered();
    final config = StoredPushConfig(
      enabled: true,
      serverUrl: settings.serverUrl,
      deviceId: settings.deviceId,
      deviceSecret: 's3cret',
    );
    expect(
      await push.enqueueDiscoveredWatchCleanups(config, const ['ghost-account']),
      isTrue,
    );
    await push.retryPushWatchCleanup();
    final deletes = requests
        .where((r) => r.method == 'DELETE' && r.url.path.contains('ghost-account'))
        .toList();
    expect(deletes.length, 1);
    await push.retryPushWatchCleanup();
    final deletesAfter = requests
        .where((r) => r.method == 'DELETE' && r.url.path.contains('ghost-account'))
        .toList();
    expect(deletesAfter.length, 1);
  });

  test('account deletion carries the cleanup write atomically', () async {
    await enabledRegistered();
    final write = await push.preparePushWatchCleanup(accountId);
    expect(write, isNotNull);
    expect(write!.key, pushCleanupKey);
    final deleted =
        store.deleteAccountWithMessageIds(accountId, secureWrite: write);
    expect(deleted, isEmpty);
    requests.clear();
    await push.retryPushWatchCleanup();
    final deletes = requests
        .where((r) => r.method == 'DELETE' && r.url.path.contains(accountId))
        .toList();
    expect(deletes.length, 1);
  });

  test('maintenance pass composes snooze, push and backup hooks', () async {
    final maintenance = MaintenanceService(
      organizing: OrganizingService(store),
      push: push,
    );
    final report = await maintenance.runUnattendedMaintenance();
    expect(report.wokenSnoozes, 0);
    expect(report.tokenRenewed, isFalse);
    expect(report.watchAttempted, isFalse);
    expect(report.backupRan, isFalse);
  });
}
