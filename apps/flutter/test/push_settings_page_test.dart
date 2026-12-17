import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/mail_editing_settings.dart';
import 'package:pebble/push_settings_page.dart';
import 'package:pebble/rust_api.dart';

class FakePushActions extends ProfileMailActions {
  FakePushActions() : super(loadDirectory: () async => '/synthetic/profile');

  var _authorized = false;
  var failSave = false;
  var saves = 0;
  var editRequests = 0;
  var rejectEditing = false;
  void revokeEditing() {
    _authorized = false;
    notifyListeners();
  }

  var registrations = 0;
  var watchSyncs = 0;
  var removals = 0;
  var failRemoval = false;
  var quarantined = 0;
  var quarantineForgotten = 0;
  var value = const PushSettings(
    enabled: false,
    serverUrl: 'https://push.example.test',
    deviceId: 'synthetic-device',
    registered: false,
    hasPushToken: false,
  );

  @override
  bool get authorized => _authorized;

  @override
  bool get pushRegistrationSupported => true;

  @override
  Future<PushSettings> registerPushDevice({
    required String directory,
    required PushSettings expected,
    required bool Function() isCurrent,
  }) async {
    registrations++;
    value = PushSettings(
      enabled: true,
      serverUrl: expected.serverUrl,
      deviceId: expected.deviceId,
      registered: true,
      hasPushToken: true,
    );
    return value;
  }

  @override
  Future<PushWatchSync> syncPushWatches({
    required String directory,
    required PushSettings expected,
    required bool Function() isCurrent,
  }) async {
    watchSyncs++;
    return const PushWatchSync(syncedCount: 2, failedCount: 1);
  }

  @override
  Future<PushSettings> unregisterPushDevice({
    required String directory,
    required PushSettings expected,
    required bool Function() isCurrent,
  }) async {
    removals++;
    if (failRemoval) throw StateError('PRIVATE_RELAY_RESPONSE');
    value = PushSettings(
      enabled: false,
      serverUrl: expected.serverUrl,
      deviceId: 'new-device',
      registered: false,
      hasPushToken: false,
    );
    return value;
  }

  @override
  Future<int> pushQuarantinedWatchCount({
    required String directory,
    required bool Function() isCurrent,
  }) async => quarantined;

  @override
  Future<void> forgetQuarantinedPushWatches({
    required String directory,
    required bool Function() isCurrent,
  }) async {
    quarantineForgotten++;
    quarantined = 0;
  }

