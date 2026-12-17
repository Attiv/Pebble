import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/network_proxy.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/mobile_google_oauth.dart';
import 'package:cryptography/cryptography.dart' show Sha256;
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

void main() {
  // flutter_test installs a mock HttpOverrides that answers
  // every HttpClient request with an empty 400 response; the
  // loopback listener tests in this file need the real stack.
  HttpOverrides.global = null;

  late Directory dir;
  late PebbleStoreWriter store;
  late CredentialStore creds;
  late PebbleCrypto crypto;
  late AccountAdminService admin;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_oauth_flow');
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

  test('mobile callback requires exact route, unique code and state', () {
    const route = mobileOAuthRedirect;
    expect(
      validateMobileCallback('$route?code=a%2Bb&state=nonce', route, 'nonce'),
      'a+b',
    );
    for (final suffix in [
      '?code=x&state=wrong',
      '?code=x&state=nonce&state=nonce',
      '?code=x&code=y&state=nonce',
      '?error=denied&code=x&state=nonce',
      '?code=x&state=nonce#extra',
      '?code=&state=nonce',
    ]) {
      expect(
        () => validateMobileCallback('$route$suffix', route, 'nonce'),
        throwsA(isA<OAuthException>()),
        reason: suffix,
      );
    }
    expect(
      () => validateMobileCallback(
          'com.vitta.pebble://other/callback?code=x&state=nonce', route, 'nonce'),
      throwsA(isA<OAuthException>()),
    );
    expect(
      () => validateMobileCallback(
          'com.vitta.pebble://oauth/other?code=x&state=nonce', route, 'nonce'),
      throwsA(isA<OAuthException>()),
    );
  });

  OAuthConfig testConfig(String provider) => const OAuthConfig(
        clientId: 'test-client',
        authUrl: 'https://auth.example/authorize',
        tokenUrl: 'https://token.example/token',
        scopes: ['scope1'],
        redirectPort: 0,
      );

  test('cancelled and consumed attempts never exchange tokens', () async {
    final service = OAuthInteractiveService(store, creds, configFor: testConfig);
    final attempt = await service.begin(
      'gmail',
      displayName: 'Sender',
      proxy: const AccountProxySetting(mode: AccountProxyMode.inherit, proxy: null),
    );
    expect(attempt.authorizationUrl, contains('code_challenge='));
    expect(attempt.redirectUri, startsWith('http://127.0.0.1:'));
    // A desktop attempt rejects a pushed callback URL and is consumed.
    await expectLater(
      attempt.exchange(callbackUrl: 'com.vitta.pebble://oauth/callback?code=x'),
      throwsA(predicate((e) =>
          e is OAuthException && e.message == 'Unexpected browser callback')),
    );
    await expectLater(
      attempt.exchange(),
      throwsA(predicate((e) =>
          e is OAuthException &&
          e.message == 'Authorization has already been consumed')),
    );

    final second = await service.begin(
      'gmail',
      displayName: 'Sender',
      proxy: const AccountProxySetting(mode: AccountProxyMode.inherit, proxy: null),
    );
    second.cancel();
    expect(() => second.ensureActive(), throwsA(isA<OAuthException>()));
    await expectLater(second.exchange(), throwsA(isA<OAuthException>()));
  });

  test('iOS rejects absent public ID even with desktop credentials and keeps Outlook/desktop separate', () {
    const env = 'GOOGLE_CLIENT_ID=desktop-only\nGOOGLE_CLIENT_SECRET=never-on-phone';
    expect(() => oauthConfigForProvider('gmail', isiOS:true,iosPrefix:'',dotenvContents:env), throwsA(SignInIssue.configuration));
    final google = oauthConfigForProvider('gmail', isiOS:true,iosPrefix:'1234-synthetic', dotenvContents:env);
    expect(google.clientSecret,isNull);
    expect(google.redirectUriOverride,'com.googleusercontent.apps.1234-synthetic:/oauthredirect');
    expect(google.clientId, isNot('desktop-only'));
    expect(oauthConfigForProvider('gmail',isiOS:false,dotenvContents:env).clientId, 'desktop-only');
  });

  test('iOS Google native route validates state, PKCE S256 and secret-free single-use exchange',() async {
    final config = oauthConfigForProvider('gmail',isiOS:true,iosPrefix:'1234-synthetic');
    late String challenge;
    var calls=0;
    final service = OAuthInteractiveService(store,creds,ios:true,configFor:(_) => config,client:MockClient((req) async {
      calls++;
      final form=Uri.splitQueryString(req.body);
      expect(form['client_id'],config.clientId);
      expect(form['redirect_uri'],config.redirectUriOverride);
      expect(form.containsKey('client_secret'),isFalse);
      expect(base64Url.encode((await Sha256().hash(utf8.encode(form['code_verifier']!))).bytes).replaceAll('=',''), challenge);
      return http.Response('{"access_token":"synthetic","refresh_token":"synthetic-refresh"}',200);
    }));
    final attempt=await service.begin('gmail',displayName:'',proxy:const AccountProxySetting(mode:AccountProxyMode.inherit,proxy:null));
    final q=Uri.parse(attempt.authorizationUrl).queryParameters;
    expect(q['code_challenge_method'],'S256');challenge=q['code_challenge']!;
    final redirect=attempt.redirectUri, state=q['state']!;
    for(final u in ['com.vitta.pebble://oauth/callback?code=c&state=$state', '$redirect?code=c&state=wrong',
      '${Uri.parse(redirect).scheme}://attacker.invalid/oauthredirect?code=c&state=$state',
      '$redirect?code=c&state=$state&state=$state']) {
      expect(()=>validateMobileCallback(u,redirect,state),throwsA(isA<OAuthException>()));
    }
    expect(()=>validateMobileCallback('$redirect?error=access_denied&state=$state',redirect,state),throwsA(SignInIssue.denied));
    final reg=await attempt.exchange(callbackUrl:'$redirect?code=one&state=$state',fetchIdentity:(_,__)async=>const OAuthMailboxIdentity(subject:'gmail:sub',email:'one@example.invalid'));
    expect(reg.credentials.oauthClientId,config.clientId);
    expect(calls,1);
    await expectLater(attempt.exchange(),throwsA(isA<OAuthException>()));
  });

  test('explicit reconnect preserves original ID, labels and rejects other verified mail or subject atomically',() async {
    const identity=OAuthMailboxIdentity(subject:'gmail:original', email:'one@example.invalid');
    VerifiedOAuthRegistration verified(OAuthMailboxIdentity who,String token)=>VerifiedOAuthRegistration(provider:'gmail',displayName:'',accountLabel:null,identity:who,credentials:StoredOAuthAuthData(accessToken:token,oauthClientId:'ios'));
    final row=await registerVerifiedOAuthAccount(admin,store,'gmail','Local Name','Label',identity,StoredOAuthAuthData(accessToken:'old',oauthClientId:'desktop'));
    final scoped=OAuthService(creds,iosGoogleClient:()=>'ios');
    await expectLater(scoped.ensureAuth(row.id,()=>throw StateError('unexpected network refresh')),throwsA(SignInIssue.needsReauth));
    final original=store.getAuthDataCiphertext(row.id);
    for(final other in [const OAuthMailboxIdentity(subject:'gmail:original',email:'other@example.invalid'),const OAuthMailboxIdentity(subject:'gmail:different',email:'one@example.invalid')]) {
      await expectLater(verified(other,'wrong').save(admin,store,reconnectAccountId:row.id),throwsA(SignInIssue.identity));
      expect(store.getAuthDataCiphertext(row.id),original);
    }
    final saved=await verified(identity,'new').save(admin,store,reconnectAccountId:row.id);
    expect(saved.id,row.id);expect(saved.displayName,'Local Name');expect(saved.accountLabel,'Label');expect(store.listFullAccounts(),hasLength(1));
    expect((await scoped.ensureAuth(row.id,()=>throw StateError('no refresh needed'))).tokens.accessToken,'new');
  });

  test('desktop flow exchanges the code and saves the account', () async {
    String? tokenRequestBody;
    final mock = MockClient((request) async {
      tokenRequestBody = request.body;
      return http.Response(
        jsonEncode({
          'access_token': 'access-1',
          'refresh_token': 'refresh-1',
          'expires_in': 3600,
          'scope': 'scope1',
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final service =
        OAuthInteractiveService(store, creds, configFor: testConfig, client: mock);
    final attempt = await service.begin(
      'gmail',
      displayName: ' Sender ',
      accountLabel: ' Work ',
      proxy: const AccountProxySetting(mode: AccountProxyMode.disabled, proxy: null),
    );
    final state =
        Uri.parse(attempt.authorizationUrl).queryParameters['state']!;
    final exchange = attempt.exchange(
      fetchIdentity: (_, __) async => const OAuthMailboxIdentity(
        subject: 'gmail:sub-1',
        email: 'verified@example.com',
        displayName: 'Provider Name',
      ),
    );
    // Simulate the browser hitting the loopback listener.
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    final request = await client.getUrl(Uri.parse(
        '${attempt.redirectUri}?code=auth-code&state=$state'));
    final response = await request.close();
    final page = await response.transform(utf8.decoder).join();
    expect(page, contains('Authentication successful'));
    client.close();

    final registration = await exchange;
    expect(registration.identity.email, 'verified@example.com');
    expect(registration.credentials.accessToken, 'access-1');
    expect(registration.credentials.proxyMode, AccountProxyMode.disabled);
    expect(tokenRequestBody, contains('code=auth-code'));
    expect(tokenRequestBody, contains('code_verifier='));
    expect(tokenRequestBody, contains('client_id=test-client'));

    final account = await registration.save(admin, store);
    expect(account.email, 'verified@example.com');
    expect(account.displayName, 'Sender');
    expect(account.accountLabel, 'Work');
    expect(account.providerDisplayName, 'Provider Name');
    final stored = await OAuthService(creds).readStored(account.id);
    expect(stored!.refreshToken, 'refresh-1');
    expect(stored.proxyMode, AccountProxyMode.disabled);
  });

  test('state mismatch is rejected', () async {
    final service = OAuthInteractiveService(store, creds, configFor: testConfig);
    final attempt = await service.begin(
      'gmail',
      displayName: 'Sender',
      proxy: const AccountProxySetting(mode: AccountProxyMode.inherit, proxy: null),
    );
    final exchange = attempt.exchange(
      fetchIdentity: (_, __) async =>
          throw StateError('identity must not be fetched'),
    );
    // The mismatch error lands before expectLater attaches;
    // keep it from being reported as unhandled.
    exchange.ignore();
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    final request = await client.getUrl(
        Uri.parse('${attempt.redirectUri}?code=auth-code&state=wrong'));
    final response = await request.close();
    await response.transform(utf8.decoder).join();
    client.close();
    await expectLater(
      exchange,
      throwsA(predicate((e) =>
          e is OAuthException && e.message == 'Authorization state mismatch')),
    );
  });

  test('verified registration encrypts credentials and keeps names', () async {
    final credentials = StoredOAuthAuthData(
      accessToken: 'fixture-access-secret',
      refreshToken: 'fixture-refresh-secret',
      scopes: const ['mail'],
      proxyMode: AccountProxyMode.disabled,
    );
    const identity = OAuthMailboxIdentity(
      subject: 'fixture-subject',
      email: 'verified@example.invalid',
      displayName: 'Provider name',
    );
    final account = await registerVerifiedOAuthAccount(
        admin, store, 'gmail', ' Sender ', ' Work ', identity, credentials);
    expect(account.email, identity.email);
    expect(account.displayName, 'Sender');
    expect(account.providerDisplayName, 'Provider name');
    expect(account.accountLabel, 'Work');
    final ciphertext = store.getAuthDataCiphertext(account.id)!;
    expect(utf8.decode(ciphertext, allowMalformed: true),
        isNot(contains('fixture-access-secret')));
    final saved = await OAuthService(creds).readStored(account.id);
    expect(saved!.refreshToken, 'fixture-refresh-secret');
    expect(saved.proxyMode, AccountProxyMode.disabled);
  });

  test('invalid registrations leave existing accounts unchanged', () async {
    final credentials = StoredOAuthAuthData(accessToken: 'fixture-secret');
    const identity = OAuthMailboxIdentity(
      subject: 'subject',
      email: 'one@example.invalid',
      displayName: 'Provider',
    );
    final account = await registerVerifiedOAuthAccount(
        admin, store, 'outlook', 'Ignored', null, identity, credentials);
    expect(account.displayName, 'Provider');
    final original = store.getAuthDataCiphertext(account.id);

    const invalidIdentity = OAuthMailboxIdentity(
      subject: '',
      email: 'two@example.invalid',
    );
    await expectLater(
      registerVerifiedOAuthAccount(
          admin, store, 'outlook', 'Name', null, invalidIdentity, credentials),
      throwsA(anything),
    );
    await expectLater(
      registerVerifiedOAuthAccount(
          admin, store, 'imap', 'Name', null, identity, credentials),
      throwsA(isA<MailValidationError>()),
    );
    await expectLater(
      registerVerifiedOAuthAccount(
          admin, store, 'gmail', 'bad\nname', null, identity, credentials),
      throwsA(anything),
    );
    expect(store.listFullAccounts(), hasLength(1));
    expect(store.getAuthDataCiphertext(account.id), original);
  });

  test('begin validates the sender name and provider config', () async {
    final service = OAuthInteractiveService(store, creds, configFor: testConfig);
    await expectLater(
      service.begin('gmail',
          displayName: 'bad\nname',
          proxy: const AccountProxySetting(
              mode: AccountProxyMode.inherit, proxy: null)),
      throwsA(isA<MailValidationError>()),
    );
    // The built-in configs have placeholder client ids in tests.
    final builtin = OAuthInteractiveService(store, creds);
    await expectLater(
      builtin.begin('gmail',
          displayName: 'Sender',
          proxy: const AccountProxySetting(
              mode: AccountProxyMode.inherit, proxy: null)),
      throwsA(isA<StateError>()),
    );
    expect(() => oauthConfigForProvider('webmail'),
        throwsA(anything));
    final dotenv = dotenvLookup(
        "GOOGLE_CLIENT_ID=google-client\nGOOGLE_CLIENT_SECRET='s3cr3t'", 'GOOGLE_CLIENT_SECRET');
    expect(dotenv, 's3cr3t');
  });
}
