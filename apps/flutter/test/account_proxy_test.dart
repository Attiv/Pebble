import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/account_proxy_editor.dart';
import 'package:pebble/rust_api.dart';

import 'account_names_test.dart' show NameActions;

const manualAccount = AccountSummary(
  id: 'work',
  email: 'work@example.invalid',
  displayName: 'Sender',
  provider: 'imap',
  accountLabel: 'Work',
);

class ProxyActions extends NameActions {
  var readFails = false;
  var writeFails = false;
  var wrongAccount = false;
  Completer<AccountProxyPreferences>? pendingRead;
  Completer<void>? pendingWrite;
  final reads = <(String, String)>[];
  final writes = <(String, String, AccountProxyPolicy, String?, int?)>[];
  var preferences = const AccountProxyPreferences(
    accountId: 'work',
    policy: AccountProxyPolicy.inherit,
  );

  @override
  Future<AccountProxyPreferences> getAccountProxySetting({
    required String profileDirectory,
    required String accountId,
    bool Function()? isCurrent,
  }) async {
    if (isCurrent?.call() == false) throw StateError('Stale account');
    reads.add((profileDirectory, accountId));
    if (readFails) throw StateError('SECRET-READ-ERROR');
    if (wrongAccount) {
      return const AccountProxyPreferences(
        accountId: 'other',
        policy: AccountProxyPolicy.inherit,
      );
    }
    return pendingRead?.future ?? Future.value(preferences);
  }

  @override
  Future<void> updateAccountProxySetting({
    required String profileDirectory,
    required String accountId,
    required AccountProxyPolicy policy,
    String? host,
    int? port,
    bool Function()? isCurrent,
  }) async {
    if (isCurrent?.call() == false) throw StateError('Stale account');
    writes.add((profileDirectory, accountId, policy, host, port));
    if (writeFails) throw StateError('SECRET-WRITE-ERROR');
    await pendingWrite?.future;
    preferences = AccountProxyPreferences(
      accountId: accountId,
      policy: policy,
      host: host,
      port: port,
    );
  }
}

