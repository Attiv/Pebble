import 'test_lifecycle.dart';

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart' show AccountSummary;
import 'package:pebble/sync_mode_preferences.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;
import 'mailbox_test.dart' show work;

const _channel = MethodChannel('pebble/test-sync-mode');

class _Preferences implements SyncModePreferences {
  final values = <String, RealtimeMode>{};
  final writes = <(String, RealtimeMode)>[];
  var failRead = false;
  var failWrite = false;
  Completer<void>? pendingRead;
  Completer<void>? beforeWrite;
  Completer<void>? pendingWrite;

  @override
  Future<RealtimeMode> load(String directory) async {
    final mode = values[directory] ?? RealtimeMode.balanced;
    await pendingRead?.future;
    if (failRead) throw StateError('PRIVATE_SYNC_MODE');
    return mode;
  }

  @override
  Future<void> save(
    String directory,
    RealtimeMode mode, {
    required bool Function() isCurrent,
  }) async {
    await beforeWrite?.future;
    if (!isCurrent()) throw StateError('PRIVATE_STALE_SCOPE');
    writes.add((directory, mode));
    await pendingWrite?.future;
    if (failWrite) throw StateError('PRIVATE_SYNC_MODE');
    values[directory] = mode;
  }

  @override
  Future<bool> importIfAbsent(
    String directory,
    RealtimeMode mode, {
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent()) throw StateError('PRIVATE_STALE_SCOPE');
    if (values.containsKey(directory)) return false;
    values[directory] = mode;
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Fixture {
  _Fixture({_Preferences? preferences})
    : preferences = preferences ?? _Preferences();
  final _Preferences preferences;
  var directory = '/fixture/work';
  var profile = FakeWritableProfile();
  var hasAccount = false;
  late final actions = ProfileMailActions(
    modePreferences: preferences,
    channel: _channel,
    networkAvailability: () => const Stream<bool>.empty(),
    loadDirectory: () async => directory,
    openProfile: ({required profileDir}) async => profile,
    loadSyncAccounts: () async => (
      directory: directory,
      accounts: hasAccount ? [work] : <AccountSummary>[],
    ),
  );
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    binding.setTestLifecycleState(AppLifecycleState.resumed);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _channel,
      (call) async => call.method == 'authorizeProfileEditing' ? true : null,
    );
  });
  tearDown(
    () =>
        binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null),
  );

  testWidgets('saved mode restores after authorization without enabling sync', (
    tester,
  ) async {
    final f = _Fixture()..hasAccount = true;
    f.preferences.values[f.directory] = RealtimeMode.battery;
    addTearDown(f.actions.dispose);
    await f.actions.authorize();
    await tester.pump();
    expect(f.actions.realtimeMode, RealtimeMode.battery);
    expect(f.actions.foregroundSyncEnabled, isFalse);
    expect(f.profile.workerStarts, isEmpty);
    expect(f.preferences.writes, isEmpty);
    f.actions.setForegroundSyncEnabled(true);
    await tester.pump();
    expect(f.profile.workerStarts, [('work', 300)]);
  });

  testWidgets(
    'mode persists across sessions while foreground permission resets',
    (tester) async {
      final f = _Fixture();
      addTearDown(f.actions.dispose);
      await f.actions.authorize();
      await f.actions.setRealtimeMode(RealtimeMode.battery);
      expect(
        f.actions.syncModePreferenceStatus,
        SyncModePreferenceStatus.saved,
      );
      expect(f.preferences.values[f.directory], RealtimeMode.battery);
      f.actions.close();
      await tester.pump();
      f.profile = FakeWritableProfile();
      await f.actions.authorize();
      expect(f.actions.realtimeMode, RealtimeMode.battery);
      expect(f.actions.foregroundSyncEnabled, isFalse);
    },
  );

  testWidgets('legacy mode import preserves session opt-in as disabled', (
    tester,
  ) async {
    final f = _Fixture()..hasAccount = true;
    addTearDown(f.actions.dispose);
    await f.actions.authorize();

    expect(await f.actions.importRealtimeMode(RealtimeMode.realtime), isTrue);
    await tester.pump();

    expect(f.actions.realtimeMode, RealtimeMode.realtime);
    expect(f.actions.foregroundSyncEnabled, isFalse);
    expect(f.profile.workerStarts, isEmpty);
    expect(f.preferences.values[f.directory], RealtimeMode.realtime);
    expect(await f.actions.importRealtimeMode(RealtimeMode.manual), isFalse);
    expect(f.actions.realtimeMode, RealtimeMode.realtime);
    expect(f.preferences.values[f.directory], RealtimeMode.realtime);
  });

  testWidgets(
    'manual mode cannot enable an automatic worker until a frequency is selected',
    (tester) async {
      final f = _Fixture()..hasAccount = true;
      f.preferences.values[f.directory] = RealtimeMode.manual;
      addTearDown(f.actions.dispose);
      await f.actions.authorize();
      expect(() => f.actions.setForegroundSyncEnabled(true), throwsStateError);
      await f.actions.setRealtimeMode(RealtimeMode.balanced);
      await tester.pump();
      expect(f.preferences.values[f.directory], RealtimeMode.balanced);
      expect(f.profile.workerStarts, [('work', 60)]);
      await f.actions.setRealtimeMode(RealtimeMode.manual);
      await tester.pump();
      expect(f.actions.foregroundSyncEnabled, isFalse);
      expect(f.preferences.values[f.directory], RealtimeMode.manual);
    },
  );

  testWidgets(
    'load failure leaves mail editing usable and requires retry or explicit replacement',
    (tester) async {
      final f = _Fixture();
      f.preferences.failRead = true;
      addTearDown(f.actions.dispose);
      expect(await f.actions.authorize(), isTrue);
      expect(
        f.actions.syncModePreferenceStatus,
        SyncModePreferenceStatus.loadError,
      );
      expect(() => f.actions.setForegroundSyncEnabled(true), throwsStateError);
      f.preferences.failRead = false;
      f.preferences.values[f.directory] = RealtimeMode.battery;
      await f.actions.retrySyncModePreference();
      expect(f.actions.realtimeMode, RealtimeMode.battery);
      expect(
        f.actions.syncModePreferenceStatus,
        SyncModePreferenceStatus.ready,
      );
      expect(f.actions.foregroundSyncEnabled, isFalse);
      expect(f.preferences.writes, isEmpty);
    },
  );

  testWidgets(
    'save failure keeps the temporary mode and retry does not restart its worker',
    (tester) async {
      final f = _Fixture()..hasAccount = true;
      f.preferences.values[f.directory] = RealtimeMode.balanced;
      addTearDown(f.actions.dispose);
      await f.actions.authorize();
      f.preferences.failWrite = true;
      await expectLater(
        f.actions.setRealtimeMode(RealtimeMode.battery),
        throwsStateError,
      );
      await tester.pump();
      expect(f.actions.realtimeMode, RealtimeMode.battery);
      expect(
        f.actions.syncModePreferenceStatus,
        SyncModePreferenceStatus.saveError,
      );
      expect(f.preferences.values[f.directory], RealtimeMode.balanced);
      f.preferences.failWrite = false;
      await f.actions.retrySyncModePreference();
      await tester.pump();
      expect(f.preferences.values[f.directory], RealtimeMode.battery);
      expect(f.profile.workerStarts, [('work', 300)]);
    },
  );

  testWidgets(
    'a pending save rejects concurrent choices and retains the revoked writer',
    (tester) async {
      final f = _Fixture();
      addTearDown(f.actions.dispose);
      await f.actions.authorize();
      f.preferences.pendingWrite = Completer<void>();
      final saving = expectLater(
        f.actions.setRealtimeMode(RealtimeMode.battery),
        throwsStateError,
      );
      await tester.pump();
      await expectLater(
        f.actions.setRealtimeMode(RealtimeMode.manual),
        throwsStateError,
      );
      f.actions.close();
      await tester.pump();
      expect(f.profile.disposals, 0);
      f.preferences.pendingWrite!.complete();
      await saving;
      await tester.pump();
      expect(f.profile.disposals, 1);
      expect(f.actions.realtimeMode, RealtimeMode.balanced);
      expect(
        f.actions.syncModePreferenceStatus,
        SyncModePreferenceStatus.ready,
      );
      expect(f.actions.foregroundSyncEnabled, isFalse);
      expect(f.preferences.writes, [('/fixture/work', RealtimeMode.battery)]);
    },
  );

  testWidgets('profile replacement before dispatch cannot retarget the save', (
    tester,
  ) async {
    final f = _Fixture();
    addTearDown(f.actions.dispose);
    await f.actions.authorize();
    f.directory = '/fixture/other';
    await expectLater(
      f.actions.setRealtimeMode(RealtimeMode.battery),
      throwsStateError,
    );
    expect(f.preferences.writes, isEmpty);
    expect(f.actions.authorized, isFalse);
  });

  testWidgets('revocation before preference dispatch prevents the write', (
    tester,
  ) async {
    final f = _Fixture();
    addTearDown(f.actions.dispose);
    await f.actions.authorize();
    f.preferences.beforeWrite = Completer<void>();
    final saving = expectLater(
      f.actions.setRealtimeMode(RealtimeMode.battery),
      throwsStateError,
    );
    await tester.pump();
    f.actions.close();
    f.preferences.beforeWrite!.complete();
    await saving;
    expect(f.preferences.writes, isEmpty);
  });

  testWidgets(
    'a late preference load cannot reopen or update a revoked session',
    (tester) async {
      final f = _Fixture();
      f.preferences.pendingRead = Completer<void>();
      f.preferences.values[f.directory] = RealtimeMode.manual;
      addTearDown(f.actions.dispose);
      final opening = f.actions.authorize();
      await tester.pump();
      expect(
        f.actions.syncModePreferenceStatus,
        SyncModePreferenceStatus.loading,
      );
      f.actions.close();
      f.preferences.pendingRead!.complete();
      expect(await opening, isFalse);
      expect(f.actions.authorized, isFalse);
      expect(f.actions.realtimeMode, RealtimeMode.balanced);
      expect(f.actions.foregroundSyncEnabled, isFalse);
    },
  );
}