  @override
  Future<bool> authorize({
    String? expectedDirectory,
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) async {
    if (restoreOnly) return _authorized;
    editRequests++;
    if (rejectEditing) return false;
    _authorized = true;
    notifyListeners();
    return true;
  }

  @override
  Future<PushSettings> pushSettings({
    required String directory,
    required bool Function() isCurrent,
  }) async {
    expect(directory, '/synthetic/profile');
    return value;
  }

  @override
  Future<PushSettings> savePushSettings({
    required String directory,
    required PushSettings expected,
    required bool enabled,
    required String serverUrl,
    required bool Function() isCurrent,
  }) async {
    saves++;
    if (failSave) throw StateError('fixture failure');
    value = PushSettings(
      enabled: enabled,
      serverUrl: serverUrl.trim().replaceFirst(RegExp(r'/+$'), ''),
      deviceId: expected.deviceId,
      platform: expected.platform,
      registered: expected.registered,
      hasPushToken: expected.hasPushToken,
      lastSyncedAt: expected.lastSyncedAt,
    );
    return value;
  }
}

void main() {
  testWidgets(
    'Gmail beta entry and lookups never request full library editing',
    (t) async {
      final actions = FakePushActions();
      addTearDown(actions.dispose);
      await t.pumpWidget(
        CupertinoApp(
          home: PushSettingsPage(
            actions: actions,
            gmailBetaSupported: true,
            loadGmailAccounts: () async =>
                (directory: '/synthetic/profile', accounts: <AccountSummary>[]),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Allow editing this profile?'), findsNothing);
      await t.tap(find.byKey(const ValueKey('open-gmail-invite-beta')));
      await t.pumpAndSettle();
      expect(find.text('Gmail alerts beta'), findsOneWidget);
      expect(
        find.text('There are no Gmail accounts in this library.'),
        findsOneWidget,
      );
      expect(actions.editRequests, 0);
      expect(actions.authorized, false);
    },
  );

  testWidgets(
    'ordinary push asks only on deliberate edit, respects cancel, rejection, revoke and new session',
    (t) async {
      final actions = FakePushActions();
      addTearDown(actions.dispose);
      Future<void> show(ProfileMailActions a) async {
        await t.pumpWidget(
          CupertinoApp(
            key: ObjectKey(a),
            home: PushSettingsPage(actions: a),
          ),
        );
        await t.pumpAndSettle();
      }

      final manage = find.byKey(const ValueKey('manage-ordinary-push'));
      final prompt = find.text('Allow editing this profile?');
      Future<void> choose(String name) async {
        await t.tap(manage);
        await t.pumpAndSettle();
        expect(prompt, findsOneWidget);
        await t.tap(find.text(name));
        await t.pumpAndSettle();
      }

      await show(actions);
      expect(prompt, findsNothing);
      await choose('Cancel');
      expect(actions.editRequests, 0);
      actions.rejectEditing = true;
      await choose('Allow editing');
      expect(actions.editRequests, 1);
      expect(actions.authorized, false);
      expect(find.textContaining('Editing could not start'), findsOneWidget);
      actions.rejectEditing = false;
      await choose('Allow editing');
      expect(actions.editRequests, 2);
      await t.pumpWidget(const CupertinoApp(home: SizedBox()));
      await show(actions);
      expect(prompt, findsNothing);
      expect(actions.editRequests, 2);
      actions.revokeEditing();
      await t.pumpAndSettle();
      expect(prompt, findsNothing);
      expect(manage, findsOneWidget);
      expect(find.byKey(const ValueKey('save-push-settings')), findsNothing);
      final next = FakePushActions();
      addTearDown(next.dispose);
      await show(next);
      expect(prompt, findsNothing);
      expect(next.editRequests, 0);
    },
  );

  testWidgets(
    'real mobile Settings navigation does not request editing on entry',
    (t) async {
      final actions = FakePushActions();
      addTearDown(actions.dispose);
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(
        CupertinoApp(
          home: MailEditingSettings(
            actions: actions,
            loadAccounts: () async => [],
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Allow editing this profile?'), findsNothing);
      expect(actions.editRequests, 0);
      final catalog = find.byKey(const ValueKey('settings-chapter-alerts'));
      await t.ensureVisible(catalog);
      await t.tap(catalog);
      await t.pumpAndSettle();
      expect(find.text('Allow editing this profile?'), findsNothing);
      final push = find.byKey(const ValueKey('open-push-settings'));
      await t.scrollUntilVisible(push, 180);
      await t.tap(push);
      await t.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('manage-ordinary-push')),
        findsOneWidget,
      );
      expect(find.text('Allow editing this profile?'), findsNothing);
      expect(actions.editRequests, 0);
    },
  );

  testWidgets('push settings load and save through the authorized profile', (
    tester,
  ) async {
    final actions = FakePushActions();
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(home: PushSettingsPage(actions: actions)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Allow editing this profile?'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('manage-ordinary-push')));
    await tester.pumpAndSettle();
    expect(find.text('Allow editing this profile?'), findsOneWidget);
    await tester.tap(find.text('Allow editing'));
    await tester.pumpAndSettle();
    expect(find.text('https://push.example.test'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('push-server-url')),
      'https://new-push.example.test/',
    );
    await tester.pump();
    final enabled = find.byKey(const ValueKey('push-enabled'));
    await tester.tap(enabled);
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey('save-push-settings')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('save-push-settings')));
    await tester.pumpAndSettle();
    expect(actions.saves, 1);
    expect(actions.value.enabled, isTrue);
    expect(actions.value.serverUrl, 'https://new-push.example.test');
    expect(find.text('Push settings saved.'), findsOneWidget);
  });

  testWidgets('failed push settings save retains input and can retry', (
    tester,
  ) async {
    final actions = FakePushActions()..failSave = true;
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(home: PushSettingsPage(actions: actions)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('manage-ordinary-push')));
    await tester.pumpAndSettle();
    expect(find.text('Allow editing this profile?'), findsOneWidget);
    await tester.tap(find.text('Allow editing'));
    await tester.pumpAndSettle();
    const changed = 'https://retry.example.test';
    await tester.enterText(
      find.byKey(const ValueKey('push-server-url')),
      changed,
    );
    await tester.pump();
    await tester.ensureVisible(
      find.byKey(const ValueKey('save-push-settings')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('save-push-settings')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Push settings were not saved'), findsOneWidget);
    expect(find.text(changed), findsOneWidget);
    actions.failSave = false;
    await tester.ensureVisible(
      find.byKey(const ValueKey('save-push-settings')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('save-push-settings')));
    await tester.pumpAndSettle();
    expect(actions.saves, 2);
    expect(find.text('Push settings saved.'), findsOneWidget);
  });

  testWidgets('quarantined watches are disclosed and forgotten by consent', (
    tester,
  ) async {
    final actions = FakePushActions()..quarantined = 2;
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(home: PushSettingsPage(actions: actions)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('manage-ordinary-push')));
    await tester.pumpAndSettle();
    expect(find.text('Allow editing this profile?'), findsOneWidget);
    await tester.tap(find.text('Allow editing'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('2 legacy watch IDs cannot be managed'),
      findsOneWidget,
    );
    final forget = find.byKey(const ValueKey('forget-quarantined-watches'));
    await tester.ensureVisible(forget);
    await tester.pump();
    await tester.tap(forget);
    await tester.pumpAndSettle();
    expect(find.text('Stop tracking unmanageable watches?'), findsOneWidget);
    expect(actions.quarantineForgotten, 0);
    await tester.ensureVisible(find.text('Continue'));
    await tester.pump();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(actions.quarantineForgotten, 1);
    expect(
      find.byKey(const ValueKey('forget-quarantined-watches')),
      findsNothing,
    );
    expect(
      find.text('Unmanageable watches are no longer tracked.'),
      findsOneWidget,
    );
  });

  testWidgets('push settings remain reachable with narrow Chinese large text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final actions = FakePushActions();
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(
        locale: const Locale('zh'),
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        supportedLocales: const [Locale('en'), Locale('zh')],
        theme: const CupertinoThemeData(brightness: Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2.2)),
          child: child!,
        ),
        home: PushSettingsPage(actions: actions),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('manage-ordinary-push')));
    await tester.pumpAndSettle();
    expect(find.text('允许编辑此资料库？'), findsOneWidget);
    await tester.tap(find.text('允许编辑'));
    await tester.pumpAndSettle();
    final url = find.byKey(const ValueKey('push-server-url'));
    await tester.ensureVisible(url);
    await tester.pump();
    expect(url.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Chinese watch consent discloses historical cleanup before dispatch',
    (tester) async {
      final actions = FakePushActions()
        .._authorized = true
        ..value = const PushSettings(
          enabled: true,
          serverUrl: 'https://push.example.test',
          deviceId: 'synthetic-device',
          registered: true,
          hasPushToken: true,
        );
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        CupertinoApp(
          locale: const Locale('zh'),
          supportedLocales: const [Locale('en'), Locale('zh')],
          localizationsDelegates: GlobalCupertinoLocalizations.delegates,
          home: PushSettingsPage(actions: actions),
        ),
      );
      await tester.pumpAndSettle();
      final watches = find.byKey(const ValueKey('sync-push-watches'));
      await tester.ensureVisible(watches);
      await tester.pump();
      await tester.tap(watches);
      await tester.pumpAndSettle();
      expect(find.textContaining('分页检查本设备的监听标识'), findsOneWidget);
      expect(find.textContaining('新增邮箱及凭据变更'), findsOneWidget);
      expect(find.textContaining('重新开启后需再次确认同步'), findsOneWidget);
      expect(actions.watchSyncs, 0);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(actions.watchSyncs, 0);
    },
  );

  testWidgets(
    'relay operations need separate consent and retain failed removals for retry',
    (tester) async {
      final actions = FakePushActions();
      actions.value = const PushSettings(
        enabled: true,
        serverUrl: 'https://push.example.test',
        deviceId: 'synthetic-device',
        registered: false,
        hasPushToken: false,
      );
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        CupertinoApp(home: PushSettingsPage(actions: actions)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('manage-ordinary-push')));
      await tester.pumpAndSettle();
      expect(find.text('Allow editing this profile?'), findsOneWidget);
      await tester.tap(find.text('Allow editing'));
      await tester.pumpAndSettle();
      final register = find.byKey(const ValueKey('register-push-device'));
      await tester.ensureVisible(register);
      await tester.pump();
      await tester.tap(register);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(actions.registrations, 0);
      await tester.tap(register);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Continue'));
      await tester.pump();
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(actions.registrations, 1);
      expect(actions.watchSyncs, 0);

      final watches = find.byKey(const ValueKey('sync-push-watches'));
      await tester.ensureVisible(watches);
      await tester.pump();
      await tester.tap(watches);
      await tester.pumpAndSettle();
      expect(find.textContaining('login tokens or passwords'), findsOneWidget);
      expect(
        find.textContaining('new mailboxes and changed credentials'),
        findsOneWidget,
      );
      expect(
        find.textContaining('re-enabling requires another confirmed sync'),
        findsOneWidget,
      );
      expect(
        find.textContaining('watches absent from this profile'),
        findsOneWidget,
      );
      expect(actions.watchSyncs, 0);
      await tester.ensureVisible(find.text('Continue'));
      await tester.pump();
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(actions.watchSyncs, 1);
      expect(find.text('2 mailbox watches synced; 1 failed.'), findsOneWidget);

      final remove = find.byKey(const ValueKey('unregister-push-device'));
      actions.failRemoval = true;
      await tester.ensureVisible(remove);
      await tester.pump();
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(actions.removals, 0);
      await tester.ensureVisible(find.text('Continue'));
      await tester.pump();
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(actions.value.registered, isTrue);
      expect(find.textContaining('retained for retry'), findsOneWidget);
      expect(find.textContaining('PRIVATE_RELAY_RESPONSE'), findsNothing);
      actions.failRemoval = false;
      await tester.tap(remove);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Continue'));
      await tester.pump();
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(actions.removals, 2);
      expect(actions.value.registered, isFalse);
    },
  );
}
