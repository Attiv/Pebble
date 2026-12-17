import 'test_lifecycle.dart';

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

const _channel = MethodChannel('pebble/test-background-profile');

class _MobileActions extends ProfileMailActions {
  _MobileActions(FakeWritableProfile profile)
    : super(
        channel: _channel,
        loadDirectory: () async => '/fixture/profile',
        openProfile: ({required profileDir}) async => profile,
      );

  @override
  bool get backgroundEditingSupported => true;
  @override
  bool get notificationsSupported => false;
  @override
  bool get pushRegistrationSupported => false;
}

class _DelayedRecovery extends FakeWritableProfile {
  final recovery=Completer<int>();
  int attempts=0;
  @override Future<int> recoverMobileForeground() {attempts++; return recovery.future;}
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    binding.setTestLifecycleState(AppLifecycleState.resumed);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          _channel,
          (call) async =>
              call.method == 'authorizeProfileEditing' ? true : null,
        );
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  testWidgets(
    'handoff flushes editors and preserves the authorization generation',
    (tester) async {
      final profile = FakeWritableProfile();
      final actions = _MobileActions(profile);
      await actions.authorize();
      await tester.pump();
      final generation = actions.authorizationGeneration;
      final flush = Completer<bool>();
      actions.addBackgroundFlush(() => flush.future);
      binding.setTestLifecycleState(AppLifecycleState.paused);
      await tester.pump();
      expect(profile.suspensions, 0);
      flush.complete(true);
      await tester.pump();
      expect(profile.suspensions, 1);
      expect(actions.editingPaused, isTrue);
      expect(actions.authorized, isTrue);
      binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(profile.resumptions, 1);
      expect(actions.editingPaused, isFalse);
      expect(actions.authorizationGeneration, generation);
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets('unsaved edits do not prevent releasing the writer lease', (
    tester,
  ) async {
    final profile = FakeWritableProfile();
    final actions = _MobileActions(profile);
    await actions.authorize();
    actions.addBackgroundFlush(() async => false);
    binding.setTestLifecycleState(AppLifecycleState.paused);
    await tester.pump();
    expect(profile.suspensions, 1);
    expect(actions.editingPaused, isTrue);
    expect(actions.authorized, isTrue);
    actions.dispose();
    await tester.pump();
  });

  testWidgets('pending foreground relay recovery never blocks the next background lease handoff', (tester) async {
    final profile = _DelayedRecovery();
    final actions = _MobileActions(profile);
    await actions.authorize(); await tester.pump();
    binding.setTestLifecycleState(AppLifecycleState.paused); await tester.pump();
    binding.setTestLifecycleState(AppLifecycleState.resumed); await tester.pump();
    expect(profile.attempts, 1);
    binding.setTestLifecycleState(AppLifecycleState.paused); await tester.pump();
    expect(profile.suspensions, 2);
    expect(profile.recovery.isCompleted, isFalse);
    profile.recovery.complete(0); await tester.pump();
    actions.dispose(); await tester.pump();
  });

  testWidgets(
    'a busy background writer keeps input authorized and permits explicit retry',
    (tester) async {
      final profile = FakeWritableProfile();
      final actions = _MobileActions(profile);
      await actions.authorize();
      binding.setTestLifecycleState(AppLifecycleState.paused);
      await tester.pump();
      profile.failResume = true;
      binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(actions.editingPaused, isTrue);
      expect(actions.authorized, isTrue);
      profile.failResume = false;
      expect(
        await actions.authorize(expectedDirectory: '/fixture/profile'),
        isTrue,
      );
      expect(actions.editingPaused, isFalse);
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'revocation waits for the in-flight lease transition before disposal',
    (tester) async {
      final profile = FakeWritableProfile()
        ..pendingSuspension = Completer<void>();
      final actions = _MobileActions(profile);
      await actions.authorize();
      await tester.pump();
      binding.setTestLifecycleState(AppLifecycleState.paused);
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      profile.pendingSuspension!.complete();
      await tester.pump();
      expect(profile.disposals, 1);
      expect(actions.authorized, isFalse);
      actions.dispose();
      await tester.pump();
    },
  );
}
