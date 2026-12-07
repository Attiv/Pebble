import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

const _settings = AccountSmtpSettings(
  accountId: 'work',
  host: 'smtp.example.invalid',
  port: 587,
  username: 'smtp-login',
  security: DraftConnectionSecurity.startTls,
);
const _request = DraftConnectionSettings(
  host: 'new.example.invalid',
  port: 465,
  username: 'new-login',
  password: 'explicit-fixture',
  security: DraftConnectionSecurity.tls,
);

class _SmtpProfile extends FakeWritableProfile {
  final smtpReads = <String>[];
  final smtpSaves = <(String, AccountSmtpSettings, DraftConnectionSettings)>[];
  final smtpProbes = <(String, AccountSmtpSettings, DraftConnectionSettings)>[];
  Completer<AccountSmtpSettings>? smtpRead;
  Completer<void>? smtpSave;
  Completer<void>? smtpProbe;
  AccountSmtpSettings result = _settings;

  @override
  Future<AccountSmtpSettings> getManualSmtpSettings({
    required String accountId,
  }) async {
    smtpReads.add(accountId);
    return smtpRead?.future ?? Future.value(result);
  }

  @override
  Future<void> updateManualSmtpSettings({
    required String accountId,
    required AccountSmtpSettings expected,
    required DraftConnectionSettings request,
  }) async {
    smtpSaves.add((accountId, expected, request));
    await smtpSave?.future;
  }

  @override
  Future<void> testManualSmtpSettings({
    required String accountId,
    required AccountSmtpSettings expected,
    required DraftConnectionSettings request,
  }) async {
    smtpProbes.add((accountId, expected, request));
    await smtpProbe?.future;
  }
}

void main() {
  const channel = MethodChannel('pebble/test-smtp-settings');
  final releases = <String>[];
  setUp(() {
    releases.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'authorizeProfileEditing') return true;
          if (call.method == 'releaseProfileEditing') {
            releases.add((call.arguments as Map)['profileDirectory'] as String);
          }
          return null;
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets(
    'SMTP access needs authorization and preserves exact scope and request',
    (tester) async {
      final profile = _SmtpProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      addTearDown(actions.dispose);
      var current = true;
      Future<AccountSmtpSettings> read() => actions.getManualSmtpSettings(
        profileDirectory: '/fixture/work',
        accountId: 'work',
        isCurrent: () => current,
      );
      Future<void> save({String id = 'work'}) =>
          actions.updateManualSmtpSettings(
            profileDirectory: '/fixture/work',
            accountId: id,
            expected: _settings,
            request: _request,
            isCurrent: () => current,
          );
      await expectLater(read(), throwsStateError);
      await expectLater(save(), throwsStateError);
      expect(profile.smtpReads, isEmpty);
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      expect(await read(), _settings);
      await save();
      await actions.testManualSmtpSettings(
        profileDirectory: '/fixture/work',
        accountId: 'work',
        expected: _settings,
        request: _request,
        isCurrent: () => current,
      );
      expect(profile.smtpSaves, [('work', _settings, _request)]);
      expect(profile.smtpProbes, [('work', _settings, _request)]);
      await expectLater(save(id: 'other'), throwsStateError);
      current = false;
      await expectLater(read(), throwsStateError);
      await expectLater(save(), throwsStateError);
      expect(profile.smtpReads, ['work']);
      expect(profile.smtpSaves, hasLength(1));
    },
  );

  testWidgets(
    'read save and probe retain the writer until revoked calls finish',
    (tester) async {
      for (final operation in ['read', 'save', 'probe']) {
        final profile = _SmtpProfile();
        final actions = ProfileMailActions(
          channel: channel,
          loadDirectory: () async => '/fixture/work',
          openProfile: ({required profileDir}) async => profile,
        );
        await actions.authorize(expectedDirectory: '/fixture/work');
        await tester.pump();
        late Future<void> observed;
        if (operation == 'read') {
          profile.smtpRead = Completer<AccountSmtpSettings>();
          observed = expectLater(
            actions.getManualSmtpSettings(
              profileDirectory: '/fixture/work',
              accountId: 'work',
              isCurrent: () => true,
            ),
            throwsStateError,
          );
        } else if (operation == 'save') {
          profile.smtpSave = Completer<void>();
          observed = expectLater(
            actions.updateManualSmtpSettings(
              profileDirectory: '/fixture/work',
              accountId: 'work',
              expected: _settings,
              request: _request,
              isCurrent: () => true,
            ),
            throwsStateError,
          );
        } else {
          profile.smtpProbe = Completer<void>();
          observed = expectLater(
            actions.testManualSmtpSettings(
              profileDirectory: '/fixture/work',
              accountId: 'work',
              expected: _settings,
              request: _request,
              isCurrent: () => true,
            ),
            throwsStateError,
          );
        }
        await tester.pump();
        actions.close();
        expect(profile.disposals, 0);
        profile.smtpRead?.complete(_settings);
        profile.smtpSave?.complete();
        profile.smtpProbe?.complete();
        await observed;
        await tester.pump();
        expect(profile.disposals, 1);
        actions.dispose();
      }
    },
  );

  testWidgets(
    'foreign read scopes and profile changes during save reject completion',
    (tester) async {
      var directory = '/fixture/work';
      final profile = _SmtpProfile()
        ..result = const AccountSmtpSettings(
          accountId: 'other',
          host: 'smtp.example.invalid',
          port: 465,
          username: 'other',
          security: DraftConnectionSecurity.tls,
        );
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => directory,
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize(expectedDirectory: directory);
      await tester.pump();
      await expectLater(
        actions.getManualSmtpSettings(
          profileDirectory: '/fixture/work',
          accountId: 'work',
          isCurrent: () => true,
        ),
        throwsStateError,
      );
      profile.smtpSave = Completer<void>();
      final saving = expectLater(
        actions.updateManualSmtpSettings(
          profileDirectory: '/fixture/work',
          accountId: 'work',
          expected: _settings,
          request: _request,
          isCurrent: () => true,
        ),
        throwsStateError,
      );
      await tester.pump();
      directory = '/fixture/other';
      profile.smtpSave!.complete();
      await saving;
      await tester.pump();
      expect(actions.authorized, isFalse);
      expect(profile.disposals, 1);
      actions.dispose();
    },
  );
}
