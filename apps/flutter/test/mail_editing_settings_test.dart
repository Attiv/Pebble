import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/desktop_background_mode.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/mail_editing_settings.dart';
import 'package:pebble/main.dart';

class FakeEditingActions extends ProfileMailActions {
  var mode = RealtimeMode.balanced;
  var modeStatus = SyncModePreferenceStatus.ready;
  var modeSaves = 0;
  var modeRetries = 0;
  var sessionGeneration = 0;
  var failModeSave = false;
  Completer<void>? pendingModeSave;
  @override
  RealtimeMode get realtimeMode => mode;
  @override
  int get authorizationGeneration => sessionGeneration;
  @override
  SyncModePreferenceStatus get syncModePreferenceStatus => modeStatus;
  @override
  bool get syncModePreferenceBusy =>
      modeStatus == SyncModePreferenceStatus.saving ||
      modeStatus == SyncModePreferenceStatus.loading;
  @override
  bool get canEnableForegroundSync =>
      mode != RealtimeMode.manual &&
      modeStatus != SyncModePreferenceStatus.loadError &&
      modeStatus != SyncModePreferenceStatus.loading;
  @override
  Future<void> setRealtimeMode(RealtimeMode value) async {
    modeSaves++;
    mode = value;
    modeStatus = SyncModePreferenceStatus.saving;
    notifyListeners();
    await pendingModeSave?.future;
    modeStatus = failModeSave
        ? SyncModePreferenceStatus.saveError
        : SyncModePreferenceStatus.saved;
    notifyListeners();
    if (failModeSave) throw StateError('PRIVATE_PREFERENCE_ERROR');
  }

  @override
  Future<void> retrySyncModePreference() async {
    modeRetries++;
    modeStatus = SyncModePreferenceStatus.ready;
    notifyListeners();
  }

  var enabled = false;
  var fail = false;
  var opens = 0;
  var closes = 0;
  var checks = 0;
  var foregroundEnabled = false;
  var foregroundRunning = false;
  var foregroundFailed = false;
  var notificationEnabled = false;
  var notificationFailed = false;
  var notificationAllowed = true;
  var notificationSupport = true;
  var pushPermissionReads = 0;
  var pushPermissionRequests = 0;
  NotificationPermissionStatus pushPermission =
      NotificationPermissionStatus.notDetermined;
  Completer<bool>? notificationPermissionRequest;
  @override
  bool get notificationsSupported => notificationSupport;
  @override
  bool get notificationsEnabled => notificationEnabled;
  @override
  bool get notificationsFailed => notificationFailed;
  @override
  Future<NotificationPermissionStatus> getMobilePushPermission() async {
    pushPermissionReads++;
    return pushPermission;
  }

  @override
  Future<NotificationPermissionStatus> requestMobilePushPermission() async {
    pushPermissionRequests++;
    pushPermission = NotificationPermissionStatus.authorized;
    return pushPermission;
  }

  @override
  Future<bool> setNotificationsEnabled(bool value) async {
    final allowed =
        await (notificationPermissionRequest?.future ??
            Future.value(notificationAllowed));
    notificationEnabled = value && allowed;
    notificationFailed = value && !allowed;
    notifyListeners();
    return notificationEnabled;
  }

  @override
  bool get foregroundSyncEnabled => foregroundEnabled;
  @override
  bool get foregroundSyncRunning => foregroundRunning;
  @override
  bool get foregroundSyncFailed => foregroundFailed;
  @override
  void setForegroundSyncEnabled(bool value) {
    foregroundEnabled = value;
    notifyListeners();
  }

  @override
  int? get pendingCount => enabled ? 3 : null;
  @override
  int? get failedCount => enabled ? 1 : null;
  @override
  Future<void> retry() async {
    checks++;
  }

  @override
  bool get authorized => enabled;
  @override
  Future<bool> authorize({String? expectedDirectory, bool restoreOnly = false, bool autoStartSync = false}) async {
    if (restoreOnly) return enabled;
    opens++;
    if (fail) throw StateError('fixture private key error');
    enabled = true;
    sessionGeneration++;
    notifyListeners();
    return true;
  }

  @override
  void close() {
    closes++;
    enabled = false;
    sessionGeneration++;
    foregroundEnabled = false;
    notificationEnabled = false;
    notifyListeners();
  }
}

