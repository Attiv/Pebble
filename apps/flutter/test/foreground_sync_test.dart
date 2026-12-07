import 'test_lifecycle.dart';

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile, FakeSyncWorker;
import 'mailbox_test.dart' show personal, work;

const _channel = MethodChannel('com.vitta.pebble/foreground-sync-test');
typedef _Accounts = ({String directory, List<AccountSummary> accounts});

class _PushProfile extends FakeWritableProfile {
  var pushEnabled = true;
  var pushRegistered = true;
  var pushHasToken = true;
  var pushPlatform = 'android';
  var failPush = false;
  var failPushSettings = false;
  Completer<PushSettings>? pendingPushSettings;
  Completer<void>? pendingPush;
  final pushWorkers = <MailSyncWorker>[];

  @override
  Future<PushSettings> pushSettings() async {
    if (failPushSettings) throw StateError('PRIVATE_PUSH_SETTINGS');
    return pendingPushSettings?.future ?? settings;
  }

  PushSettings get settings => PushSettings(
    enabled: pushEnabled,
    serverUrl: 'https://relay.example.invalid',
    deviceId: 'fixture-device',
    platform: pushPlatform,
    registered: pushRegistered,
    hasPushToken: pushHasToken,
  );

  @override
  Future<void> providerPush({required MailSyncWorker worker}) async {
    pushWorkers.add(worker);
    if (failPush) throw StateError('PRIVATE_PUSH_ERROR');
    if (pendingPush != null) await pendingPush!.future;
  }
}

class _ForegroundActions extends ProfileMailActions {
  _ForegroundActions(this.fixture)
    : super(
        channel: _channel,
        networkAvailability: () => fixture.network.stream,
        providerPushes: () => fixture.pushes.stream,
        loadDirectory: () async => fixture.directory,
        openProfile: ({required profileDir}) async => fixture.profile,
        loadSyncAccounts: () async {
          fixture.loads++;
          if (fixture.failLoad) throw StateError('PRIVATE_ACCOUNT_DETAILS');
          return fixture.pendingAccounts?.future ??
              (directory: fixture.directory, accounts: fixture.accounts);
        },
      );
  final _Fixture fixture;

  @override
  String? get providerPushPlatform => fixture.pushPlatform;

  @override
  bool get foregroundSyncRequiresResumed => true;
}

class _Fixture {
  _Fixture({this.pushPlatform = 'android'});

  final String? pushPlatform;
  final profile = _PushProfile();
  final network = StreamController<bool>.broadcast();
  final pushes = StreamController<String>.broadcast();
  late final actions = _ForegroundActions(this);
  var directory = '/fixture/work';
  var accounts = <AccountSummary>[work, personal];
  var loads = 0;
  var failLoad = false;
  Completer<_Accounts>? pendingAccounts;

