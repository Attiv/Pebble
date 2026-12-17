import 'dart:async';
import 'dart:io';
import 'package:pebble/sync_mode_preferences.dart';
import 'support/theme_preferences_fixture.dart';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

const _profileChannel = MethodChannel('pebble/test-notification-profile');
const _notificationChannel = MethodChannel('pebble/test-notifications');

class _NotifyStore extends MemoryThemeStorage {
  @override Future<bool?> getBool(String key) async=>values[key] as bool?;
  @override Future<void> setBool(String key,bool v) async{values[key]=v;}
}

class _Actions extends ProfileMailActions {
  _Actions({
    required super.channel,
    required super.notificationChannel,
    required super.loadDirectory,
    required super.openProfile,
    super.modePreferences,
  });
  @override
  bool get notificationsSupported => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProfileMailActions Function() getActions;
  ProfileMailActions? current;
  late FakeWritableProfile profile;
  late List<MethodCall> calls;
  late String directory;
  late bool allowed;
  late bool deliver;
  Completer<bool>? permission;
  Completer<bool>? testNotification;
  Completer<String>? pendingDirectory;

  setUp(() {
    calls = [];
    directory = '/fixture/work';
    allowed = true;
    deliver = true;
    permission = null;
    testNotification = null;
    pendingDirectory = null;
    profile = FakeWritableProfile();
    current = null;
    getActions = () {
      if (current != null) return current!;
      current = _Actions(
        channel: _profileChannel,
        notificationChannel: _notificationChannel,
        loadDirectory: () async =>
            pendingDirectory?.future ?? Future.value(directory),
        openProfile: ({required profileDir}) async => profile,
      );
      addTearDown(current!.dispose);
      return current!;
    };
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      _profileChannel,
      (call) async => call.method == 'authorizeProfileEditing' ? true : null,
    );
    messenger.setMockMethodCallHandler(_notificationChannel, (call) async {
      calls.add(call);
      if (call.method == 'setEnabled') {
        if (call.arguments != true) return false;
        return permission?.future ?? Future.value(allowed);
      }
      if (call.method == 'getStatus') {
        return allowed ? 'authorized' : 'denied';
      }
      if (call.method == 'requestPermission') {
        return allowed ? 'authorized' : 'denied';
      }
      if (!deliver) throw PlatformException(code: 'PRIVATE_NATIVE_ERROR');
      if (call.method == 'showTest') {
        return testNotification?.future ?? Future.value(true);
      }
      return true;
    });
  });
  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_profileChannel, null);
    messenger.setMockMethodCallHandler(_notificationChannel, null);
  });

  testWidgets(
    'push permission read/request remain separate from session notifications',
    (tester) async {
      final actions = getActions();
      expect(
        await actions.getMobilePushPermission(),
        NotificationPermissionStatus.authorized,
      );
      expect(
        await actions.requestMobilePushPermission(),
        NotificationPermissionStatus.authorized,
      );
      expect(calls.map((call) => call.method), [
        'getStatus',
        'requestPermission',
      ]);
      expect(actions.notificationsEnabled, isFalse);
    },
  );

  Future<void> enable(WidgetTester tester) async {
    await getActions().authorize();
    await tester.pump();
    expect(await getActions().setNotificationsEnabled(true), isTrue);
    await getActions().refreshNotificationStatus();
  }

  Future<void> sync(
    WidgetTester tester,
    List<MailboxSyncEvent> events, {
    bool fails = false,
  }) async {
    final controller = StreamController<MailboxSyncEvent>();
    profile.syncEvents = controller;
    final syncing = getActions().syncAccount(
      profileDirectory: '/fixture/work',
      accountId: 'work',
    );
    final result = fails ? expectLater(syncing, throwsStateError) : syncing;
    await tester.pump();
    for (final event in events) {
      controller.add(event);
    }
    unawaited(controller.close());
    await tester.pump();
    await result;
    await tester.pump();
  }

  const complete = MailboxSyncEvent(
    phase: MailboxSyncPhase.completed,
    unreadCount: 42,
    newMailCount: 3,
  );
  List<MethodCall> notifications() =>
      calls.where((call) => call.method == 'showNewMail').toList();

  testWidgets(
    'test notifications require opt-in and dispatch only the selected language',
    (tester) async {
      expect(await getActions().showTestNotification(chinese: true), isFalse);
      expect(calls, isEmpty);
      await getActions().authorize();
      expect(await getActions().showTestNotification(chinese: true), isFalse);
      expect(calls, isEmpty);
      await enable(tester);
      calls.clear();
      expect(await getActions().showTestNotification(chinese: true), isTrue);
      expect(calls.map((call) => call.method), ['getStatus', 'showTest']);
      expect(calls.last.arguments, {'chinese': true});
      expect(notifications(), isEmpty);
      deliver = false;
      expect(await getActions().showTestNotification(chinese: false), isFalse);
      expect(getActions().notificationsFailed, isFalse);
    },
  );

  testWidgets(
    'duplicate test requests do not queue a second native notification',
    (tester) async {
      await enable(tester);
      testNotification = Completer<bool>();
      final first = getActions().showTestNotification(chinese: false);
      await tester.pump();
      expect(await getActions().showTestNotification(chinese: false), isFalse);
      expect(calls.where((call) => call.method == 'showTest'), hasLength(1));
      testNotification!.complete(true);
      expect(await first, isTrue);
    },
  );

  testWidgets(
    'revoked system permission stops the test before native dispatch',
    (tester) async {
      await enable(tester);
      allowed = false;
      expect(await getActions().showTestNotification(chinese: false), isFalse);
      expect(calls.where((call) => call.method == 'showTest'), isEmpty);
      expect(getActions().notificationsEnabled, isFalse);
    },
  );

  testWidgets(
    'profile replacement during test preflight closes the old notification session',
    (tester) async {
      await enable(tester);
      pendingDirectory = Completer<String>();
      final sending = getActions().showTestNotification(chinese: false);
      await tester.pump();
      directory = '/fixture/other';
      pendingDirectory!.complete(directory);
      expect(await sending, isFalse);
      expect(getActions().authorized, isFalse);
      expect(calls.where((call) => call.method == 'showTest'), isEmpty);
    },
  );

  testWidgets('revocation after native submission rejects its stale success', (
    tester,
  ) async {
    await enable(tester);
    testNotification = Completer<bool>();
    final sending = getActions().showTestNotification(chinese: false);
    await tester.pump();
    expect(calls.where((call) => call.method == 'showTest'), hasLength(1));
    getActions().close();
    testNotification!.complete(true);
    expect(await sending, isFalse);
    expect(getActions().notificationsEnabled, isFalse);
  });

  testWidgets(
    'notifications require a separate authorized opt-in and only send counts',
    (tester) async {
      await expectLater(
        getActions().setNotificationsEnabled(true),
        throwsStateError,
      );
      expect(calls, isEmpty);
      await getActions().authorize();
      await sync(tester, [complete]);
      expect(notifications(), isEmpty);
      await getActions().setNotificationsEnabled(true);
      await getActions().refreshNotificationStatus();
      await sync(tester, [complete]);
      expect(notifications(), hasLength(1));
      expect(notifications().single.arguments, {'count': 3, 'chinese': false});
      expect(
        getActions().notificationPermission,
        NotificationPermissionStatus.authorized,
      );
      expect(getActions().foregroundSyncEnabled, isFalse);
    },
  );

  test('fresh session remembers denied opt-in without opening writer; off persists', ()async{
    final temp=await Directory.systemTemp.createTemp('pebble-notification-choice-');
    addTearDown(()=>temp.delete(recursive:true));
    final store=_NotifyStore();
    final prefs=SyncModePreferences(storage:store);
    await prefs.save(temp.path,RealtimeMode.manual,isCurrent:()=>true);
    _Actions controller()=>_Actions(channel:_profileChannel,notificationChannel:_notificationChannel,
      loadDirectory:()async=>temp.path,openProfile:({required profileDir}) async=>FakeWritableProfile(),modePreferences:prefs);
    final first=controller();
    await first.authorize(); allowed=false;
    expect(await first.setNotificationsEnabled(true),isFalse);
    expect(await prefs.loadNotificationsPreference(temp.path),true);
    expect(first.notificationPreferenceEnabled,true);expect(first.notificationsEnabled,false);
    first.dispose();
    final second=controller(); calls.clear();
    expect(await second.authorize(restoreOnly:true,autoStartSync:true),false);
    expect(second.authorized,false);expect(second.notificationPreferenceEnabled,true);expect(second.notificationsEnabled,false);
    expect(calls.where((c)=>c.method=='requestPermission'),isEmpty);
    allowed=true;await second.authorize();await Future<void>.delayed(const Duration(milliseconds:50));
    expect(second.notificationsEnabled,true);
    await second.setNotificationsEnabled(false);second.dispose();
    final third=controller();await third.authorize(restoreOnly:true,autoStartSync:true);
    expect(third.notificationPreferenceEnabled,false);expect(await prefs.loadNotificationsPreference(temp.path),false);third.dispose();
  });

  testWidgets('permission denial stays off and can be retried', (tester) async {
    await getActions().authorize();
    allowed = false;
    expect(await getActions().setNotificationsEnabled(true), isFalse);
    await getActions().refreshNotificationStatus();
    expect(getActions().notificationsEnabled, isFalse);
    expect(getActions().notificationsFailed, isTrue);
    expect(
      getActions().notificationPermission,
      NotificationPermissionStatus.denied,
    );
    await sync(tester, [complete]);
    expect(notifications(), isEmpty);
    allowed = true;
    expect(await getActions().setNotificationsEnabled(true), isTrue);
    expect(getActions().notificationsFailed, isFalse);
  });

  testWidgets('localized notification input contains only the eligible count', (
    tester,
  ) async {
    final dispatcher =
        TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher;
    dispatcher.localeTestValue = const Locale('zh', 'CN');
    addTearDown(dispatcher.clearLocaleTestValue);
    await enable(tester);
    await sync(tester, [complete]);
    expect(notifications(), hasLength(1));
    expect(notifications().single.arguments, {'count': 3, 'chinese': true});
  });

  testWidgets(
    'zero and missing counts stay silent despite processed and unread totals',
    (tester) async {
      await enable(tester);
      for (final count in [null, 0]) {
        await sync(tester, [
          const MailboxSyncEvent(
            phase: MailboxSyncPhase.processing,
            processed: 100,
          ),
          MailboxSyncEvent(
            phase: MailboxSyncPhase.completed,
            unreadCount: 42,
            newMailCount: count,
          ),
        ]);
      }
      expect(notifications(), isEmpty);
    },
  );

  testWidgets('failed and incomplete streams never notify', (tester) async {
    await enable(tester);
    for (final events in [
      <MailboxSyncEvent>[],
      [complete, const MailboxSyncEvent(phase: MailboxSyncPhase.failed)],
    ]) {
      await sync(tester, events, fails: true);
    }
    expect(notifications(), isEmpty);
  });

  testWidgets(
    'native notification failures do not fail or replay a completed sync',
    (tester) async {
      await enable(tester);
      deliver = false;
      await sync(tester, [complete]);
      expect(getActions().notificationsFailed, isTrue);
      expect(profile.syncCalls, ['work']);
      expect(getActions().authorized, isTrue);
    },
  );

  for (final close in [false, true]) {
    testWidgets(
      'pending permission cannot outlive ${close ? 'profile release' : 'disabling'}',
      (tester) async {
        await getActions().authorize();
        permission = Completer<bool>();
        final enabling = getActions().setNotificationsEnabled(true);
        await tester.pump();
        if (close) {
          getActions().close();
        } else {
          await getActions().setNotificationsEnabled(false);
        }
        permission!.complete(true);
        expect(await enabling, isFalse);
        expect(getActions().notificationsEnabled, isFalse);
        expect(
          calls.where(
            (call) => call.method == 'setEnabled' && call.arguments == false,
          ),
          isNotEmpty,
        );
      },
    );
  }

  for (final change in ['off', 're-enable', 'close', 'profile']) {
    testWidgets('in-flight sync does not notify after $change', (tester) async {
      await enable(tester);
      final controller = StreamController<MailboxSyncEvent>();
      profile.syncEvents = controller;
      final syncing = getActions().syncAccount(
        profileDirectory: '/fixture/work',
        accountId: 'work',
      );
      await tester.pump();
      if (change == 'close') {
        getActions().close();
      } else if (change == 'profile') {
        directory = '/fixture/other';
      } else {
        await getActions().setNotificationsEnabled(false);
        if (change == 're-enable') {
          await getActions().setNotificationsEnabled(true);
        }
      }
      controller.add(complete);
      unawaited(controller.close());
      if (change == 'close') {
        await expectLater(syncing, throwsStateError);
      } else {
        await syncing;
      }
      await tester.pump();
      expect(notifications(), isEmpty);
    });
  }

  testWidgets(
    'pending profile validation is invalidated before native dispatch',
    (tester) async {
      await enable(tester);
      pendingDirectory = Completer<String>();
      final enabling = getActions().setNotificationsEnabled(true);
      await tester.pump();
      await getActions().setNotificationsEnabled(false);
      pendingDirectory!.complete(directory);
      expect(await enabling, isFalse);
      expect(
        calls.where(
          (call) => call.method == 'setEnabled' && call.arguments == true,
        ),
        hasLength(1),
      );
    },
  );

  testWidgets('revoked system permission disables session delivery on resume', (
    tester,
  ) async {
    await enable(tester);
    expect(getActions().notificationsEnabled, isTrue);
    allowed = false;
    getActions().didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(
      getActions().notificationPermission,
      NotificationPermissionStatus.denied,
    );
    expect(getActions().notificationsEnabled, isFalse);
    expect(getActions().notificationsFailed, isTrue);
    expect(
      calls.where(
        (call) => call.method == 'setEnabled' && call.arguments == false,
      ),
      isNotEmpty,
    );
  });
}
