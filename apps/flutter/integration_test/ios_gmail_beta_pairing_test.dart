import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/gmail_beta_client.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/push_settings_page.dart';
import 'package:pebble/rust_api.dart';
import 'package:sqlite3/sqlite3.dart';

class _TestPushActions extends ProfileMailActions {
  _TestPushActions(String path) : super(loadDirectory: () async => path);

  @override
  bool get authorized => true;
  @override
  bool get pushRegistrationSupported => true;
  @override
  Future<bool> authorize({
    String? expectedDirectory,
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) async => true;
  @override
  Future<int> pushQuarantinedWatchCount({
    required String directory,
    required bool Function() isCurrent,
  }) async => 0;
  @override
  Future<PushSettings> pushSettings({
    required String directory,
    required bool Function() isCurrent,
  }) async => const PushSettings(
    enabled: false,
    registered: false,
    hasPushToken: false,
    deviceId: 'old-registration-not-needed',
    serverUrl: 'https://ordinary-relay.example.invalid',
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'disposable iOS Settings route shows standalone beta and real Keychain signing',
    (t) async {
      expect(Platform.isIOS, isTrue);
      const sim = String.fromEnvironment('PEBBLE_DISPOSABLE_SIMULATOR');
      expect(sim, matches(RegExp(r'^[a-fA-F0-9-]{36}$')));
      final directory = await loadProfileDirectory();
      expect(directory, contains('/CoreSimulator/Devices/$sim/'));
      final marker = File('$directory/pebble-test-gmail-beta-synthetic');
      if (!await marker.exists()) {
        expect(
          await profileChannel.invokeMethod<bool>('canCreateFirstProfile'),
          isTrue,
        );
        await profileChannel.invokeMethod<void>('createFirstProfile');
        final db = sqlite3.open('$directory/db/pebble.db');
        for (final item in ['gmail', 'imap']) {
          db.execute(
            "INSERT INTO accounts(id,email,display_name,provider,oauth_subject,auth_data,created_at,updated_at) VALUES(?,?,?,?,?,X'01',1,1)",
            [
              'beta-fixture-$item',
              'beta-fixture-$item@example.invalid',
              'Synthetic $item',
              item,
              'subject-$item',
            ],
          );
        }
        db.dispose();
        await marker.writeAsString('synthetic');
      }

      final actions = _TestPushActions(directory);
      addTearDown(actions.dispose);
      await t.pumpWidget(
        CupertinoApp(home: PushSettingsPage(actions: actions)),
      );
      await t.pumpAndSettle();
      expect(
        find.text('https://ordinary-relay.example.invalid'),
        findsOneWidget,
      );
      final entry = find.byKey(const ValueKey('open-gmail-invite-beta'));
      final scroll = find.byType(Scrollable).first;
      for (
        var attempt = 0;
        attempt < 4 && entry.hitTestable().evaluate().isEmpty;
        attempt++
      ) {
        await t.drag(scroll, const Offset(0, -330));
        await t.pumpAndSettle();
      }
      expect(entry.hitTestable(), findsOneWidget);
      await t.tap(entry.hitTestable());
      await t.pumpAndSettle();
      expect(find.text('Gmail alerts beta'), findsOneWidget);
      expect(find.text('beta-fixture-imap@example.invalid'), findsNothing);
      await t.tap(find.text('beta-fixture-gmail@example.invalid'));
      await t.pumpAndSettle();

      const native = NativeGmailBetaIdentity();
      final pub = await native.publicKey();
      expect(await native.publicKey(), pub);
      const challenge =
          'pebble-gmail-beta-v1\nPOST\n/v1/gmail/beta/device\n123456\nsynthetic\nfixture';
      final sig = await native.sign(challenge);
      final key = SimplePublicKey(
        base64Url.decode(base64Url.normalize(pub)),
        type: KeyPairType.ed25519,
      );
      final ed = Ed25519();
      final signature = Signature(
        base64Url.decode(base64Url.normalize(sig)),
        publicKey: key,
      );
      expect(
        await ed.verify(utf8.encode(challenge), signature: signature),
        isTrue,
      );
      expect(
        await ed.verify(utf8.encode('different payload'), signature: signature),
        isFalse,
      );
      await expectLater(
        native.sign('outside beta path'),
        throwsA(isA<PlatformException>()),
      );
      expect(find.byKey(const ValueKey('gmail-beta-invite')), findsOneWidget);
      expect(find.text('Authorize with Google'), findsOneWidget);
      expect(
        find.text('Gmail alerts are connected for this device.'),
        findsNothing,
      );
      // Neither real APNs registration nor any relay/Google request was made.
    },
  );
}
