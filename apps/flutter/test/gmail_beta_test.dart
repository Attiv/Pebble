import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/gmail_beta_client.dart';
import 'package:pebble/gmail_beta_page.dart';
import 'package:pebble/gmail_beta_pending.dart';
import 'package:pebble/rust_api.dart';

String b64(List<int> v) => base64UrlEncode(v).replaceAll('=', '');

Uri authUrl({
  String host = 'accounts.google.com',
  String scope = 'https://www.googleapis.com/auth/gmail.metadata',
  String? redirect,
}) => Uri.https(host, '/o/oauth2/v2/auth', {
  'response_type': 'code',
  'redirect_uri': redirect ?? '$gmailBetaOrigin/v1/gmail/oauth/callback',
  'scope': scope,
  'state': 'synthetic-state',
  'code_challenge': 'synthetic-challenge',
  'code_challenge_method': 'S256',
});

class FakeDevice implements GmailBetaIdentity {
  final ed = Ed25519();
  late final keyPair = ed.newKeyPairFromSeed(List<int>.filled(32, 4));
  var apnsCalls = 0;
  final proofs = <String>[];

  @override
  Future<String> publicKey() async =>
      b64((await (await keyPair).extractPublicKey()).bytes);

  @override
  Future<String> sign(String message) async {
    proofs.add(message);
    return b64(
      (await ed.sign(utf8.encode(message), keyPair: await keyPair)).bytes,
    );
  }

  @override
  Future<String> apnsToken() async {
    apnsCalls++;
    return 'f9' * 32;
  }
}

class FakePending implements GmailBetaPending {
  final records = <(String, String), String>{};
  bool writable = true;
  @override
  Future<String?> load(String d, String id) async => records[(d, id)];
  @override
  Future<bool> save(String d, String id, String flow) async {
    if (!writable) return false;
    records[(d, id)] = flow;
    return true;
  }

  @override
  Future<void> clear(String d, String id) async {
    records.remove((d, id));
  }
}

