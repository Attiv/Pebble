import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

void main() {
  const channel = MethodChannel('pebble/test-account-creation');
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async =>
              call.method == 'authorizeProfileEditing' ? true : null,
        );
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets('creation requires the original authorized profile', (
    tester,
  ) async {
    var directory = '/fixture/work';
    final profile = FakeWritableProfile();
    final actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => directory,
      openProfile: ({required profileDir}) async => profile,
    );
    Future<AccountSummary> add(String path) =>
        actions.addManualAccount(profileDirectory: path, request: _request());

    await expectLater(add('/fixture/work'), throwsStateError);
    await actions.authorize(expectedDirectory: '/fixture/work');
    await tester.pump();
    await expectLater(add('/fixture/other'), throwsStateError);
    expect(profile.manualAccountCalls, isEmpty);
    expect(actions.authorized, isFalse);
    await actions.authorize(expectedDirectory: '/fixture/work');
    await tester.pump();

    final changes = <int>[];
    actions.addListener(() => changes.add(changes.length + 1));
    expect((await add('/fixture/work')).provider, 'imap');
    expect(profile.manualAccountCalls, hasLength(1));
    expect(changes, isNotEmpty);
    actions.dispose();
    await tester.pump();
  });

  testWidgets(
    'retirement holds the writer and suppresses stale creation results',
    (tester) async {
      final profile = FakeWritableProfile()
        ..pendingManualAccount = Completer<AccountSummary>();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      final adding = expectLater(
        actions.addManualAccount(
          profileDirectory: '/fixture/work',
          request: _request(),
        ),
        throwsStateError,
      );
      await tester.pump();
      expect(profile.manualAccountCalls, hasLength(1));
      actions.close();
      expect(profile.disposals, 0);
      profile.pendingManualAccount!.complete(
        const AccountSummary(
          id: 'created',
          email: 'mail@example.invalid',
          displayName: 'Mail',
          provider: 'imap',
        ),
      );
      await adding;
      await tester.pump();
      expect(profile.disposals, 1);
      expect(actions.authorized, isFalse);
      actions.dispose();
    },
  );

  testWidgets('a profile switch during creation hides the old-profile result', (
    tester,
  ) async {
    var directory = '/fixture/work';
    final profile = FakeWritableProfile()
      ..pendingManualAccount = Completer<AccountSummary>();
    final actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => directory,
      openProfile: ({required profileDir}) async => profile,
    );
    await actions.authorize(expectedDirectory: directory);
    await tester.pump();
    final adding = expectLater(
      actions.addManualAccount(
        profileDirectory: '/fixture/work',
        request: _request(),
      ),
      throwsStateError,
    );
    await tester.pump();
    directory = '/fixture/other';
    profile.pendingManualAccount!.complete(
      const AccountSummary(
        id: 'created',
        email: 'mail@example.invalid',
        displayName: 'Mail',
        provider: 'imap',
      ),
    );
    await adding;
    await tester.pump();
    expect(profile.disposals, 1);
    expect(actions.authorized, isFalse);
    actions.dispose();
  });
}

ManualAccountRequest _request() => const ManualAccountRequest(
  protocol: DraftIncomingProtocol.imap,
  email: 'mail@example.invalid',
  displayName: 'Mail',
  accountLabel: null,
  username: 'mail@example.invalid',
  password: 'fixture-secret',
  imapHost: 'imap.example.invalid',
  imapPort: 993,
  imapSecurity: DraftConnectionSecurity.tls,
  smtpHost: 'smtp.example.invalid',
  smtpPort: 465,
  smtpSecurity: DraftConnectionSecurity.tls,
);