void main() {
  for (final chinese in [false, true]) {
    testWidgets(
      'startup preference failure stays local and redacted, Chinese: $chinese',
      (tester) async {
        if (!desktopBackgroundMode.supported) return;
        const channel = MethodChannel('com.vitta.pebble/window');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          throw PlatformException(
            code: 'PRIVATE_NATIVE_ERROR',
            message: 'PRIVATE_NATIVE_DETAILS',
          );
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await desktopBackgroundMode.initialize();
        final previous = desktopBackgroundMode.startHiddenToTray;
        desktopBackgroundMode.startHiddenToTray = false;
        addTearDown(() => desktopBackgroundMode.startHiddenToTray = previous);
        final actions = FakeEditingActions();
        addTearDown(actions.dispose);
        await tester.pumpWidget(
          CupertinoApp(
            locale: Locale(chinese ? 'zh' : 'en'),
            supportedLocales: const [Locale('en'), Locale('zh')],
            localizationsDelegates: GlobalCupertinoLocalizations.delegates,
            theme: const CupertinoThemeData(brightness: Brightness.dark),
            home: MailSettingsControls(actions: actions),
          ),
        );
        final toggle = find.byKey(const ValueKey('start-hidden-to-tray'));
        await tester.ensureVisible(toggle);
        await tester.pump();
        calls.clear();
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(calls.single.method, 'canStartHiddenToTray');
        expect(
          find.textContaining(
            chinese ? '窗口偏好未能保存' : 'Window preferences could not be saved',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('PRIVATE_NATIVE'), findsNothing);
        expect(desktopBackgroundMode.startHiddenToTray, isFalse);
        expect(actions.opens, 0);
        expect(actions.foregroundEnabled, isFalse);
      },
    );
  }

  testWidgets(
    'sync mode choices save asynchronously and show redacted retry feedback',
    (tester) async {
      final actions = FakeEditingActions()..enabled = true;
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        CupertinoApp(home: MailSettingsControls(actions: actions)),
      );
      final mode = find.text('Foreground sync mode');
      await tester.ensureVisible(mode);
      await tester.pump();
      await tester.tap(mode);
      await tester.pumpAndSettle();
      actions.failModeSave = true;
      await tester.tap(find.text('Battery (5 min)'));
      await tester.pumpAndSettle();
      expect(actions.modeSaves, 1);
      expect(actions.mode, RealtimeMode.battery);
      expect(find.textContaining('temporary for this session'), findsOneWidget);
      expect(find.textContaining('PRIVATE_PREFERENCE_ERROR'), findsNothing);
      final retry = find.byKey(const ValueKey('retry-sync-mode-preference'));
      await tester.ensureVisible(retry);
      await tester.pump();
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(actions.modeRetries, 1);
      expect(find.textContaining('temporary for this session'), findsNothing);
    },
  );

  testWidgets('loading and manual modes keep automatic sync disabled', (
    tester,
  ) async {
    final actions = FakeEditingActions()
      ..enabled = true
      ..mode = RealtimeMode.manual;
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(home: MailSettingsControls(actions: actions)),
    );
    final toggle = find.byKey(const ValueKey('toggle-foreground-sync'));
    await tester.ensureVisible(toggle);
    await tester.pump();
    expect(tester.widget<CupertinoSwitch>(toggle).onChanged, isNull);
    actions.modeStatus = SyncModePreferenceStatus.loadError;
    actions.mode = RealtimeMode.balanced;
    actions.notifyListeners();
    await tester.pumpAndSettle();
    expect(tester.widget<CupertinoSwitch>(toggle).onChanged, isNull);
    expect(
      find.textContaining('Saved sync mode could not be loaded'),
      findsOneWidget,
    );
    actions.modeStatus = SyncModePreferenceStatus.loading;
    actions.notifyListeners();
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Foreground sync mode'));
    await tester.pump();
    await tester.tap(find.text('Foreground sync mode'));
    await tester.pumpAndSettle();
    expect(find.byType(CupertinoActionSheet), findsNothing);
  });

  testWidgets('legacy sync import is available only in an authorized session', (
    tester,
  ) async {
    final actions = FakeEditingActions();
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(home: MailSettingsControls(actions: actions)),
    );
    final tile = find.byKey(const ValueKey('import-legacy-sync-mode'));
    await tester.ensureVisible(tile);
    await tester.pump();
    expect(tester.widget<CupertinoListTile>(tile).onTap, isNull);

    actions.enabled = true;
    actions.notifyListeners();
    await tester.pumpAndSettle();
    expect(tester.widget<CupertinoListTile>(tile).onTap, isNotNull);
  });

  testWidgets(
    'revoked mode sheets cannot write into a replacement editing session',
    (tester) async {
      final actions = FakeEditingActions()..enabled = true;
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        CupertinoApp(home: MailSettingsControls(actions: actions)),
      );
      await tester.ensureVisible(find.text('Foreground sync mode'));
      await tester.pump();
      await tester.tap(find.text('Foreground sync mode'));
      await tester.pumpAndSettle();
      actions.close();
      await actions.authorize();
      await tester.tap(find.text('Battery (5 min)'));
      await tester.pumpAndSettle();
      expect(actions.modeSaves, 0);
    },
  );

  testWidgets('Chinese mode save failure offers the localized retry action', (
    tester,
  ) async {
    final actions = FakeEditingActions()
      ..enabled = true
      ..modeStatus = SyncModePreferenceStatus.saveError;
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(
        locale: const Locale('zh'),
        supportedLocales: const [Locale('zh')],
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        home: MailSettingsControls(actions: actions),
      ),
    );
    final retry = find.byKey(const ValueKey('retry-sync-mode-preference'));
    await tester.ensureVisible(retry);
    await tester.pump();
    expect(find.text('重试同步设置'), findsOneWidget);
    expect(find.textContaining('当前同步模式仅本次会话有效'), findsOneWidget);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(actions.modeRetries, 1);
  });

  testWidgets('push permission controls read and request OS permission only', (
    tester,
  ) async {
    final actions = FakeEditingActions();
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(home: MailSettingsControls(actions: actions)),
    );
    final read = find.byKey(const ValueKey('check-push-permission'));
    await tester.ensureVisible(read);
    await tester.pump();
    await tester.tap(read);
    await tester.pumpAndSettle();
    expect(actions.pushPermissionReads, 1);
    expect(find.text('Not determined'), findsOneWidget);
    final request = find.byKey(const ValueKey('request-push-permission'));
    await tester.ensureVisible(request);
    await tester.pump();
    await tester.tap(request);
    await tester.pumpAndSettle();
    expect(actions.pushPermissionRequests, 1);
    expect(find.text('Authorized'), findsOneWidget);
    expect(actions.notificationEnabled, isFalse);
  });

  testWidgets(
    'notification opt-in handles permission denial, retry and pending authorization',
    (tester) async {
      final actions = FakeEditingActions();
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        CupertinoApp(home: MailSettingsControls(actions: actions)),
      );
      final toggle = find.byKey(const ValueKey('toggle-mail-notifications'));
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.pump();
      expect(tester.widget<CupertinoSwitch>(toggle).onChanged, isNull);
      actions.enabled = true;
      actions.notificationAllowed = false;
      actions.notifyListeners();
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(actions.notificationEnabled, isFalse);
      expect(
        find.textContaining('Notifications are unavailable'),
        findsOneWidget,
      );
      actions.notificationPermissionRequest = Completer<bool>();
      await tester.ensureVisible(toggle);
      await tester.pump();
      await tester.tap(toggle);
      await tester.pump();
      expect(tester.widget<CupertinoSwitch>(toggle).onChanged, isNull);
      actions.notificationPermissionRequest!.complete(true);
      await tester.pumpAndSettle();
      expect(actions.notificationEnabled, isTrue);
      expect(
        find.textContaining('Notifications are unavailable'),
        findsNothing,
      );
      actions.notificationSupport = false;
      actions.notifyListeners();
      await tester.pumpAndSettle();
      expect(tester.widget<CupertinoSwitch>(toggle).onChanged, isNull);
    },
  );

  testWidgets('notification controls fit narrow Chinese dark large text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final actions = FakeEditingActions()..enabled = true;
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(
        locale: const Locale('zh'),
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        supportedLocales: const [Locale('en'), Locale('zh')],
        theme: const CupertinoThemeData(brightness: Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(3.2)),
          child: child!,
        ),
        home: MailSettingsControls(actions: actions),
      ),
    );
    final toggle = find.byKey(const ValueKey('toggle-mail-notifications'));
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.pump();
    expect(toggle.hitTestable(), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(actions.notificationEnabled, isTrue);
    expect(tester.takeException(), isNull);
  });

  for (final width in [390.0, 1100.0]) {
    testWidgets('settings share the shell writer at width $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final actions = FakeEditingActions()..enabled = true;
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        PebbleApp(
          locale: const Locale('en'),
          syncActions: actions,
          loadAccounts: () async => [],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('settings-chapter-sync')));
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('toggle-foreground-sync'));
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.pump();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(actions.foregroundEnabled, isTrue);
    });
  }

  testWidgets('foreground scheduling has a separate session-only opt-in', (
    tester,
  ) async {
    final actions = FakeEditingActions();
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(home: MailSettingsControls(actions: actions)),
    );
    final toggle = find.byKey(const ValueKey('toggle-foreground-sync'));
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.pump();
    expect(tester.widget<CupertinoSwitch>(toggle).onChanged, isNull);
    expect(actions.foregroundEnabled, isFalse);
    actions.enabled = true;
    actions.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(actions.foregroundEnabled, isTrue);
    expect(
      find.textContaining('later launches restore it and resume sync automatically'),
      findsOneWidget,
    );
    actions.foregroundFailed = true;
    actions.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.textContaining('Some accounts did not finish'), findsOneWidget);
    expect(find.textContaining('PRIVATE_'), findsNothing);
    actions.foregroundRunning = true;
    actions.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('Syncing accounts…'), findsOneWidget);
    actions.close();
    await tester.pumpAndSettle();
    expect(tester.widget<CupertinoSwitch>(toggle).value, isFalse);
    expect(find.text('Syncing accounts…'), findsNothing);
  });

  testWidgets(
    'foreground controls remain reachable in narrow Chinese large text',
    (tester) async {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final actions = FakeEditingActions()..enabled = true;
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        CupertinoApp(
          locale: const Locale('zh'),
          localizationsDelegates: GlobalCupertinoLocalizations.delegates,
          supportedLocales: const [Locale('en'), Locale('zh')],
          theme: const CupertinoThemeData(brightness: Brightness.dark),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(3.2)),
            child: child!,
          ),
          home: MailSettingsControls(actions: actions),
        ),
      );
      final toggle = find.byKey(const ValueKey('toggle-foreground-sync'));
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.pump();
      expect(toggle.hitTestable(), findsOneWidget);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(actions.foregroundEnabled, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'editing settings show pending counts and a reachable status check',
    (tester) async {
      final actions = FakeEditingActions()..enabled = true;
      await tester.pumpWidget(
        CupertinoApp(home: MailSettingsControls(actions: actions)),
      );
      expect(
        find.textContaining('Unsynced operations: 3; failed: 1.'),
        findsOneWidget,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('check-pending-mail')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('check-pending-mail')));
      await tester.pumpAndSettle();
      expect(actions.checks, 1);
    },
  );
  testWidgets('settings authorize and release the existing editing session', (
    tester,
  ) async {
    final actions = FakeEditingActions();
    await tester.pumpWidget(
      CupertinoApp(home: MailSettingsControls(actions: actions)),
    );
    expect(actions.opens, 0);
    await tester.ensureVisible(
      find.byKey(const ValueKey('toggle-profile-editing')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('toggle-profile-editing')));
    await tester.pumpAndSettle();
    expect(actions.opens, 1);
    expect(find.textContaining('changes are enabled'), findsOneWidget);
    await tester.ensureVisible(
      find.byKey(const ValueKey('toggle-profile-editing')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('toggle-profile-editing')));
    await tester.pumpAndSettle();
    expect(actions.closes, 1);
    expect(find.text('Mail browsing is currently read-only.'), findsOneWidget);
  });

  testWidgets(
    'settings redact permission failures and retain a working retry',
    (tester) async {
      final actions = FakeEditingActions()..fail = true;
      await tester.pumpWidget(
        CupertinoApp(home: MailSettingsControls(actions: actions)),
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('toggle-profile-editing')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('toggle-profile-editing')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Editing is unavailable'), findsOneWidget);
      expect(find.textContaining('fixture private key'), findsNothing);
      actions.fail = false;
      await tester.ensureVisible(
        find.byKey(const ValueKey('toggle-profile-editing')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('toggle-profile-editing')));
      await tester.pumpAndSettle();
      expect(actions.opens, 2);
      expect(actions.authorized, isTrue);
    },
  );

  testWidgets(
    'editing controls wrap at maximum text size in a narrow dark window',
    (tester) async {
      tester.view.physicalSize = const Size(320, 1500);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        CupertinoApp(
          theme: const CupertinoThemeData(brightness: Brightness.dark),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(3.2)),
            child: child!,
          ),
          home: MailSettingsControls(actions: FakeEditingActions()),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
}
