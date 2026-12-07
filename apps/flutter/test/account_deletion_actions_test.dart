import 'test_lifecycle.dart';

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

class _DeletionProfile extends FakeWritableProfile {
  final removals = <(String, String)>[];
  Completer<int?>? pendingRemoval;

  @override
  Future<int?> deleteAccount({
    required String accountId,
    required String expectedEmail,
  }) async {
    removals.add((accountId, expectedEmail));
    return pendingRemoval == null ? 2 : await pendingRemoval!.future;
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('pebble/test-account-deletion');
  final nativeCalls = <MethodCall>[];
  setUp(() {
    binding.setTestLifecycleState(AppLifecycleState.resumed);
    nativeCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          nativeCalls.add(call);
          return call.method == 'authorizeProfileEditing' ? true : null;
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets(
    'local deletion needs consent, current profile and current selection',
    (tester) async {
      final profile = _DeletionProfile();
      var directory = '/fixture/work';
      var current = true;
      final actions = ProfileMailActions(
        networkAvailability: () => const Stream<bool>.empty(),
        channel: channel,
        loadDirectory: () async => directory,
        openProfile: ({required profileDir}) async => profile,
      );
      addTearDown(actions.dispose);
      Future<void> remove() => actions.deleteAccount(
        profileDirectory: '/fixture/work',
        accountId: 'work',
        expectedEmail: 'work@example.invalid',
        isCurrent: () => current,
      );
      await expectLater(remove(), throwsStateError);
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      current = false;
      await expectLater(remove(), throwsStateError);
      current = true;
      directory = '/fixture/other';
      await expectLater(remove(), throwsStateError);
      expect(profile.removals, isEmpty);
      expect(actions.authorized, isFalse);
    },
  );

  testWidgets(
    'deletion pauses scheduling then refreshes the badge and listeners',
    (tester) async {
      final profile = _DeletionProfile()..pendingRemoval = Completer<int?>();
      var syncLoads = 0;
      final actions = ProfileMailActions(
        networkAvailability: () => const Stream<bool>.empty(),
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        loadSyncAccounts: () async {
          syncLoads++;
          return (directory: '/fixture/work', accounts: <AccountSummary>[]);
        },
        openProfile: ({required profileDir}) async => profile,
      );
      addTearDown(actions.dispose);
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      actions.setForegroundSyncEnabled(true);
      await tester.pump();
      var changes = 0;
      actions.addListener(() => changes++);
      final removing = actions.deleteAccount(
        profileDirectory: '/fixture/work',
        accountId: 'work',
        expectedEmail: 'work@example.invalid',
        isCurrent: () => true,
      );
      await tester.pump();
      expect(actions.foregroundSyncEnabled, isTrue);
      final pausedLoads = syncLoads;
      await tester.pump(const Duration(minutes: 2));
      expect(syncLoads, pausedLoads);
      expect(profile.removals, [('work', 'work@example.invalid')]);
      profile.pendingRemoval!.complete(2);
      await removing;
      await tester.pump();
      expect(actions.foregroundSyncEnabled, isTrue);
      expect(changes, greaterThan(0));
      expect(
        nativeCalls.any(
          (call) => call.method == 'setUnreadCount' && call.arguments == 2,
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'revocation retains the old writer and cannot restart a replacement session',
    (tester) async {
      final old = _DeletionProfile()..pendingRemoval = Completer<int?>();
      final replacement = _DeletionProfile();
      var opens = 0;
      final actions = ProfileMailActions(
        networkAvailability: () => const Stream<bool>.empty(),
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        loadSyncAccounts: () async =>
            (directory: '/fixture/work', accounts: <AccountSummary>[]),
        openProfile: ({required profileDir}) async =>
            opens++ == 0 ? old : replacement,
      );
      addTearDown(actions.dispose);
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      actions.setForegroundSyncEnabled(true);
      await tester.pump();
      final removing = expectLater(
        actions.deleteAccount(
          profileDirectory: '/fixture/work',
          accountId: 'work',
          expectedEmail: 'work@example.invalid',
          isCurrent: () => true,
        ),
        throwsStateError,
      );
      await tester.pump();
      actions.close();
      expect(old.disposals, 0);
      await expectLater(
        actions.authorize(expectedDirectory: '/fixture/work'),
        throwsStateError,
      );
      expect(opens, 1);
      old.pendingRemoval!.complete(2);
      await removing;
      await tester.pump();
      expect(old.disposals, 1);
      expect(replacement.removals, isEmpty);
      expect(actions.foregroundSyncEnabled, isFalse);
    },
  );

  testWidgets(
    'a profile switch during deletion rejects completion and redacts errors',
    (tester) async {
      final profile = _DeletionProfile()..pendingRemoval = Completer<int?>();
      var directory = '/fixture/work';
      final actions = ProfileMailActions(
        networkAvailability: () => const Stream<bool>.empty(),
        channel: channel,
        loadDirectory: () async => directory,
        openProfile: ({required profileDir}) async => profile,
      );
      addTearDown(actions.dispose);
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      final removing = expectLater(
        actions.deleteAccount(
          profileDirectory: '/fixture/work',
          accountId: 'work',
          expectedEmail: 'work@example.invalid',
          isCurrent: () => true,
        ),
        throwsA(
          predicate(
            (error) =>
                error is StateError && !error.toString().contains('SECRET'),
          ),
        ),
      );
      await tester.pump();
      directory = '/fixture/other';
      profile.pendingRemoval!.complete(2);
      await removing;
      expect(actions.authorized, isFalse);
      expect(profile.disposals, 1);
    },
  );

  testWidgets(
    'provider errors stay redacted and an explicit scheduling change wins',
    (tester) async {
      final profile = _DeletionProfile()..pendingRemoval = Completer<int?>();
      final actions = ProfileMailActions(
        networkAvailability: () => const Stream<bool>.empty(),
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        loadSyncAccounts: () async =>
            (directory: '/fixture/work', accounts: <AccountSummary>[]),
        openProfile: ({required profileDir}) async => profile,
      );
      addTearDown(actions.dispose);
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      actions.setForegroundSyncEnabled(true);
      await tester.pump();
      final removing = expectLater(
        actions.deleteAccount(
          profileDirectory: '/fixture/work',
          accountId: 'work',
          expectedEmail: 'work@example.invalid',
          isCurrent: () => true,
        ),
        throwsA(
          predicate(
            (error) =>
                error is StateError && !error.toString().contains('SECRET'),
          ),
        ),
      );
      await tester.pump();
      actions.setForegroundSyncEnabled(true);
      actions.setForegroundSyncEnabled(false);
      profile.pendingRemoval!.completeError(
        StateError('/private/SECRET-credentials'),
      );
      await removing;
      expect(actions.foregroundSyncEnabled, isFalse);
    },
  );
}
