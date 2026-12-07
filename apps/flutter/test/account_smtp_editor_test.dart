import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/account_smtp_editor.dart';
import 'package:pebble/rust_api.dart';

import 'account_names_test.dart' show NameActions;

const _account = AccountSummary(
  id: 'work',
  email: 'work@example.invalid',
  displayName: 'Work',
  provider: 'imap',
);
const _settings = AccountSmtpSettings(
  accountId: 'work',
  host: 'smtp.example.invalid',
  port: 587,
  username: 'outgoing-login',
  security: DraftConnectionSecurity.startTls,
);

class _SmtpActions extends NameActions {
  final reads = <(String, String)>[];
  final saves = <(AccountSmtpSettings, DraftConnectionSettings)>[];
  final probes = <(AccountSmtpSettings, DraftConnectionSettings)>[];
  bool loadFails = false;
  bool saveFails = false;
  Completer<void>? pendingSave;

  void revoke() {
    enabled = false;
    notifyListeners();
  }

  @override
  Future<AccountSmtpSettings> getManualSmtpSettings({
    required String profileDirectory,
    required String accountId,
    required bool Function() isCurrent,
  }) async {
    reads.add((profileDirectory, accountId));
    if (loadFails) throw StateError('SECRET-PROVIDER');
    return _settings;
  }

  @override
  Future<void> updateManualSmtpSettings({
    required String profileDirectory,
    required String accountId,
    required AccountSmtpSettings expected,
    required DraftConnectionSettings request,
    required bool Function() isCurrent,
  }) async {
    saves.add((expected, request));
    await pendingSave?.future;
    if (saveFails) throw StateError('SECRET-PROFILE');
  }

  @override
  Future<void> testManualSmtpSettings({
    required String profileDirectory,
    required String accountId,
    required AccountSmtpSettings expected,
    required DraftConnectionSettings request,
    required bool Function() isCurrent,
  }) async {
    probes.add((expected, request));
  }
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

  String value(WidgetTester tester, String name) =>
      tester.widget<CupertinoTextField>(key(name)).controller!.text;
  Future<void> passwords(WidgetTester tester) async {
    await enter(tester, 'account-smtp-password', 'explicit-fixture-secret');
    await enter(tester, 'account-smtp-repeat', 'explicit-fixture-secret');
  }

  Future<void> showEditor(
    WidgetTester tester,
    _SmtpActions actions, {
    bool large = false,
    ValueNotifier<bool>? current,
  }) async {
    final source = current ?? ValueNotifier(true);
    if (current == null) addTearDown(source.dispose);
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
                builder: (_) => AccountSmtpEditor(
                  account: _account,
                  directory: '/fixture/work',
                  current: source,
                  isCurrent: () => source.value,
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
  }

  testWidgets(
    'account entry requires consent and saves SMTP without saving dirty names',
    (tester) async {
      final actions = _SmtpActions();
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        CupertinoApp(
          home: AccountNamesPage(
            actions: actions,
            loadDirectory: () async => '/fixture/work',
            loadAccounts: () async => [_account],
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tap(tester, 'account-names-work');
      await enter(tester, 'account-label', 'Unsaved label');
      await tap(tester, 'edit-account-smtp');
      expect(actions.reads, isEmpty);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      await tap(tester, 'edit-account-smtp');
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(actions.reads, [('/fixture/work', 'work')]);
      expect(value(tester, 'account-smtp-username'), 'outgoing-login');
      expect(value(tester, 'account-smtp-password'), isEmpty);
      expect(
        tester
            .widget<CupertinoTextField>(key('account-smtp-password'))
            .obscureText,
        isTrue,
      );
      await enter(tester, 'account-smtp-host', 'new.example.invalid');
      await tap(tester, 'save-account-smtp');
      expect(actions.saves, isEmpty);
      await passwords(tester);
      await tap(tester, 'check-account-smtp');
      expect(actions.probes.single.$1, _settings);
      expect(actions.probes.single.$2.host, 'new.example.invalid');
      expect(actions.saves, isEmpty);
      await tap(tester, 'save-account-smtp');
      expect(actions.saves.single.$1, _settings);
      expect(actions.saves.single.$2.password, 'explicit-fixture-secret');
      expect(actions.calls, isEmpty);
      expect(value(tester, 'account-label'), 'Unsaved label');
      expect(find.text('SMTP settings saved.'), findsOneWidget);
    },
  );

  testWidgets(
    'load/save failures are redacted and retained input requires discard confirmation',
    (tester) async {
      final actions = _SmtpActions()
        ..enabled = true
        ..loadFails = true;
      addTearDown(actions.dispose);
      await showEditor(tester, actions);
      expect(find.textContaining('SECRET'), findsNothing);
      actions.loadFails = false;
      await tap(tester, 'retry-account-smtp');
      await passwords(tester);
      await enter(tester, 'account-smtp-port', '65536');
      await tap(tester, 'check-account-smtp');
      expect(actions.probes, isEmpty);
      await enter(tester, 'account-smtp-port', '465');
      actions.saveFails = true;
      await tap(tester, 'save-account-smtp');
      expect(find.textContaining('SECRET'), findsNothing);
      expect(value(tester, 'account-smtp-port'), '465');
      expect(value(tester, 'account-smtp-password'), 'explicit-fixture-secret');
      await tap(tester, 'cancel-account-smtp');
      await tester.tap(find.text('Keep editing'));
      await tester.pumpAndSettle();
      expect(value(tester, 'account-smtp-repeat'), 'explicit-fixture-secret');
      await tap(tester, 'cancel-account-smtp');
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(find.byType(AccountSmtpEditor), findsNothing);
    },
  );

  testWidgets(
    'busy actions serialize and revocation clears input and rejects late success',
    (tester) async {
      final actions = _SmtpActions()
        ..enabled = true
        ..pendingSave = Completer<void>();
      addTearDown(actions.dispose);
      await showEditor(tester, actions);
      await passwords(tester);
      await tap(tester, 'save-account-smtp');
      await tap(tester, 'save-account-smtp');
      expect(actions.saves, hasLength(1));
      expect(
        tester.widget<CupertinoButton>(key('cancel-account-smtp')).onPressed,
        isNull,
      );
      actions.revoke();
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoTextField), findsNothing);
      actions.pendingSave!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AccountSmtpEditor), findsOneWidget);
      expect(find.text('SMTP settings saved.'), findsNothing);
      await tap(tester, 'cancel-account-smtp');
      expect(find.byType(AccountSmtpEditor), findsNothing);
    },
  );

  testWidgets(
    'narrow Chinese dark large-text form keeps fields and actions reachable',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final actions = _SmtpActions()..enabled = true;
      addTearDown(actions.dispose);
      await showEditor(tester, actions, large: true);
      await passwords(tester);
      await tap(tester, 'account-smtp-security-tls');
      await tap(tester, 'check-account-smtp');
      expect(actions.probes.single.$2.security, DraftConnectionSecurity.tls);
      await tap(tester, 'save-account-smtp');
      expect(actions.saves, hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );
}
