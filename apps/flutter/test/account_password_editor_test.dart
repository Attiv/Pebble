import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/rust_api.dart';

import 'account_names_test.dart' show NameActions;

class _PasswordActions extends NameActions {
  final replacements = <(String, String, ManualPasswordSlot, String)>[];
  Completer<void>? pendingPassword;

  @override
  Future<void> replaceManualPassword({
    required String profileDirectory,
    required String accountId,
    required ManualPasswordSlot slot,
    required String password,
  }) async {
    replacements.add((profileDirectory, accountId, slot, password));
    await pendingPassword?.future;
  }
}

void main() {
  final open = find.byKey(const ValueKey('edit-account-password'));
  final save = find.byKey(const ValueKey('save-account-password'));
  final password = find.byKey(const ValueKey('new-account-password'));
  final repeat = find.byKey(const ValueKey('repeat-account-password'));
  final close = find.byKey(const ValueKey('cancel-account-password'));
  final incoming = find.byKey(const ValueKey('password-slot-incoming'));
  final smtp = find.byKey(const ValueKey('password-slot-smtp'));

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    expect(finder.hitTestable(), findsOneWidget);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> show(
    WidgetTester tester,
    _PasswordActions actions, {
    bool large = false,
    String provider = 'imap',
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        theme: CupertinoThemeData(
          brightness: large ? Brightness.dark : Brightness.light,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(large ? 3.2 : 1)),
          child: child!,
        ),
        home: AccountNamesPage(
          loadDirectory: () async => '/fixture/work',
          loadAccounts: () async => [
            AccountSummary(
              id: 'work',
              email: 'work@example.invalid',
              displayName: 'Fixture',
              provider: provider,
            ),
          ],
          actions: actions,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('account-names-work'));
    if (row.evaluate().isEmpty) await tester.scrollUntilVisible(row, 160);
    await tap(tester, row);
  }

  String value(WidgetTester tester, Finder field) =>
      tester.widget<CupertinoTextField>(field).controller!.text;
  Future<void> enter(WidgetTester tester, Finder field, String text) async {
    await tester.ensureVisible(field);
    await tester.enterText(field, text);
    await tester.pumpAndSettle();
  }

  testWidgets('requires a selected slot, matching passwords and consent', (
    tester,
  ) async {
    final actions = _PasswordActions();
    addTearDown(actions.dispose);
    await show(tester, actions);
    final label = find.byKey(const ValueKey('account-label'));
    await enter(tester, label, 'Unsaved label');
    await tap(tester, open);
    expect(value(tester, password), isEmpty);
    expect(tester.widget<CupertinoTextField>(password).obscureText, isTrue);
    expect(tester.widget<CupertinoTextField>(repeat).obscureText, isTrue);
    await tap(tester, save);
    expect(actions.opens, 0);
    await tap(tester, smtp);
    await enter(tester, password, 'new-fixture-password');
    await enter(tester, repeat, 'wrong');
    await tap(tester, save);
    expect(actions.opens, 0);
    await enter(tester, repeat, 'new-fixture-password');
    await tap(tester, save);
    expect(actions.replacements, isEmpty);
    await tap(tester, find.text('Cancel').last);
    expect(actions.opens, 0);
    await tap(tester, save);
    await tap(tester, find.text('Allow changes'));
    expect(actions.replacements, [
      (
        '/fixture/work',
        'work',
        ManualPasswordSlot.smtp,
        'new-fixture-password',
      ),
    ]);
    expect(actions.calls, isEmpty);
    expect(value(tester, label), 'Unsaved label');
    expect(find.text('Selected password replaced.'), findsOneWidget);
  });

  testWidgets('switching the slot clears fields; failure is redacted', (
    tester,
  ) async {
    final actions = _PasswordActions()..enabled = true;
    addTearDown(actions.dispose);
    await show(tester, actions, provider: 'pop3');
    await tap(tester, open);
    await tap(tester, smtp);
    await enter(tester, password, 'old fixture input');
    await enter(tester, repeat, 'old fixture input');
    await tap(tester, incoming);
    expect(value(tester, password), isEmpty);
    expect(value(tester, repeat), isEmpty);
    await enter(tester, password, 'replacement');
    await enter(tester, repeat, 'replacement');
    actions.pendingPassword = Completer<void>();
    await tap(tester, save);
    expect(value(tester, password), isEmpty);
    expect(value(tester, repeat), isEmpty);
    expect(tester.widget<CupertinoButton>(save).onPressed, isNull);
    expect(tester.widget<CupertinoButton>(close).onPressed, isNull);
    actions.pendingPassword!.completeError(StateError('SECRET_RAW'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Could not replace the password'),
      findsOneWidget,
    );
    expect(find.textContaining('SECRET_RAW'), findsNothing);
    expect(actions.replacements.single.$3, ManualPasswordSlot.incoming);
  });

  testWidgets('large dark form scrolls; OAuth accounts have no edit action', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(335, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final actions = _PasswordActions();
    addTearDown(actions.dispose);
    await show(tester, actions, large: true, provider: 'outlook');
    expect(open, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await show(tester, actions, large: true);
    await tap(tester, open);
    await tap(tester, close);
    expect(tester.takeException(), isNull);
    expect(actions.replacements, isEmpty);
  });
}
