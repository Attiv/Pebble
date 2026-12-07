import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

AccountSummary _account({
  String id = 'work',
  String email = 'work@example.invalid',
  String color = '#22c55e',
}) => AccountSummary(
  id: id,
  email: email,
  displayName: 'Work',
  provider: 'gmail',
  color: color,
);

class _ColorProfile extends FakeWritableProfile {
  final colors = <(String, String, String?, String)>[];
  AccountSummary? result;
  Completer<AccountSummary>? pendingColor;

  @override
  Future<AccountSummary> updateAccountColor({
    required String accountId,
    required String expectedEmail,
    String? expectedColor,
    required String color,
  }) async {
    colors.add((accountId, expectedEmail, expectedColor, color));
    return pendingColor == null
        ? result ?? _account(color: color)
        : await pendingColor!.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('pebble/test-account-color');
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
    'color updates require authorization and retain the exact displayed snapshot',
    (tester) async {
      final profile = _ColorProfile();
      var current = true;
      var directory = '/fixture/work';
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => directory,
        openProfile: ({required profileDir}) async => profile,
      );
      addTearDown(actions.dispose);
      Future<AccountSummary> save() => actions.updateAccountColor(
        profileDirectory: '/fixture/work',
        accountId: 'work',
        expectedEmail: 'work@example.invalid',
        expectedColor: null,
        color: '#22c55e',
        isCurrent: () => current,
      );
      await expectLater(save(), throwsStateError);
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      expect((await save()).color, '#22c55e');
      expect(profile.colors, [
        ('work', 'work@example.invalid', null, '#22c55e'),
      ]);
      current = false;
      await expectLater(save(), throwsStateError);
      current = true;
      directory = '/fixture/other';
      await expectLater(save(), throwsStateError);
      expect(profile.colors, hasLength(1));
      expect(actions.authorized, isFalse);
    },
  );

  testWidgets(
    'foreign returned account, identity and color are rejected with redacted errors',
    (tester) async {
      final profile = _ColorProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      addTearDown(actions.dispose);
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      for (final invalid in [
        _account(id: 'other'),
        _account(email: 'other@example.invalid'),
        _account(color: '#654321'),
      ]) {
        profile.result = invalid;
        await expectLater(
          actions.updateAccountColor(
            profileDirectory: '/fixture/work',
            accountId: 'work',
            expectedEmail: 'work@example.invalid',
            expectedColor: '#123456',
            color: '#22c55e',
            isCurrent: () => true,
          ),
          throwsA(
            predicate(
              (error) => error is StateError && error.message == 'Account color could not be saved. Refresh the accounts and retry.',
            ),
          ),
        );
      }
    },
  );

  testWidgets(
    'revoked color writes retain their writer until the result drains',
    (tester) async {
      final profile = _ColorProfile()
        ..pendingColor = Completer<AccountSummary>();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      addTearDown(actions.dispose);
      await actions.authorize(expectedDirectory: '/fixture/work');
      await tester.pump();
      final writing = expectLater(
        actions.updateAccountColor(
          profileDirectory: '/fixture/work',
          accountId: 'work',
          expectedEmail: 'work@example.invalid',
          expectedColor: null,
          color: '#22c55e',
          isCurrent: () => true,
        ),
        throwsStateError,
      );
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      profile.pendingColor!.complete(_account());
      await writing;
      await tester.pump();
      expect(profile.disposals, 1);
    },
  );
}
