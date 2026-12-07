import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/account_color_editor.dart';
import 'package:pebble/account_colors.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/rust_api.dart';

import 'account_names_test.dart' show NameActions, account;

class _ColorActions extends NameActions {
  final colorWrites = <(String, String, String?, String)>[];

  @override
  Future<AccountSummary> updateAccountColor({
    required String profileDirectory,
    required String accountId,
    required String expectedEmail,
    required String? expectedColor,
    required String color,
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent()) throw StateError('Stale account');
    colorWrites.add((profileDirectory, expectedEmail, expectedColor, color));
    return saved = AccountSummary(
      id: accountId,
      email: expectedEmail,
      displayName: account.displayName,
      provider: account.provider,
      accountLabel: account.accountLabel,
      color: color,
    );
  }
}

void main() {
  Future<void> tapKey(WidgetTester tester, String key) async {
    final target = find.byKey(ValueKey(key));
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> editor(
    WidgetTester tester, {
    required ValueNotifier<bool> current,
    required Future<void> Function(String) save,
    Future<bool> Function()? authorize,
    double scale = 1,
    Locale locale = const Locale('en'),
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        locale: locale,
        supportedLocales: const [Locale('en'), Locale('zh')],
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        theme: const CupertinoThemeData(brightness: Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Builder(
          builder: (context) => CupertinoPageScaffold(
            child: CupertinoButton(
              onPressed: () => showCupertinoModalPopup<String>(
                context: context,
                barrierDismissible: false,
                builder: (_) => AccountColorEditor(
                  email: 'work@example.invalid',
                  initialColor: '#123456',
                  current: current,
                  isCurrent: () => current.value,
                  authorize: authorize ?? () async => true,
                  save: save,
                ),
              ),
              child: const Text('Open color'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open color'));
    await tester.pumpAndSettle();
  }

  test('saved color parsing accepts only exact RGB hex values and retains the legacy palette', () {
    expect(accountColorPresets, hasLength(12));
    expect(savedAccountColor('#Ab12Cd'), const Color(0xffab12cd));
    for (final invalid in [
      null,
      '',
      '#123',
      '#123456\n',
      '#gggggg',
      '＃123456',
      '#12345678',
    ]) {
      expect(savedAccountColor(invalid), isNull);
    }
  });

  testWidgets(
    'invalid colors, denied authorization and redacted failures retain the draft',
    (tester) async {
      final current = ValueNotifier(true);
      addTearDown(current.dispose);
      var allowed = false;
      var fail = true;
      final writes = <String>[];
      await editor(
        tester,
        current: current,
        authorize: () async => allowed,
        save: (color) async {
          writes.add(color);
          if (fail) throw StateError('/private/SECRET-key');
        },
      );
      await tester.enterText(
        find.byKey(const ValueKey('account-color-hex')),
        '#123',
      );
      await tapKey(tester, 'save-account-color');
      expect(
        find.text('Enter # followed by six hexadecimal digits.'),
        findsOneWidget,
      );
      expect(writes, isEmpty);
      await tapKey(tester, 'account-color-#22c55e');
      await tapKey(tester, 'save-account-color');
      expect(writes, isEmpty);
      allowed = true;
      await tapKey(tester, 'save-account-color');
      expect(find.textContaining('Could not save the color.'), findsOneWidget);
      expect(find.textContaining('SECRET'), findsNothing);
      expect(
        tester
            .widget<CupertinoTextField>(
              find.byKey(const ValueKey('account-color-hex')),
            )
            .controller!
            .text,
        '#22c55e',
      );
      fail = false;
      await tapKey(tester, 'save-account-color');
      expect(writes, ['#22c55e', '#22c55e']);
      expect(find.byType(AccountColorEditor), findsNothing);
    },
  );

  testWidgets(
    'dirty dismissal requires confirmation and a revoked pending save cannot close a stale editor',
    (tester) async {
      final current = ValueNotifier(true);
      addTearDown(current.dispose);
      final pending = Completer<void>();
      await editor(tester, current: current, save: (_) => pending.future);
      await tapKey(tester, 'account-color-#22c55e');
      await tapKey(tester, 'cancel-account-color');
      expect(find.text('Discard color changes?'), findsOneWidget);
      await tester.tap(find.text('Keep editing'));
      await tester.pumpAndSettle();
      await tapKey(tester, 'save-account-color');
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('save-account-color')),
            )
            .onPressed,
        isNull,
      );
      current.value = false;
      pending.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AccountColorEditor), findsOneWidget);
      expect(
        find.textContaining('original account is unavailable'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'connected color saving retains dirty names and refreshes the account swatch on close',
    (tester) async {
      final actions = _ColorActions()..enabled = true;
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        CupertinoApp(
          home: AccountNamesPage(
            actions: actions,
            loadDirectory: () async => '/fixture/work',
            loadAccounts: () async => [actions.saved ?? account],
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tapKey(tester, 'account-names-work');
      await tester.enterText(
        find.byKey(const ValueKey('account-label')),
        'Unsaved',
      );
      await tapKey(tester, 'edit-account-color');
      await tapKey(tester, 'account-color-#22c55e');
      await tapKey(tester, 'save-account-color');
      expect(actions.colorWrites, [
        ('/fixture/work', 'work@example.invalid', null, '#22c55e'),
      ]);
      expect(actions.calls, isEmpty);
      expect(find.text('Unsaved'), findsOneWidget);
      await tapKey(tester, 'cancel-account-names');
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Discard'));
      await tester.pumpAndSettle();
      final dot = find.descendant(
        of: find.byKey(const ValueKey('account-names-work')),
        matching: find.byIcon(CupertinoIcons.circle_fill),
      );
      expect(tester.widget<Icon>(dot).color, const Color(0xff22c55e));
    },
  );

  testWidgets(
    'Chinese dark narrow large-text presets stay scrollable and accessible',
    (tester) async {
      tester.view.physicalSize = const Size(320, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final current = ValueNotifier(true);
      addTearDown(current.dispose);
      await editor(
        tester,
        current: current,
        scale: 3.2,
        locale: const Locale('zh'),
        save: (_) async {},
      );
      await tapKey(tester, 'account-color-#22c55e');
      await tester.ensureVisible(
        find.byKey(const ValueKey('save-account-color')),
      );
      await tester.pumpAndSettle();
      expect(find.text('保存颜色'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
