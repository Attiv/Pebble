import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

void main() {
  const channel = MethodChannel('pebble/test-proxy-settings');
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

  testWidgets(
    'proxy reads and saves require authorization and the original profile directory',
    (tester) async {
      final profile = FakeWritableProfile();
      var directory = '/fixture/work';
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => directory,
        openProfile: ({required profileDir}) async => profile,
      );
      Future<AccountProxyPreferences> read() => actions.getAccountProxySetting(
        profileDirectory: '/fixture/work',
        accountId: 'work',
      );
      Future<void> save() => actions.updateAccountProxySetting(
        profileDirectory: '/fixture/work',
        accountId: 'work',
        policy: AccountProxyPolicy.custom,
        host: '127.0.0.1',
        port: 1080,
      );
      await expectLater(read(), throwsStateError);
      await expectLater(save(), throwsStateError);
      expect(profile.proxyReads, isEmpty);
      expect(profile.proxyWrites, isEmpty);
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      expect((await read()).accountId, 'work');
      await save();
      expect(profile.proxyReads, ['work']);
      expect(profile.proxyWrites, [
        ('work', AccountProxyPolicy.custom, '127.0.0.1', 1080),
      ]);
      directory = '/fixture/other';
      await expectLater(save(), throwsStateError);
      await expectLater(read(), throwsStateError);
      expect(profile.proxyWrites, hasLength(1));
      expect(profile.proxyReads, hasLength(1));
      expect(actions.authorized, isFalse);
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'proxy read retirement holds the writer until completion and never returns revoked data',
    (tester) async {
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      profile.pendingProxyRead = Completer<AccountProxyPreferences>();
      final reading = actions.getAccountProxySetting(
        profileDirectory: '/fixture/work',
        accountId: 'work',
      );
      final rejected = expectLater(reading, throwsStateError);
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      await expectLater(actions.authorize(), throwsStateError);
      profile.pendingProxyRead!.complete(
        const AccountProxyPreferences(
          accountId: 'work',
          policy: AccountProxyPolicy.custom,
          host: 'proxy.example.invalid',
          port: 1080,
        ),
      );
      await rejected;
      await tester.pump();
      expect(profile.disposals, 1);
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'proxy write retirement retains native access and rejects the revoked completion',
    (tester) async {
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      profile.pendingProxyWrite = Completer<void>();
      final writing = actions.updateAccountProxySetting(
        profileDirectory: '/fixture/work',
        accountId: 'work',
        policy: AccountProxyPolicy.disabled,
      );
      final rejected = expectLater(writing, throwsStateError);
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      await expectLater(actions.authorize(), throwsStateError);
      profile.pendingProxyWrite!.complete();
      await rejected;
      await tester.pump();
      expect(profile.disposals, 1);
      expect(profile.proxyWrites.single, (
        'work',
        AccountProxyPolicy.disabled,
        null,
        null,
      ));
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'wrong-account proxy results and stale list directories are rejected',
    (tester) async {
      final profile = FakeWritableProfile()..proxyAccountId = 'other';
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      await expectLater(
        actions.getAccountProxySetting(
          profileDirectory: '/fixture/work',
          accountId: 'work',
        ),
        throwsStateError,
      );
      await expectLater(
        actions.getAccountProxySetting(
          profileDirectory: '/fixture/stale',
          accountId: 'work',
        ),
        throwsStateError,
      );
      expect(profile.proxyReads, ['work']);
      expect(profile.proxyWrites, isEmpty);
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'a stale settings page cannot dispatch proxy reads or writes after directory resolution',
    (tester) async {
      for (final writing in [false, true]) {
        final profile = FakeWritableProfile();
        final pending = Completer<String>();
        var deferred = false;
        var current = true;
        final actions = ProfileMailActions(
          channel: channel,
          loadDirectory: () =>
              deferred ? pending.future : Future.value('/fixture/work'),
          openProfile: ({required profileDir}) async => profile,
        );
        await actions.authorize();
        await tester.pump();
        deferred = true;
        final operation = writing
            ? actions.updateAccountProxySetting(
                profileDirectory: '/fixture/work',
                accountId: 'work',
                policy: AccountProxyPolicy.disabled,
                isCurrent: () => current,
              )
            : actions.getAccountProxySetting(
                profileDirectory: '/fixture/work',
                accountId: 'work',
                isCurrent: () => current,
              );
        final rejected = expectLater(operation, throwsStateError);
        current = false;
        pending.complete('/fixture/work');
        await rejected;
        expect(profile.proxyReads, isEmpty);
        expect(profile.proxyWrites, isEmpty);
        actions.dispose();
        await tester.pump();
      }
    },
  );

  testWidgets(
    'a profile switch during proxy IO rejects both read and saved-write completions',
    (tester) async {
      for (final writing in [false, true]) {
        final profile = FakeWritableProfile()
          ..pendingProxyRead = Completer<AccountProxyPreferences>()
          ..pendingProxyWrite = Completer<void>();
        var directory = '/fixture/work';
        final actions = ProfileMailActions(
          channel: channel,
          loadDirectory: () async => directory,
          openProfile: ({required profileDir}) async => profile,
        );
        await actions.authorize();
        await tester.pump();
        final operation = writing
            ? actions.updateAccountProxySetting(
                profileDirectory: '/fixture/work',
                accountId: 'work',
                policy: AccountProxyPolicy.disabled,
                isCurrent: () => true,
              )
            : actions.getAccountProxySetting(
                profileDirectory: '/fixture/work',
                accountId: 'work',
                isCurrent: () => true,
              );
        final rejected = expectLater(operation, throwsStateError);
        await tester.pump();
        directory = '/fixture/other';
        if (writing) {
          profile.pendingProxyWrite!.complete();
        } else {
          profile.pendingProxyRead!.complete(
            const AccountProxyPreferences(
              accountId: 'work',
              policy: AccountProxyPolicy.inherit,
            ),
          );
        }
        await rejected;
        expect(actions.authorized, isFalse);
        expect(profile.disposals, 1);
        actions.dispose();
        await tester.pump();
      }
    },
  );

  testWidgets(
    'closing during directory resolution never calls a disposed proxy reader or writer',
    (tester) async {
      for (final writing in [false, true]) {
        final profile = FakeWritableProfile();
        final pending = Completer<String>();
        var deferred = false;
        final actions = ProfileMailActions(
          channel: channel,
          loadDirectory: () =>
              deferred ? pending.future : Future.value('/fixture/work'),
          openProfile: ({required profileDir}) async => profile,
        );
        await actions.authorize();
        await tester.pump();
        deferred = true;
        final operation = writing
            ? actions.updateAccountProxySetting(
                profileDirectory: '/fixture/work',
                accountId: 'work',
                policy: AccountProxyPolicy.disabled,
              )
            : actions.getAccountProxySetting(
                profileDirectory: '/fixture/work',
                accountId: 'work',
              );
        final rejected = expectLater(operation, throwsStateError);
        actions.close();
        pending.complete('/fixture/work');
        await rejected;
        expect(profile.proxyReads, isEmpty);
        expect(profile.proxyWrites, isEmpty);
        actions.dispose();
        await tester.pump();
      }
    },
  );
}