  Future<void> authorize(WidgetTester tester) async {
    await actions.authorize();
    await tester.pump();
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final nativeCalls = <String>[];
  setUp(() {
    binding.setTestLifecycleState(AppLifecycleState.resumed);
    nativeCalls.clear();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      nativeCalls.add(call.method);
      return call.method == 'authorizeProfileEditing' ? true : null;
    });
  });
  tearDown(
    () =>
        binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null),
  );

  testWidgets(
    'iOS push hints require this host registration and foreground consent',
    (tester) async {
      final f = _Fixture(pushPlatform: 'ios')..accounts = [work];
      addTearDown(f.pushes.close);
      addTearDown(f.actions.dispose);
      f.profile.pushPlatform = 'ios';
      await f.authorize(tester);
      f.pushes.add(work.id);
      await tester.pump();
      expect(f.profile.pushWorkers, isEmpty);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      f.profile.pushPlatform = 'android';
      f.pushes.add(work.id);
      await tester.pump();
      expect(f.profile.pushWorkers, isEmpty);
      f.profile.pushPlatform = 'ios';
      f.profile.pushEnabled = false;
      f.pushes.add(work.id);
      await tester.pump();
      expect(f.profile.pushWorkers, isEmpty);
      f.profile.pushEnabled = true;
      f.pushes.add(work.id);
      await tester.pump();
      expect(f.profile.pushWorkers, [f.profile.workers.single]);
      expect(f.profile.triggeredWorkers, isEmpty);
      expect(f.profile.syncCalls, isEmpty);
      binding.setTestLifecycleState(AppLifecycleState.paused);
      f.pushes.add(work.id);
      await tester.pump();
      expect(f.profile.pushWorkers, hasLength(1));
    },
  );

  testWidgets('iOS push policy completion after revocation cannot dispatch', (
    tester,
  ) async {
    final f = _Fixture(pushPlatform: 'ios')..accounts = [work];
    addTearDown(f.pushes.close);
    addTearDown(f.actions.dispose);
    f.profile.pushPlatform = 'ios';
    await f.authorize(tester);
    f.actions.setForegroundSyncEnabled(true);
    await tester.pump();
    final pending = f.profile.pendingPushSettings = Completer<PushSettings>();
    f.pushes.add(work.id);
    await tester.pump();
    f.actions.close();
    await tester.pump();
    expect(f.profile.disposals, 0);
    pending.complete(f.profile.settings);
    await tester.pump();
    expect(f.profile.pushWorkers, isEmpty);
    expect(f.profile.disposals, 1);
  });

  testWidgets('desktop hosts ignore mobile provider push hints', (
    tester,
  ) async {
    final f = _Fixture(pushPlatform: null)..accounts = [work];
    addTearDown(f.pushes.close);
    addTearDown(f.actions.dispose);
    await f.authorize(tester);
    f.actions.setForegroundSyncEnabled(true);
    await tester.pump();
    f.pushes.add(work.id);
    await tester.pump();
    expect(f.profile.pushWorkers, isEmpty);
  });

  testWidgets('provider pushes require opt-in and target only their account', (
    tester,
  ) async {
    final f = _Fixture();
    addTearDown(f.pushes.close);
    addTearDown(f.actions.dispose);
    f.pushes.add(work.id);
    await f.authorize(tester);
    f.pushes.add(work.id);
    await tester.pump();
    expect(f.profile.pushWorkers, isEmpty);
    f.actions.setForegroundSyncEnabled(true);
    await tester.pump();
    f.pushes.add('foreign-account');
    f.pushes.add(work.id);
    await tester.pump();
    final workIndex = f.profile.workerStarts.indexWhere(
      (start) => start.$1 == work.id,
    );
    expect(f.profile.pushWorkers, [f.profile.workers[workIndex]]);
    expect(f.profile.triggeredWorkers, isEmpty);
    expect(f.profile.networkWorkers, isEmpty);
    expect(f.profile.syncCalls, isEmpty);
    f.actions.setForegroundSyncEnabled(false);
    f.pushes.add(personal.id);
    await tester.pump();
    expect(f.profile.pushWorkers, hasLength(1));
  });

  testWidgets(
    'provider pushes preserve saved push policy and paused sessions',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      addTearDown(f.pushes.close);
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      f.profile.pushEnabled = false;
      f.pushes.add(work.id);
      await tester.pump();
      f.profile.pushEnabled = true;
      f.profile.pushRegistered = false;
      f.pushes.add(work.id);
      await tester.pump();
      f.profile.pushRegistered = true;
      f.profile.pushHasToken = false;
      f.pushes.add(work.id);
      await tester.pump();
      f.profile.pushHasToken = true;
      f.profile.pushPlatform = 'ios';
      f.pushes.add(work.id);
      await tester.pump();
      f.profile.pushPlatform = 'android';
      binding.setTestLifecycleState(AppLifecycleState.paused);
      f.pushes.add(work.id);
      await tester.pump();
      expect(f.profile.pushWorkers, isEmpty);
      binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      f.pushes.add(work.id);
      await tester.pump();
      expect(f.profile.pushWorkers, [f.profile.workers.last]);
    },
  );

  testWidgets(
    'provider pushes coalesce per account and retain a revoked writer',
    (tester) async {
      final f = _Fixture();
      addTearDown(f.pushes.close);
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      f.profile.pendingPush = Completer<void>();
      f.pushes.add(work.id);
      await tester.pump();
      f.pushes.add(work.id);
      f.pushes.add(personal.id);
      await tester.pump();
      expect(f.profile.pushWorkers, hasLength(2));
      f.actions.close();
      await tester.pump();
      expect(f.profile.disposals, 0);
      f.profile.pendingPush!.complete();
      await tester.pump();
      expect(f.profile.disposals, 1);
      expect(f.profile.pushWorkers, hasLength(2));
    },
  );

  testWidgets('mode replacement invalidates a push awaiting saved policy', (
    tester,
  ) async {
    final f = _Fixture()..accounts = [work];
    addTearDown(f.pushes.close);
    addTearDown(f.actions.dispose);
    await f.authorize(tester);
    f.actions.setForegroundSyncEnabled(true);
    await tester.pump();
    final pending = f.profile.pendingPushSettings = Completer<PushSettings>();
    f.pushes.add(work.id);
    await tester.pump();
    await f.actions.setRealtimeMode(RealtimeMode.battery);
    await tester.pump();
    pending.complete(f.profile.settings);
    f.profile.pendingPushSettings = null;
    await tester.pump();
    expect(f.profile.pushWorkers, isEmpty);
    f.pushes.add(work.id);
    await tester.pump();
    expect(f.profile.pushWorkers, [f.profile.workers.last]);
  });

  testWidgets('changed profiles reject push hints and redact policy failures', (
    tester,
  ) async {
    final f = _Fixture()..accounts = [work];
    addTearDown(f.pushes.close);
    addTearDown(f.actions.dispose);
    await f.authorize(tester);
    f.actions.setForegroundSyncEnabled(true);
    await tester.pump();
    f.profile.failPushSettings = true;
    f.pushes.add(work.id);
    await tester.pump();
    expect(f.actions.foregroundSyncFailed, isTrue);
    expect(tester.takeException(), isNull);
    f.profile.failPushSettings = false;
    f.directory = '/fixture/other';
    f.pushes.add(work.id);
    await tester.pump();
    expect(f.actions.authorized, isFalse);
    expect(f.profile.pushWorkers, isEmpty);
  });

  testWidgets(
    'push stream and worker failures leave other accounts available',
    (tester) async {
      final f = _Fixture();
      addTearDown(f.pushes.close);
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      f.pushes.addError(StateError('PRIVATE_PUSH_STREAM'));
      await tester.pump();
      expect(f.profile.workers, hasLength(2));
      f.profile.failPush = true;
      f.pushes.add(work.id);
      await tester.pump();
      expect(f.actions.foregroundSyncFailed, isTrue);
      expect(tester.takeException(), isNull);
      f.profile.failPush = false;
      f.pushes.add(personal.id);
      await tester.pump();
      expect(f.profile.pushWorkers, hasLength(2));
      expect(f.profile.pushWorkers[0], isNot(same(f.profile.pushWorkers[1])));
    },
  );

  testWidgets('revocation before policy completes prevents provider dispatch', (
    tester,
  ) async {
    final f = _Fixture()..accounts = [work];
    addTearDown(f.pushes.close);
    addTearDown(f.actions.dispose);
    await f.authorize(tester);
    f.actions.setForegroundSyncEnabled(true);
    await tester.pump();
    final pending = f.profile.pendingPushSettings = Completer<PushSettings>();
    f.pushes.add(work.id);
    await tester.pump();
    f.actions.close();
    await tester.pump();
    expect(f.profile.disposals, 0);
    pending.complete(f.profile.settings);
    await tester.pump();
    expect(f.profile.pushWorkers, isEmpty);
    expect(f.profile.disposals, 1);
  });

  testWidgets(
    'network recovery is gated by opt-in and deduplicates available states',
    (tester) async {
      final f = _Fixture();
      addTearDown(f.network.close);
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.network.add(false);
      f.network.add(true);
      await tester.pump();
      expect(f.profile.networkWorkers, isEmpty);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      f.network.add(true);
      await tester.pump();
      expect(f.profile.networkWorkers, isEmpty);
      f.network.add(false);
      f.network.add(true);
      f.network.add(true);
      await tester.pump();
      expect(f.profile.networkWorkers, f.profile.workers);
      expect(f.profile.triggeredWorkers, isEmpty);
      expect(f.profile.syncCalls, isEmpty);
      f.actions.setForegroundSyncEnabled(false);
      f.network.add(false);
      f.network.add(true);
      await tester.pump();
      expect(f.profile.networkWorkers, hasLength(2));
    },
  );

  testWidgets(
    'resuming a focused session sends a scoped focus trigger to retained workers',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      expect(f.profile.focusWorkers, isEmpty);

      binding.setTestLifecycleState(AppLifecycleState.inactive);
      await tester.pump();
      binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pump();

      expect(f.profile.focusWorkers, [f.profile.workers.last]);
      expect(f.profile.networkWorkers, isEmpty);
    },
  );

  testWidgets(
    'focus-trigger failures affect only the current foreground session',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      f.profile.failFocus = true;
      binding.setTestLifecycleState(AppLifecycleState.inactive);
      await tester.pump();
      binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pump();

      expect(f.profile.focusWorkers, hasLength(1));
      expect(f.actions.foregroundSyncFailed, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'network recovery coalesces in-flight flaps and retains a revoked writer',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      addTearDown(f.network.close);
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      f.profile.pendingNetwork = Completer<void>();
      f.network.add(false);
      f.network.add(true);
      await tester.pump();
      f.network.add(false);
      f.network.add(true);
      await tester.pump();
      expect(f.profile.networkWorkers, hasLength(1));
      f.actions.close();
      await tester.pump();
      expect(f.profile.disposals, 0);
      f.profile.pendingNetwork!.complete();
      await tester.pump();
      expect(f.profile.disposals, 1);
      expect(f.profile.networkWorkers, hasLength(1));
    },
  );

  testWidgets(
    'changed profiles and suspended sessions reject network recovery',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      addTearDown(f.network.close);
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      binding.setTestLifecycleState(AppLifecycleState.paused);
      f.network.add(false);
      f.network.add(true);
      await tester.pump();
      expect(f.profile.networkWorkers, isEmpty);
      binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      f.directory = '/fixture/other';
      f.network.add(false);
      f.network.add(true);
      await tester.pump();
      expect(f.actions.authorized, isFalse);
      expect(f.profile.networkWorkers, isEmpty);
    },
  );

  testWidgets(
    'monitor errors preserve polling and one worker failure allows other recovery',
    (tester) async {
      final f = _Fixture();
      addTearDown(f.network.close);
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      f.network.addError(StateError('PRIVATE_NETWORK_ERROR'));
      await tester.pump();
      expect(f.profile.workers, hasLength(2));
      f.profile.failNetwork = true;
      f.network.add(false);
      f.network.add(true);
      await tester.pump();
      expect(f.profile.networkWorkers, hasLength(2));
      expect(f.actions.foregroundSyncFailed, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'changing sync mode replaces the network subscription for the current workers',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      addTearDown(f.network.close);
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      await f.actions.setRealtimeMode(RealtimeMode.battery);
      await tester.pump();
      f.network.add(false);
      f.network.add(true);
      await tester.pump();
      expect(f.profile.networkWorkers, [f.profile.workers.last]);
    },
  );

  testWidgets(
    'separate opt-in starts one Rust worker per account instead of a Dart polling pass',
    (tester) async {
      final f = _Fixture();
      addTearDown(f.actions.dispose);
      expect(() => f.actions.setForegroundSyncEnabled(true), throwsStateError);
      await f.authorize(tester);
      await tester.pump(const Duration(minutes: 2));
      expect(f.profile.workerStarts, isEmpty);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      expect(f.profile.workerStarts, [('work', 60), ('personal', 60)]);
      expect(f.profile.syncCalls, isEmpty);
      await tester.pump(const Duration(minutes: 2));
      expect(f.profile.workerStarts, hasLength(2));
      f.actions.setForegroundSyncEnabled(false);
      await tester.pump();
      expect(
        f.profile.workers.every((worker) => worker.stopRequests > 0),
        isTrue,
      );
      expect(
        f.profile.workers.every((worker) => worker.disposals == 1),
        isTrue,
      );
    },
  );

  testWidgets(
    'all non-resumed states stop workers and resume starts fresh workers only when enabled',
    (tester) async {
      final f = _Fixture();
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.detached,
      ]) {
        binding.setTestLifecycleState(state);
        await tester.pump();
        expect(
          f.profile.workers.every((worker) => worker.stopRequests > 0),
          isTrue,
        );
      }
      expect(f.profile.workerStarts, hasLength(2));
      binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(f.profile.workerStarts, hasLength(4));
      f.actions.setForegroundSyncEnabled(false);
      await tester.pump();
      binding.setTestLifecycleState(AppLifecycleState.inactive);
      binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(f.profile.workerStarts, hasLength(4));
    },
  );

  testWidgets(
    'mode changes stop and join the previous worker before replacing its interval',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      addTearDown(f.actions.dispose);
      f.profile.workerDrain = Completer<void>();
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      final old = f.profile.workers.single;
      await f.actions.setRealtimeMode(RealtimeMode.battery);
      await tester.pump();
      expect(old.stopRequests, greaterThan(0));
      expect(f.profile.workerStarts, [('work', 60)]);
      f.profile.workerDrain!.complete();
      f.profile.workerDrain = null;
      await tester.pump();
      expect(f.profile.workerStarts, [('work', 60), ('work', 300)]);
      expect(old.disposals, 1);
      await f.actions.setRealtimeMode(RealtimeMode.manual);
      await tester.pump();
      expect(f.actions.foregroundSyncEnabled, isFalse);
      expect(f.profile.workers.last.disposals, 1);
    },
  );

  testWidgets(
    'revocation retains the writer/native grant until an active worker drains and ignores late results',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      f.profile.workerDrain = Completer<void>();
      f.profile.completeWorkerPasses = false;
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      final worker = f.profile.workers.single;
      nativeCalls.clear();
      f.actions.close();
      expect(f.profile.disposals, 0);
      expect(nativeCalls, isNot(contains('releaseProfileEditing')));
      await expectLater(f.actions.authorize(), throwsStateError);
      worker.events.add(
        const MailSyncEvent(phase: MailSyncPhase.completed, unreadCount: 987),
      );
      f.profile.workerDrain!.complete();
      await tester.pump();
      expect(f.profile.disposals, 1);
      expect(nativeCalls, isNot(contains('setUnreadCount')));
      expect(nativeCalls, contains('releaseProfileEditing'));
      f.actions.dispose();
    },
  );

  testWidgets(
    'late account lists and delayed native starts cannot dispatch into a revoked session',
    (tester) async {
      final f = _Fixture()..pendingAccounts = Completer<_Accounts>();
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      f.actions.close();
      f.pendingAccounts!.complete((
        directory: '/fixture/work',
        accounts: [work],
      ));
      await tester.pump();
      expect(f.profile.workerStarts, isEmpty);
      f.actions.dispose();

      final delayed = _Fixture()..accounts = [work];
      delayed.profile.pendingWorkerStart = Completer<MailSyncWorker>();
      await delayed.authorize(tester);
      delayed.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      delayed.actions.close();
      expect(delayed.profile.disposals, 0);
      final worker = FakeSyncWorker();
      delayed.profile.pendingWorkerStart!.complete(worker);
      await tester.pump();
      expect(worker.stopRequests, greaterThan(0));
      expect(worker.disposals, 1);
      expect(delayed.profile.disposals, 1);
      delayed.actions.dispose();
    },
  );

  testWidgets(
    'account discovery errors and individual start failures stay retryable without starving other accounts',
    (tester) async {
      final f = _Fixture()..failLoad = true;
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      expect(f.actions.foregroundSyncFailed, isTrue);
      f.failLoad = false;
      f.profile.failedWorkerStarts.add('work');
      await tester.pump(const Duration(minutes: 1));
      expect(f.profile.workerStarts, [('work', 60), ('personal', 60)]);
      expect(f.actions.foregroundSyncFailed, isTrue);
      f.profile.failedWorkerStarts.clear();
      await tester.pump(const Duration(minutes: 1));
      expect(f.profile.workerStarts, [
        ('work', 60),
        ('personal', 60),
        ('work', 60),
      ]);
      expect(f.actions.foregroundSyncFailed, isFalse);
    },
  );

  testWidgets(
    'discovery stops removed accounts and profile changes revoke editing before new workers start',
    (tester) async {
      final f = _Fixture();
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      final removed = f.profile.workers[1];
      f.accounts = [work];
      await tester.pump(const Duration(minutes: 1));
      expect(removed.disposals, 1);
      expect(f.profile.workerStarts, hasLength(2));
      f.directory = '/fixture/other';
      await tester.pump(const Duration(minutes: 1));
      expect(f.actions.authorized, isFalse);
      expect(f.profile.workerStarts, hasLength(2));
    },
  );

  testWidgets(
    'worker pass results refresh badges and failures remain visible until that account recovers',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      final worker = f.profile.workers.single;
      worker.events.add(const MailSyncEvent(phase: MailSyncPhase.failed));
      await tester.pump();
      expect(f.actions.foregroundSyncFailed, isTrue);
      worker.events.add(const MailSyncEvent(phase: MailSyncPhase.preparing));
      await tester.pump();
      expect(f.actions.foregroundSyncRunning, isTrue);
      worker.events.add(
        const MailSyncEvent(phase: MailSyncPhase.completed, unreadCount: 7),
      );
      await tester.pump();
      expect(f.actions.foregroundSyncFailed, isFalse);
      expect(f.actions.foregroundSyncRunning, isFalse);
      expect(nativeCalls, contains('setUnreadCount'));
      expect(f.profile.retries, greaterThan(1));
    },
  );

  testWidgets(
    'manual mailbox sync triggers its existing worker and waits for that request',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      f.profile.pendingWorkerTrigger = Completer<int>();
      var finished = false;
      final syncing = f.actions
          .syncAccount(profileDirectory: '/fixture/work', accountId: 'work')
          .then((_) => finished = true);
      await tester.pump();
      expect(finished, isFalse);
      expect(f.profile.triggeredWorkers, [f.profile.workers.single]);
      expect(f.profile.syncCalls, isEmpty);
      f.profile.pendingWorkerTrigger!.complete(9);
      await syncing;
      expect(finished, isTrue);
      f.profile.failWorkerTrigger = true;
      await expectLater(
        f.actions.syncAccount(
          profileDirectory: '/fixture/work',
          accountId: 'work',
        ),
        throwsStateError,
      );
      expect(f.profile.syncCalls, isEmpty);
    },
  );

  testWidgets(
    'revoking editing during a manual trigger rejects the late result and retains its writer',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      f.profile.pendingWorkerTrigger = Completer<int>();
      final syncing = expectLater(
        f.actions.syncAccount(
          profileDirectory: '/fixture/work',
          accountId: 'work',
        ),
        throwsStateError,
      );
      await tester.pump();
      f.actions.close();
      await tester.pump();
      expect(f.profile.disposals, 0);
      f.profile.pendingWorkerTrigger!.complete(8);
      await syncing;
      await tester.pump();
      expect(f.profile.disposals, 1);
    },
  );

  testWidgets(
    'IMAP capability events update available-IDLE status and fallback clears it',
    (tester) async {
      final f = _Fixture()..accounts = [work];
      addTearDown(f.actions.dispose);
      await f.authorize(tester);
      f.actions.setForegroundSyncEnabled(true);
      await tester.pump();
      final worker = f.profile.workers.single;
      worker.events.add(const MailSyncEvent(phase: MailSyncPhase.imapIdle));
      await tester.pump();
      expect(f.actions.imapIdleAccountCount, 1);
      worker.events.add(const MailSyncEvent(phase: MailSyncPhase.imapPolling));
      await tester.pump();
      expect(f.actions.imapIdleAccountCount, 0);
      worker.events.add(const MailSyncEvent(phase: MailSyncPhase.imapIdle));
      await tester.pump();
      f.actions.setForegroundSyncEnabled(false);
      expect(f.actions.imapIdleAccountCount, 0);
    },
  );
}