void main() {
  testWidgets(
    'status checks render explicit mailbox-specific results without APNs or invitation',
    (t) async {
      final device = FakeDevice();
      const account = AccountSummary(
        id: 'fresh',
        email: 'fresh@example.invalid',
        displayName: 'Fixture',
        provider: 'gmail',
      );
      var preview = false;
      String? checkedSlot;
      var response = http.Response(
        '{"enabled":false,"needs_invite":true}',
        200,
      );
      await t.pumpWidget(
        CupertinoApp(
          home: GmailBetaPage(
            directory: '/fixture',
            pending: FakePending(),
            alertPreference: (operation, slot, value) async {
              checkedSlot ??= slot;
              expect(slot, checkedSlot);
              if (operation == 'setAlertPreview') preview = value!;
              return operation == 'alertPreview' ? preview : true;
            },
            createClient: () => GmailBetaClient(
              identity: device,
              httpClient: MockClient((r) async {
                expect(
                  jsonDecode(r.body).keys,
                  containsAll(['op', 'account', 'email']),
                );
                expect(jsonDecode(r.body)['op'], 'status');
                expect(jsonDecode(r.body).length, 3);
                return response;
              }),
            ),
            loadAccounts: () async =>
                (directory: '/fixture', accounts: [account]),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text(account.email));
      await t.pumpAndSettle();
      final button = find.text('Check beta status');
      Future<void> check(String outcome) async {
        await t.ensureVisible(button);
        await t.tap(button);
        await t.pumpAndSettle();
        expect(find.text('${account.email}\n$outcome'), findsOneWidget);
      }

      await check('Beta relay reachable. This Gmail needs an invitation.');
      response = http.Response('{"enabled":false,"needs_invite":false}', 200);
      await check(
        'Beta relay reachable. This Gmail can continue authorization.',
      );
      response = http.Response('{"enabled":true,"needs_invite":false}', 200);
      await check('Connected. Gmail lock-screen alerts are enabled.');
      final toggle = find.byType(CupertinoSwitch);
      await t.ensureVisible(toggle);
      expect(t.widget<CupertinoSwitch>(toggle).value, isFalse);
      await t.tap(toggle);
      await t.pumpAndSettle();
      expect(preview, isTrue);
      expect(t.widget<CupertinoSwitch>(toggle).value, isTrue);
      await t.tap(toggle);
      await t.pumpAndSettle();
      expect(preview, isFalse);
      response = http.Response('{"error":"unavailable"}', 503);
      await check(
        'This mailbox’s beta state could not be confirmed. Existing alerts are unchanged.',
      );
      response = http.Response('Not found', 404);
      await check(
        'The beta relay endpoint was not found. Existing alerts are unchanged.',
      );
      expect(device.apnsCalls, 0);
    },
  );

  testWidgets(
    'cold launch resumes only the same Gmail without saving the Google URL or PIN',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(800, 1000);
      addTearDown(() {
        t.view.resetDevicePixelRatio();
        t.view.resetPhysicalSize();
      });
      final storage = FakePending();
      final device = FakeDevice();
      int opened = 0;
      var watchUnavailable = true;
      final flow = 'f' * 43;
      const account = AccountSummary(
        id: 'target',
        email: 'target@example.invalid',
        displayName: 'Target',
        provider: 'gmail',
      );
      const other = AccountSummary(
        id: 'other',
        email: 'other@example.invalid',
        displayName: 'Other',
        provider: 'gmail',
      );
      final ops = <String>[];
      GmailBetaClient create() => GmailBetaClient(
        identity: device,
        httpClient: MockClient((request) async {
          final payload = jsonDecode(request.body) as Map;
          final op = payload['op'] as String;
          expect(payload['email'], account.email);
          ops.add(op);
          if (op == 'start')
            return http.Response(
              jsonEncode({'flow': flow, 'url': authUrl().toString()}),
              200,
            );
          if (op == 'status')
            return http.Response('{"enabled":false,"needs_invite":false}', 200);
          expect(op, 'finish');
          expect(payload['flow'], flow);
          expect(payload['code'], '12457869');
          if (watchUnavailable)
            return http.Response('{"error":"synthetic"}', 503);
          return http.Response('{"enabled":true,"needs_invite":false}', 200);
        }),
      );
      Future<void> show(String key) async {
        await t.pumpWidget(
          CupertinoApp(
            key: ValueKey(key),
            home: GmailBetaPage(
              directory: '/fixture',
              pending: storage,
              createClient: create,
              loadAccounts: () async =>
                  (directory: '/fixture', accounts: [account, other]),
              launchBrowser: (_) async {
                opened++;
                return true;
              },
            ),
          ),
        );
        await t.pumpAndSettle();
      }

      final field = find.byKey(const ValueKey('gmail-beta-invite'));
      final code = find.byKey(const ValueKey('gmail-beta-browser-code'));
      await show('first');
      await t.tap(find.text(account.email));
      await t.pumpAndSettle();
      await t.enterText(field, 'A' * 43);
      await t.pumpAndSettle();
      await t.ensureVisible(find.text('Authorize with Google'));
      await t.tap(find.text('Authorize with Google'));
      await t.pumpAndSettle();
      await t.tap(find.text('Continue'));
      await t.pumpAndSettle();
      expect(opened, 1);
      expect(storage.records.values, [flow]);
      // Destroy the page and its client to simulate losing the temporary UI state.
      await show('cold launch');
      await t.tap(find.text(other.email));
      await t.pumpAndSettle();
      expect(code, findsNothing);
      expect(ops, ['start']);
      await t.tap(find.text(account.email));
      await t.pumpAndSettle();
      expect(ops, ['start', 'status']);
      expect(code, findsOneWidget);
      expect(opened, 1);
      await t.ensureVisible(find.text('Check beta status'));
      await t.tap(find.text('Check beta status'));
      await t.pumpAndSettle();
      expect(
        find.text(
          '${account.email}\nAuthorization pending. Enter the eight-digit code.',
        ),
        findsOneWidget,
      );
      await t.ensureVisible(code);
      await t.enterText(code, '12457869');
      await t.pumpAndSettle();
      await t.ensureVisible(find.text('Finish connecting'));
      await t.tap(find.text('Finish connecting'));
      await t.pumpAndSettle();
      expect(storage.records.values, [flow]);
      expect(
        find.textContaining('Gmail alerts could not be enabled'),
        findsOneWidget,
      );
      watchUnavailable = false;
      await t.tap(find.text('Finish connecting'));
      await t.pumpAndSettle();
      expect(storage.records, isEmpty);
      expect(ops, ['start', 'status', 'status', 'finish', 'finish']);
    },
  );
  test('signs exact request bytes only for independent relay', () async {
    final device = FakeDevice();
    final client = GmailBetaClient(
      identity: device,
      now: () => DateTime.fromMillisecondsSinceEpoch(120000),
      nonce: () => List<int>.filled(16, 3),
      httpClient: MockClient((request) async {
        expect(request.url.toString(), '$gmailBetaOrigin/v1/gmail/beta/device');
        expect(request.followRedirects, isFalse);
        expect(request.headers['Authorization'], isNull);
        expect(request.headers['x-pebble-beta-timestamp'], '120');
        expect(
          request.headers['x-pebble-beta-nonce'],
          b64(List<int>.filled(16, 3)),
        );
        final data = jsonDecode(request.body) as Map;
        expect(data.keys, ['op', 'account', 'email']);
        expect(data['email'], 'selected@example.invalid');
        expect(data['account'], matches(RegExp(r'^[a-f0-9]{64}$')));
        final digest = (await Sha256().hash(request.bodyBytes)).bytes
            .map((x) => x.toRadixString(16).padLeft(2, '0'))
            .join();
        final input =
            'pebble-gmail-beta-v1\nPOST\n/v1/gmail/beta/device\n120\n${request.headers['x-pebble-beta-nonce']}\n$digest';
        final sig = base64Url.decode(
          base64Url.normalize(request.headers['x-pebble-beta-signature']!),
        );
        expect(
          await device.ed.verify(
            utf8.encode(input),
            signature: Signature(
              sig,
              publicKey: await (await device.keyPair).extractPublicKey(),
            ),
          ),
          isTrue,
        );
        return http.Response('{"enabled":false,"needs_invite":true}', 200);
      }),
    );
    final pair = await client.publicPairId('selected-id');
    expect(pair, matches(RegExp(r'^pb1\.[a-f0-9]{64}\.[a-f0-9]{64}$')));
    expect(pair, isNot(contains('selected')));
    expect(
      await client.send(
        operation: 'status',
        account: 'selected-id',
        email: ' Selected@example.invalid ',
      ),
      containsPair('needs_invite', true),
    );
    expect(device.apnsCalls, 0);
    client.close();
  });

  test(
    'rejects a different consent site, scope, redirect or ambiguous field',
    () {
      expect(
        verifyBetaGoogleUrl(authUrl().toString(), gmailBetaOrigin).host,
        'accounts.google.com',
      );
      for (final uri in [
        authUrl(host: 'account-auth.example.invalid'),
        authUrl(scope: 'https://mail.google.com/'),
        authUrl(
          redirect: 'https://pebble-push.vitta.eu.org/v1/gmail/oauth/callback',
        ),
      ]) {
        expect(
          () => verifyBetaGoogleUrl(uri.toString(), gmailBetaOrigin),
          throwsA(isA<GmailBetaFailure>()),
        );
      }
      expect(
        () => verifyBetaGoogleUrl('${authUrl()}&state=extra', gmailBetaOrigin),
        throwsA(isA<GmailBetaFailure>()),
      );
    },
  );

  testWidgets(
    'real beta page selects only one Gmail, confirms before sending, pairs, and removes',
    (t) async {
      final device = FakeDevice();
      final ops = <String>[];
      var browser = 0;
      const address = 'one@example.invalid';
      const unused = 'other-transport@example.invalid';
      final client = GmailBetaClient(
        identity: device,
        httpClient: MockClient((request) async {
          expect(request.url.host, gmailBetaOrigin.host);
          expect(request.headers['Authorization'], isNull);
          final payload = jsonDecode(request.body) as Map;
          expect(payload['email'], address);
          expect(request.body, isNot(contains(unused)));
          final op = payload['op'] as String;
          ops.add(op);
          return switch (op) {
            'start' => (() {
              expect(payload['invite'], 'A' * 43);
              expect(payload['apns'], 'f9' * 32);
              return http.Response(
                jsonEncode({
                  'flow': 'synthetic-flow',
                  'url': authUrl().toString(),
                }),
                200,
              );
            })(),
            'finish' => (() {
              expect(payload['flow'], 'synthetic-flow');
              expect(payload['code'], '12345678');
              expect(payload.containsKey('apns'), isFalse);
              return http.Response(
                '{"enabled":true,"needs_invite":false}',
                200,
              );
            })(),
            'remove' => http.Response(
              '{"enabled":false,"needs_invite":true}',
              200,
            ),
            _ => http.Response('{}', 400),
          };
        }),
      );
      await t.pumpWidget(
        CupertinoApp(
          home: GmailBetaPage(
            directory: '/synthetic',
            pending: FakePending(),
            createClient: () => client,
            launchBrowser: (uri) async {
              browser++;
              expect(uri.host, 'accounts.google.com');
              return true;
            },
            loadAccounts: () async => (
              directory: '/synthetic',
              accounts: const [
                AccountSummary(
                  id: 'selected-id',
                  email: address,
                  displayName: 'Synthetic',
                  provider: 'gmail',
                ),
                AccountSummary(
                  id: 'other-id',
                  email: unused,
                  displayName: 'Synthetic Private',
                  provider: 'imap',
                ),
              ],
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text(unused), findsNothing);
      await t.tap(find.text(address));
      await t.pumpAndSettle();
      expect(ops, isEmpty);
      final field = find.byKey(const ValueKey('gmail-beta-invite'));
      await t.enterText(field, 'A' * 43);
      await t.pumpAndSettle();
      final authorize = find.text('Authorize with Google');
      await t.ensureVisible(authorize);
      await t.tap(authorize);
      await t.pumpAndSettle();
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(ops, isEmpty);
      expect(device.apnsCalls, 0);
      await t.tap(authorize);
      await t.pumpAndSettle();
      await t.tap(find.text('Continue'));
      await t.pumpAndSettle();
      expect(browser, 1);
      expect(device.apnsCalls, 1);
      await t.enterText(
        find.byKey(const ValueKey('gmail-beta-browser-code')),
        '12345678',
      );
      await t.pumpAndSettle();
      final finish = find.text('Finish connecting');
      await t.ensureVisible(finish);
      await t.tap(finish);
      await t.pumpAndSettle();
      expect(
        find.text('Gmail alerts are connected for this device.'),
        findsOneWidget,
      );
      final stop = find.text('Stop beta alerts on this device');
      await t.ensureVisible(stop);
      await t.tap(stop);
      await t.pumpAndSettle();
      expect(
        find.text('Gmail beta alerts stopped for this device.'),
        findsOneWidget,
      );
      expect(ops, ['start', 'finish', 'remove']);
    },
  );
}
