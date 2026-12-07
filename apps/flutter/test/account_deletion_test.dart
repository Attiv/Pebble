import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/rust_api.dart';

import 'account_names_test.dart' show NameActions, account;

const _other = AccountSummary(
  id: 'other',
  email: 'other@example.invalid',
  displayName: 'Other',
  provider: 'pop3',
);

class _DeleteActions extends NameActions {
  final removals = <(String, String, String)>[];
  var removed = false;
  var failRemoval = false;
  Completer<void>? pendingRemoval;

  @override
  Future<void> deleteAccount({
    required String profileDirectory,
    required String accountId,
    required String expectedEmail,
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent()) throw StateError('Stale selection');
    removals.add((profileDirectory, accountId, expectedEmail));
    await pendingRemoval?.future;
    if (failRemoval) throw StateError('/private/SECRET-account-key');
    removed = true;
  }
}

void main() {
  Future<void> show(
    WidgetTester tester,
    _DeleteActions actions, {
    Future<List<AccountSummary>> Function()? loadAccounts,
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
        home: AccountNamesPage(
          actions: actions,
          loadDirectory: () async => '/fixture/work',
          loadAccounts:
              loadAccounts ??
              () async => [if (!actions.removed) account, _other],
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('account-names-work')));
    await tester.pumpAndSettle();
  }

  Future<void> tapRemove(WidgetTester tester) async {
    final target = find.byKey(const ValueKey('delete-local-account'));
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.pump();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> confirm(WidgetTester tester, {bool zh = false}) async {
    await tester.ensureVisible(
      find.widgetWithText(
        CupertinoDialogAction,
        zh ? '移除本机账户' : 'Remove local account',
      ),
    );
    await tester.pump();
    await tester.tap(
      find.widgetWithText(
        CupertinoDialogAction,
        zh ? '移除本机账户' : 'Remove local account',
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'destructive confirmation identifies the mailbox and cancel retains dirty names',
    (tester) async {
      final actions = _DeleteActions();
      addTearDown(actions.dispose);
      await show(tester, actions);
      await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('account-label')),
        'Unsaved',
      );
      await tester.pump();
      await tapRemove(tester);
      expect(find.textContaining('work@example.invalid'), findsWidgets);
      expect(
        find.textContaining('unsent drafts and queued operations'),
        findsOneWidget,
      );
      expect(find.textContaining('Unsaved names and labels'), findsOneWidget);
      expect(find.textContaining('relay watch will be queued'), findsOneWidget);
      final destructive = tester.widget<CupertinoDialogAction>(
        find.widgetWithText(CupertinoDialogAction, 'Remove local account'),
      );
      expect(destructive.isDestructiveAction, isTrue);
      expect(
        tester
            .widget<CupertinoDialogAction>(
              find.widgetWithText(CupertinoDialogAction, 'Cancel'),
            )
            .isDestructiveAction,
        isFalse,
      );
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Cancel'));
      await tester.pumpAndSettle();
      expect(actions.removals, isEmpty);
      expect(actions.opens, 0);
      expect(find.text('Unsaved'), findsOneWidget);
      expect(actions.calls, isEmpty);
    },
  );

  testWidgets(
    'confirmed authorized removal reloads accounts and preserves the sibling mailbox',
    (tester) async {
      final actions = _DeleteActions()..enabled = true;
      addTearDown(actions.dispose);
      await show(tester, actions);
      await open(tester);
      await tapRemove(tester);
      await confirm(tester);
      expect(actions.removals, [
        ('/fixture/work', 'work', 'work@example.invalid'),
      ]);
      expect(find.byKey(const ValueKey('account-names-work')), findsNothing);
      expect(find.byKey(const ValueKey('account-names-other')), findsOneWidget);
      expect(actions.calls, isEmpty);
    },
  );

  testWidgets(
    'denied editing authorization never removes a confirmed account',
    (tester) async {
      final actions = _DeleteActions()..denied = true;
      addTearDown(actions.dispose);
      await show(tester, actions);
      await open(tester);
      await tapRemove(tester);
      await confirm(tester);
      expect(find.text('Allow changes to this profile?'), findsOneWidget);
      await tester.tap(
        find.widgetWithText(CupertinoDialogAction, 'Allow changes'),
      );
      await tester.pumpAndSettle();
      expect(actions.removals, isEmpty);
      expect(find.byKey(const ValueKey('account-sender-name')), findsOneWidget);
    },
  );

  testWidgets(
    'busy removal is single dispatch and errors retain input with redacted retry',
    (tester) async {
      final actions = _DeleteActions()
        ..enabled = true
        ..failRemoval = true
        ..pendingRemoval = Completer<void>();
      addTearDown(actions.dispose);
      await show(tester, actions);
      await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('account-label')),
        'Unsaved',
      );
      await tester.pump();
      await tapRemove(tester);
      await confirm(tester);
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('delete-local-account')),
            )
            .onPressed,
        isNull,
      );
      expect(actions.removals, hasLength(1));
      actions.pendingRemoval!.complete();
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Could not remove the account.'),
        findsOneWidget,
      );
      expect(find.textContaining('SECRET'), findsNothing);
      expect(find.text('Unsaved'), findsOneWidget);
      expect(actions.calls, isEmpty);
      actions.failRemoval = false;
      await tapRemove(tester);
      await confirm(tester);
      expect(actions.removals, hasLength(2));
      expect(find.byKey(const ValueKey('account-names-work')), findsNothing);
    },
  );

  testWidgets('a replaced account source invalidates an open confirmation', (
    tester,
  ) async {
    final actions = _DeleteActions()..enabled = true;
    addTearDown(actions.dispose);
    await show(tester, actions);
    await open(tester);
    await tapRemove(tester);
    await show(tester, actions, loadAccounts: () async => [_other]);
    await confirm(tester);
    expect(actions.removals, isEmpty);
  });

  testWidgets(
    'Chinese dark narrow large-text removal keeps explicit confirmation',
    (tester) async {
      tester.view.physicalSize = const Size(320, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final actions = _DeleteActions()..enabled = true;
      addTearDown(actions.dispose);
      await show(tester, actions, locale: const Locale('zh'), scale: 3.2);
      await open(tester);
      await tapRemove(tester);
      expect(find.text('从本机移除账户？'), findsOneWidget);
      expect(find.textContaining('推送监听将排队清理'), findsOneWidget);
      expect(actions.removals, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
}