Future<void> tapProxyKey(WidgetTester tester, String key) async {
  await tester.pumpAndSettle();
  final target = find.byKey(ValueKey(key));
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> showProxyAccount(
  WidgetTester tester,
  ProxyActions actions, {
  AccountSummary account = manualAccount,
  double scale = 1,
  Locale locale = const Locale('en'),
  Brightness brightness = Brightness.light,
}) async {
  await tester.pumpWidget(
    CupertinoApp(
      key: UniqueKey(),
      locale: locale,
      supportedLocales: const [Locale('en'), Locale('zh')],
      localizationsDelegates: GlobalCupertinoLocalizations.delegates,
      theme: CupertinoThemeData(brightness: brightness),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: AccountNamesPage(
        actions: actions,
        loadDirectory: () async => '/fixture/work',
        loadAccounts: () async => [account],
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tapProxyKey(tester, 'account-names-work');
}

Future<void> customProxy(
  WidgetTester tester, {
  String host = '127.0.0.1',
  String port = '1080',
}) async {
  await tapProxyKey(tester, 'account-proxy-custom');
  await tester.ensureVisible(find.byKey(const ValueKey('account-proxy-host')));
  await tester.enterText(
    find.byKey(const ValueKey('account-proxy-host')),
    host,
  );
  await tester.ensureVisible(find.byKey(const ValueKey('account-proxy-port')));
  await tester.enterText(
    find.byKey(const ValueKey('account-proxy-port')),
    port,
  );
  await tester.pumpAndSettle();
}

void main() {
  late bool previousHitTestPolicy;
  setUp(() {
    previousHitTestPolicy = WidgetController.hitTestWarningShouldBeFatal;
    WidgetController.hitTestWarningShouldBeFatal = true;
  });
  tearDown(
    () => WidgetController.hitTestWarningShouldBeFatal = previousHitTestPolicy,
  );

  testWidgets(
    'proxy reads require explicit authorization and denied consent never loads credentials',
    (tester) async {
      final actions = ProxyActions();
      await showProxyAccount(tester, actions);
      await tapProxyKey(tester, 'edit-account-proxy');
      expect(actions.reads, isEmpty);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(actions.opens, 0);
      actions.denied = true;
      await tapProxyKey(tester, 'edit-account-proxy');
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(actions.reads, isEmpty);
      actions.denied = false;
      await tapProxyKey(tester, 'edit-account-proxy');
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(actions.reads, [('/fixture/work', 'work')]);
      expect(
        find.byKey(const ValueKey('account-proxy-inherit')),
        findsOneWidget,
      );
      expect(actions.writes, isEmpty);
    },
  );

  testWidgets('manual and OAuth accounts expose their scoped proxy settings', (
    tester,
  ) async {
    for (final provider in ['imap', 'pop3', 'gmail', 'outlook']) {
      final actions = ProxyActions()..enabled = true;
      await showProxyAccount(
        tester,
        actions,
        account: AccountSummary(
          id: 'work',
          email: manualAccount.email,
          displayName: 'Sender',
          provider: provider,
        ),
      );
      expect(find.byKey(const ValueKey('edit-account-proxy')), findsOneWidget);
      expect(actions.reads, isEmpty);
      await tapProxyKey(tester, 'cancel-account-names');
    }
  });

  testWidgets(
    'custom disabled and inherited policies save independently of dirty names',
    (tester) async {
      final actions = ProxyActions()..enabled = true;
      await showProxyAccount(tester, actions);
      await tester.enterText(
        find.byKey(const ValueKey('account-label')),
        'Unsaved label',
      );
      await tapProxyKey(tester, 'edit-account-proxy');
      await customProxy(tester, host: ' 127.0.0.1 ', port: '1081');
      await tapProxyKey(tester, 'save-account-proxy');
      expect(actions.writes.single, (
        '/fixture/work',
        'work',
        AccountProxyPolicy.custom,
        '127.0.0.1',
        1081,
      ));
      expect(find.byType(AccountProxyEditor), findsNothing);
      expect(find.text('Unsaved label'), findsOneWidget);
      expect(actions.calls, isEmpty);
      for (final policy in [
        AccountProxyPolicy.disabled,
        AccountProxyPolicy.inherit,
      ]) {
        await tapProxyKey(tester, 'edit-account-proxy');
        await tapProxyKey(tester, 'account-proxy-${policy.name}');
        await tapProxyKey(tester, 'save-account-proxy');
        expect(actions.writes.last, (
          '/fixture/work',
          'work',
          policy,
          null,
          null,
        ));
      }
      await tapProxyKey(tester, 'cancel-account-names');
      expect(find.text('Discard changes?'), findsOneWidget);
    },
  );

  testWidgets('cancel preserves custom values until discard is confirmed', (
    tester,
  ) async {
    final actions = ProxyActions()..enabled = true;
    await showProxyAccount(tester, actions);
    await tapProxyKey(tester, 'edit-account-proxy');
    await customProxy(tester);
    await tapProxyKey(tester, 'cancel-account-proxy');
    expect(find.text('Discard proxy changes?'), findsOneWidget);
    await tester.tap(find.text('Keep editing'));
    await tester.pumpAndSettle();
    expect(find.text('127.0.0.1'), findsOneWidget);
    await tapProxyKey(tester, 'cancel-account-proxy');
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(find.byType(AccountProxyEditor), findsNothing);
    expect(actions.writes, isEmpty);
    expect(actions.calls, isEmpty);
  });

  testWidgets('invalid hosts and ports never dispatch a save', (tester) async {
    final actions = ProxyActions()..enabled = true;
    await showProxyAccount(tester, actions);
    await tapProxyKey(tester, 'edit-account-proxy');
    for (final input in [
      ('', '1080'),
      ('proxy', '0'),
      ('proxy', '65536'),
      ('proxy', '-1'),
      ('proxy', 'abc'),
      ('https://proxy', '1080'),
      ('user:password@proxy', '1080'),
    ]) {
      await customProxy(tester, host: input.$1, port: input.$2);
      await tapProxyKey(tester, 'save-account-proxy');
      expect(actions.writes, isEmpty);
      expect(find.textContaining('port from 1 to 65535'), findsOneWidget);
    }
    await customProxy(tester, port: '65535');
    await tapProxyKey(tester, 'save-account-proxy');
    expect(actions.writes.single.$5, 65535);
  });

  testWidgets(
    'read failures are redacted and a scoped retry reloads settings',
    (tester) async {
      final actions = ProxyActions()
        ..enabled = true
        ..readFails = true;
      await showProxyAccount(tester, actions);
      await tapProxyKey(tester, 'edit-account-proxy');
      expect(
        find.textContaining('Could not load proxy settings'),
        findsOneWidget,
      );
      expect(find.textContaining('SECRET'), findsNothing);
      actions.readFails = false;
      await tapProxyKey(tester, 'retry-account-proxy');
      expect(actions.reads, hasLength(2));
      expect(
        find.byKey(const ValueKey('account-proxy-custom')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'wrong-account proxy data is rejected before it reaches the form',
    (tester) async {
      final actions = ProxyActions()
        ..enabled = true
        ..wrongAccount = true;
      await showProxyAccount(tester, actions);
      await tapProxyKey(tester, 'edit-account-proxy');
      expect(
        find.textContaining('Could not load proxy settings'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('account-proxy-custom')), findsNothing);
      expect(actions.writes, isEmpty);
    },
  );

  testWidgets('failed writes keep edited values and support redacted retry', (
    tester,
  ) async {
    final actions = ProxyActions()
      ..enabled = true
      ..writeFails = true;
    await showProxyAccount(tester, actions);
    await tapProxyKey(tester, 'edit-account-proxy');
    await customProxy(tester);
    await tapProxyKey(tester, 'save-account-proxy');
    expect(
      find.textContaining('Could not save proxy settings'),
      findsOneWidget,
    );
    expect(find.textContaining('SECRET'), findsNothing);
    expect(find.text('127.0.0.1'), findsOneWidget);
    actions.writeFails = false;
    await tapProxyKey(tester, 'save-account-proxy');
    expect(actions.writes, hasLength(2));
    expect(find.byType(AccountProxyEditor), findsNothing);
  });

  testWidgets(
    'pending writes block duplicate saves dismissal and parent changes',
    (tester) async {
      final actions = ProxyActions()
        ..enabled = true
        ..pendingWrite = Completer<void>();
      await showProxyAccount(tester, actions);
      await tapProxyKey(tester, 'edit-account-proxy');
      await customProxy(tester);
      final save = tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('save-account-proxy')),
          )
          .onPressed!;
      save();
      save();
      await tester.pumpAndSettle();
      expect(actions.writes, hasLength(1));
      for (final key in [
        'save-account-proxy',
        'cancel-account-proxy',
        'save-account-names',
        'edit-account-proxy',
      ]) {
        expect(
          tester.widget<CupertinoButton>(find.byKey(ValueKey(key))).onPressed,
          isNull,
        );
      }
      actions.pendingWrite!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AccountProxyEditor), findsNothing);
      expect(actions.calls, isEmpty);
    },
  );

  for (final writing in [false, true]) {
    testWidgets(
      'obsolete ${writing ? 'write' : 'read'} completion cannot change or close another account page',
      (tester) async {
        final actions = ProxyActions()..enabled = true;
        if (writing) {
          actions.pendingWrite = Completer<void>();
        } else {
          actions.pendingRead = Completer<AccountProxyPreferences>();
        }
        final visible = ValueNotifier(true);
        await tester.pumpWidget(
          CupertinoApp(
            home: ValueListenableBuilder<bool>(
              valueListenable: visible,
              builder: (context, current, _) => current
                  ? AccountNamesPage(
                      actions: actions,
                      loadDirectory: () async => '/fixture/work',
                      loadAccounts: () async => [manualAccount],
                    )
                  : const SizedBox(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tapProxyKey(tester, 'account-names-work');
        await tapProxyKey(tester, 'edit-account-proxy');
        if (writing) {
          await customProxy(tester);
          await tapProxyKey(tester, 'save-account-proxy');
        }
        visible.value = false;
        await tester.pumpAndSettle();
        if (writing) {
          actions.pendingWrite!.complete();
        } else {
          actions.pendingRead!.complete(
            const AccountProxyPreferences(
              accountId: 'work',
              policy: AccountProxyPolicy.custom,
              host: 'stale.example.invalid',
              port: 1080,
            ),
          );
        }
        await tester.pumpAndSettle();
        expect(find.byType(AccountProxyEditor), findsOneWidget);
        expect(find.text('stale.example.invalid'), findsNothing);
        expect(find.byKey(const ValueKey('save-account-proxy')), findsNothing);
        await tapProxyKey(tester, 'cancel-account-proxy');
        await tapProxyKey(tester, 'cancel-account-names');
        visible.dispose();
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'Chinese dark proxy form scrolls with keyboard and 3.2x text and stays bounded on desktop',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final actions = ProxyActions()..enabled = true;
      await showProxyAccount(
        tester,
        actions,
        scale: 3.2,
        locale: const Locale('zh'),
        brightness: Brightness.dark,
      );
      await tapProxyKey(tester, 'edit-account-proxy');
      await customProxy(tester);
      await tapProxyKey(tester, 'save-account-proxy');
      expect(actions.writes, hasLength(1));
      expect(find.byType(AccountProxyEditor), findsNothing);
      tester.view.physicalSize = const Size(1400, 900);
      await tapProxyKey(tester, 'edit-account-proxy');
      final surface = find.descendant(
        of: find.byType(AccountProxyEditor),
        matching: find.byType(CupertinoPopupSurface),
      );
      expect(tester.getSize(surface).width, lessThanOrEqualTo(600));
      expect(tester.takeException(), isNull);
    },
  );
}
