import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/account_incoming_editor.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/rust_api.dart';

import 'account_names_test.dart' show NameActions;

const _account = AccountSummary(
  id: 'work',
  email: 'work@example.invalid',
  displayName: 'Work',
  provider: 'imap',
);
const _settings = AccountIncomingSettings(
  accountId: 'work',
  host: 'imap.example.invalid',
  port: 993,
  username: 'incoming-login',
  security: DraftConnectionSecurity.tls,
);

class _IncomingActions extends NameActions {
  final saves =
      <(AccountIncomingSettings, int, DraftConnectionSecurity, String)>[];
  final probes =
      <(AccountIncomingSettings, int, DraftConnectionSecurity, String)>[];
  Completer<void>? pendingSave;
  bool saveFails = false;

  void revoke() {
    enabled = false;
    notifyListeners();
  }

  @override
  Future<AccountIncomingSettings> getManualIncomingSettings({
    required String profileDirectory,
    required String accountId,
    required bool Function() isCurrent,
  }) async => _settings;

  @override
  Future<void> updateManualIncomingSettings({
    required String profileDirectory,
    required String accountId,
    required AccountIncomingSettings expected,
    required int port,
    required DraftConnectionSecurity security,
    required String password,
    required bool Function() isCurrent,
  }) async {
    saves.add((expected, port, security, password));
    await pendingSave?.future;
    if (saveFails) throw StateError('SECRET-PROFILE');
  }

  @override
  Future<void> testManualIncomingSettings({
    required String profileDirectory,
    required String accountId,
    required AccountIncomingSettings expected,
    required int port,
    required DraftConnectionSecurity security,
    required String password,
    required bool Function() isCurrent,
  }) async => probes.add((expected, port, security, password));
}

void main() {
  Finder key(String name) => find.byKey(ValueKey(name));
  Future<void> tap(WidgetTester tester, String name) async {
    final target = key(name);
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    expect(target.hitTestable(), findsOneWidget);
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester, String name, String value) async {
    await tester.ensureVisible(key(name));
    await tester.enterText(key(name), value);
    await tester.pumpAndSettle();
  }

  Future<void> tapAccountAction(WidgetTester tester, String name) async {
    await tester.ensureVisible(key(name));
    await tester.pumpAndSettle();
    await tester.tap(key(name));
    await tester.pumpAndSettle();
  }

  Future<void> passwords(WidgetTester tester) async {
    await enter(tester, 'account-incoming-password', 'explicit-fixture-secret');
    await enter(tester, 'account-incoming-repeat', 'explicit-fixture-secret');
  }

  Future<ValueNotifier<bool>> showEditor(
    WidgetTester tester,
    _IncomingActions actions, {
    bool large = false,
  }) async {
    final current = ValueNotifier(true);
    await tester.pumpWidget(
      CupertinoApp(
        locale: Locale(large ? 'zh' : 'en'),
        supportedLocales: const [Locale('en'), Locale('zh')],
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        theme: CupertinoThemeData(
          brightness: large ? Brightness.dark : Brightness.light,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(large ? 3.2 : 1),
            viewInsets: EdgeInsets.only(bottom: large ? 180 : 0),
          ),
          child: child!,
        ),
        home: Builder(
          builder: (context) => CupertinoPageScaffold(
            child: CupertinoButton(
              key: const ValueKey('open-editor'),
              onPressed: () => showCupertinoModalPopup<bool>(
                context: context,
                barrierDismissible: false,
                builder: (_) => AccountIncomingEditor(
                  account: _account,
                  directory: '/fixture/work',
                  current: current,
                  isCurrent: () => current.value,
                  actions: actions,
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tap(tester, 'open-editor');
    return current;
  }

  testWidgets(
    'incoming settings keep mailbox identity and check before saving',
    (tester) async {
      final actions = _IncomingActions()..enabled = true;
      addTearDown(actions.dispose);
      final current = await showEditor(tester, actions);
      addTearDown(current.dispose);
      expect(find.text('imap.example.invalid'), findsOneWidget);
      expect(find.text('incoming-login'), findsOneWidget);
      await enter(tester, 'account-incoming-port', '143');
      await passwords(tester);
      await tap(tester, 'check-account-incoming');
      expect(actions.probes.single.$2, 143);
      expect(actions.probes.single.$3, DraftConnectionSecurity.tls);
      expect(
        find.text(
          'Incoming connection successful. Settings have not been saved.',
        ),
        findsOneWidget,
      );
      await tap(tester, 'account-incoming-security-startTls');
      await tap(tester, 'save-account-incoming');
      expect(actions.saves.single, (
        _settings,
        143,
        DraftConnectionSecurity.startTls,
        'explicit-fixture-secret',
      ));
      expect(find.byType(AccountIncomingEditor), findsNothing);
    },
  );

  testWidgets(
    'account settings expose the incoming editor for manual accounts',
    (tester) async {
      final actions = _IncomingActions()..enabled = true;
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        CupertinoApp(
          home: AccountNamesPage(
            actions: actions,
            loadAccounts: () async => [_account],
            loadDirectory: () async => '/fixture/work',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(key('account-names-work'));
      await tester.pumpAndSettle();
      await tapAccountAction(tester, 'edit-account-incoming');
      expect(find.byType(AccountIncomingEditor), findsOneWidget);
      expect(actions.authorized, isTrue);
    },
  );

  testWidgets('failed save retains input and dirty close confirms discard', (
    tester,
  ) async {
    final actions = _IncomingActions()
      ..enabled = true
      ..saveFails = true;
    addTearDown(actions.dispose);
    final current = await showEditor(tester, actions);
    addTearDown(current.dispose);
    await enter(tester, 'account-incoming-port', '143');
    await passwords(tester);
    await tap(tester, 'save-account-incoming');
    expect(find.textContaining('Could not save.'), findsOneWidget);
    expect(
      tester
          .widget<CupertinoTextField>(key('account-incoming-password'))
          .controller!
          .text,
      'explicit-fixture-secret',
    );
    await tap(tester, 'cancel-account-incoming');
    expect(find.text('Discard incoming settings?'), findsOneWidget);
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(find.byType(AccountIncomingEditor), findsNothing);
  });

  testWidgets('revocation clears password and ignores an obsolete save', (
    tester,
  ) async {
    final actions = _IncomingActions()..enabled = true;
    addTearDown(actions.dispose);
    final current = await showEditor(tester, actions);
    addTearDown(current.dispose);
    actions.pendingSave = Completer<void>();
    await enter(tester, 'account-incoming-port', '143');
    await passwords(tester);
    await tap(tester, 'save-account-incoming');
    actions.revoke();
    await tester.pumpAndSettle();
    expect(find.byType(CupertinoTextField), findsNothing);
    actions.pendingSave!.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AccountIncomingEditor), findsOneWidget);
    expect(find.text('Incoming settings saved.'), findsNothing);
  });

  testWidgets('large-text Chinese sheet remains scrollable and actions work', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final actions = _IncomingActions()..enabled = true;
    addTearDown(actions.dispose);
    final current = await showEditor(tester, actions, large: true);
    addTearDown(current.dispose);
    await enter(tester, 'account-incoming-port', '143');
    await passwords(tester);
    await tap(tester, 'check-account-incoming');
    expect(actions.probes, hasLength(1));
    expect(tester.takeException(), isNull);
  });
}
