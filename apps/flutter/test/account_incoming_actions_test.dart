import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

const _settings = AccountIncomingSettings(
  accountId: 'work',
  host: 'imap.example.invalid',
  port: 993,
  username: 'incoming-login',
  security: DraftConnectionSecurity.tls,
);

class _IncomingProfile extends FakeWritableProfile {
  final reads = <String>[];
  final incomingWrites =
      <
        (String, AccountIncomingSettings, int, DraftConnectionSecurity, String)
      >[];
  final probes =
      <
        (String, AccountIncomingSettings, int, DraftConnectionSecurity, String)
      >[];
  Completer<void>? pending;
  AccountIncomingSettings result = _settings;

  @override
  Future<AccountIncomingSettings> getManualIncomingSettings({
    required String accountId,
  }) async {
    reads.add(accountId);
    return result;
  }

  @override
  Future<void> updateManualIncomingSettings({
    required String accountId,
    required AccountIncomingSettings expected,
    required int port,
    required DraftConnectionSecurity security,
    required String password,
  }) async {
    incomingWrites.add((accountId, expected, port, security, password));
    await pending?.future;
  }

  @override
  Future<void> testManualIncomingSettings({
    required String accountId,
    required AccountIncomingSettings expected,
    required int port,
    required DraftConnectionSecurity security,
    required String password,
  }) async {
    probes.add((accountId, expected, port, security, password));
  }
}

void main() {
  const channel = MethodChannel('pebble/test-incoming-settings');
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'authorizeProfileEditing') return true;
          return null;
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets('incoming settings require consent and preserve account scope', (
    tester,
  ) async {
    final profile = _IncomingProfile();
    final actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => '/fixture/work',
      openProfile: ({required profileDir}) async => profile,
    );
    addTearDown(actions.dispose);
    var current = true;
    Future<AccountIncomingSettings> read() => actions.getManualIncomingSettings(
      profileDirectory: '/fixture/work',
      accountId: 'work',
      isCurrent: () => current,
    );
    Future<void> save({String accountId = 'work'}) =>
        actions.updateManualIncomingSettings(
          profileDirectory: '/fixture/work',
          accountId: accountId,
          expected: _settings,
          port: 143,
          security: DraftConnectionSecurity.startTls,
          password: 'explicit-fixture',
          isCurrent: () => current,
        );
    await expectLater(read(), throwsStateError);
    await expectLater(save(), throwsStateError);
    await actions.authorize(expectedDirectory: '/fixture/work');
    await tester.pump();
    expect(await read(), _settings);
    await save();
    await actions.testManualIncomingSettings(
      profileDirectory: '/fixture/work',
      accountId: 'work',
      expected: _settings,
      port: 143,
      security: DraftConnectionSecurity.startTls,
      password: 'explicit-fixture',
      isCurrent: () => current,
    );
    expect(profile.incomingWrites.single.$2, _settings);
    expect(profile.incomingWrites.single.$3, 143);
    expect(profile.probes.single.$4, DraftConnectionSecurity.startTls);
    await expectLater(save(accountId: 'other'), throwsStateError);
    current = false;
    await expectLater(read(), throwsStateError);
    expect(profile.incomingWrites, hasLength(1));
  });

  testWidgets(
    'revoked incoming writes retain the authorized writer until drain',
    (tester) async {
      final profile = _IncomingProfile()..pending = Completer<void>();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      final saving = expectLater(
        actions.updateManualIncomingSettings(
          profileDirectory: '/fixture/work',
          accountId: 'work',
          expected: _settings,
          port: 143,
          security: DraftConnectionSecurity.startTls,
          password: 'explicit-fixture',
          isCurrent: () => true,
        ),
        throwsStateError,
      );
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      profile.pending!.complete();
      await saving;
      await tester.pump();
      expect(profile.disposals, 1);
      actions.dispose();
    },
  );
}
