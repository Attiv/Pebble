import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

const account = AccountSummary(
  id: 'work',
  email: 'work@example.invalid',
  displayName: 'Original',
  provider: 'gmail',
  accountLabel: 'Work',
);

class NameActions extends ProfileMailActions {
  bool enabled = false;
  bool denied = false;
  bool fails = false;
  int opens = 0;
  final calls = <(String, String, String, String)>[];
  Completer<AccountSummary>? pending;
  AccountSummary? saved;
  bool connectionFails = false;
  Completer<void>? pendingConnection;
  final connectionCalls = <(String, String)>[];
  @override
  Future<void> testAccountConnection({
    required String profileDirectory,
    required String accountId,
  }) async {
    connectionCalls.add((profileDirectory, accountId));
    if (connectionFails) throw StateError('SECRET-PROVIDER-RESPONSE');
    await pendingConnection?.future;
  }

  @override
  bool get authorized => enabled;
  @override
  Future<bool> authorize({String? expectedDirectory, bool restoreOnly = false, bool autoStartSync = false}) async {
    if (restoreOnly) return enabled;
    opens++;
    enabled = !denied;
    return enabled;
  }

  @override
  Future<AccountSummary> updateAccountNames({
    required String profileDirectory,
    required String accountId,
    required String displayName,
    required String accountLabel,
  }) async {
    calls.add((profileDirectory, accountId, displayName, accountLabel));
    if (fails) throw StateError('SECRET-PROFILE-KEY');
    final result =
        await (pending?.future ??
            Future.value(
              AccountSummary(
                id: accountId,
                email: account.email,
                displayName: displayName,
                provider: account.provider,
                accountLabel: accountLabel.isEmpty ? null : accountLabel,
              ),
            ));
    saved = result;
    return result;
  }
}

void main() {
  Future<void> show(
    WidgetTester tester,
    NameActions actions, {
    Future<List<AccountSummary>> Function()? loader,
    double scale = 1,
    Brightness brightness = Brightness.light,
    Locale locale = const Locale('en'),
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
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
          loadAccounts: loader ?? () async => [actions.saved ?? account],
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> edit(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('account-names-work')));
    await tester.pumpAndSettle();
  }

  Future<void> tapKey(WidgetTester tester, String key) async {
    await tester.pumpAndSettle();
    final target = find.byKey(ValueKey(key));
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'connection checks require authorization and never save dirty names',
    (tester) async {
      final actions = NameActions();
      await show(tester, actions);
      await edit(tester);
      await tester.enterText(
        find.byKey(const ValueKey('account-label')),
        'Unsaved',
      );
      await tapKey(tester, 'test-account-connection');
      expect(actions.connectionCalls, isEmpty);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(actions.opens, 0);
      await tapKey(tester, 'test-account-connection');
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(actions.connectionCalls, [('/fixture/work', 'work')]);
      expect(actions.calls, isEmpty);
      expect(find.text('Unsaved'), findsOneWidget);
      expect(find.text('Incoming connection successful.'), findsOneWidget);
      await tapKey(tester, 'cancel-account-names');
      expect(find.text('Discard changes?'), findsOneWidget);
    },
  );

  testWidgets('denied connection authorization never dispatches', (
    tester,
  ) async {
    final actions = NameActions()..denied = true;
    await show(tester, actions);
    await edit(tester);
    await tapKey(tester, 'test-account-connection');
    await tester.tap(find.text('Allow changes'));
    await tester.pumpAndSettle();
    expect(actions.connectionCalls, isEmpty);
    expect(find.text('Incoming connection successful.'), findsNothing);
  });

  testWidgets(
    'connection failures are redacted and retry keeps the editor open',
    (tester) async {
      final actions = NameActions()
        ..enabled = true
        ..connectionFails = true;
      await show(tester, actions);
      await edit(tester);
      await tapKey(tester, 'test-account-connection');
      expect(find.textContaining('Could not connect.'), findsOneWidget);
      expect(find.textContaining('SECRET'), findsNothing);
      actions.connectionFails = false;
      await tapKey(tester, 'test-account-connection');
      expect(find.text('Incoming connection successful.'), findsOneWidget);
      expect(find.textContaining('Could not connect.'), findsNothing);
      expect(actions.connectionCalls, hasLength(2));
      expect(actions.calls, isEmpty);
    },
  );

  testWidgets('pending checks block duplicate checks, saves and dismissal', (
    tester,
  ) async {
    final actions = NameActions()
      ..enabled = true
      ..pendingConnection = Completer<void>();
    await show(tester, actions);
    await edit(tester);
    await tester.enterText(
      find.byKey(const ValueKey('account-label')),
      'Unsaved',
    );
    final callback = tester
        .widget<CupertinoButton>(
          find.byKey(const ValueKey('test-account-connection')),
        )
        .onPressed!;
    callback();
    callback();
    await tester.pump();
    expect(actions.connectionCalls, hasLength(1));
    for (final key in [
      'test-account-connection',
      'save-account-names',
      'cancel-account-names',
    ]) {
      expect(
        tester.widget<CupertinoButton>(find.byKey(ValueKey(key))).onPressed,
        isNull,
      );
    }
    actions.pendingConnection!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Incoming connection successful.'), findsOneWidget);
    expect(actions.calls, isEmpty);
  });

  testWidgets(
    'account list is read-only until an explicitly authorized save and refreshes after success',
    (tester) async {
      final actions = NameActions();
      await show(tester, actions);
      expect(actions.opens, 0);
      await edit(tester);
      expect(find.text(account.email), findsWidgets);
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('save-account-names')),
            )
            .onPressed,
        isNull,
      );
      await tester.enterText(
        find.byKey(const ValueKey('account-sender-name')),
        'New Sender',
      );
      await tester.enterText(
        find.byKey(const ValueKey('account-label')),
        'Personal',
      );
      await tapKey(tester, 'save-account-names');
      expect(actions.calls, isEmpty);
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('test-account-connection')),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(actions.opens, 0);
      await tapKey(tester, 'save-account-names');
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(actions.opens, 1);
      expect(actions.calls, [
        ('/fixture/work', 'work', 'New Sender', 'Personal'),
      ]);
      expect(find.text('Personal'), findsOneWidget);
      expect(find.byKey(const ValueKey('account-label')), findsNothing);
    },
  );

  testWidgets('cancel retains dirty fields until discard is confirmed', (
    tester,
  ) async {
    final actions = NameActions()..enabled = true;
    await show(tester, actions);
    await edit(tester);
    await tester.enterText(
      find.byKey(const ValueKey('account-label')),
      'Unsaved',
    );
    await tapKey(tester, 'cancel-account-names');
    expect(find.text('Discard changes?'), findsOneWidget);
    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();
    expect(find.text('Unsaved'), findsOneWidget);
    await tapKey(tester, 'cancel-account-names');
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(actions.calls, isEmpty);
    expect(find.byKey(const ValueKey('account-label')), findsNothing);
  });

  testWidgets('native denial never saves and a later save can retry', (
    tester,
  ) async {
    final actions = NameActions()..denied = true;
    await show(tester, actions);
    await edit(tester);
    await tester.enterText(find.byKey(const ValueKey('account-label')), 'New');
    await tapKey(tester, 'save-account-names');
    await tester.tap(find.text('Allow changes'));
    await tester.pumpAndSettle();
    expect(actions.calls, isEmpty);
    actions.denied = false;
    await tapKey(tester, 'save-account-names');
    await tester.tap(find.text('Allow changes'));
    await tester.pumpAndSettle();
    expect(actions.calls, hasLength(1));
  });

  testWidgets(
    'failed saves redact errors, retain fields, and permit clearing a label',
    (tester) async {
      final actions = NameActions()
        ..enabled = true
        ..fails = true;
      await show(tester, actions);
      await edit(tester);
      await tester.enterText(find.byKey(const ValueKey('account-label')), '');
      await tapKey(tester, 'save-account-names');
      expect(find.textContaining('Could not save.'), findsOneWidget);
      expect(find.textContaining('SECRET'), findsNothing);
      actions.fails = false;
      await tapKey(tester, 'save-account-names');
      expect(actions.calls.last.$4, '');
      expect(find.text('Original'), findsOneWidget);
    },
  );

  testWidgets('in-flight saves cannot dispatch twice or be dismissed', (
    tester,
  ) async {
    final actions = NameActions()
      ..enabled = true
      ..pending = Completer();
    await show(tester, actions);
    await edit(tester);
    await tester.enterText(find.byKey(const ValueKey('account-label')), 'New');
    await tester.pump();
    await tester.ensureVisible(
      find.byKey(const ValueKey('save-account-names')),
    );
    await tester.tap(find.byKey(const ValueKey('save-account-names')));
    await tester.pump();
    expect(
      tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('save-account-names')),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('cancel-account-names')),
          )
          .onPressed,
      isNull,
    );
    expect(actions.calls, hasLength(1));
    actions.pending!.complete(account);
    await tester.pumpAndSettle();
  });

  testWidgets('load failure has redacted retry and an empty state', (
    tester,
  ) async {
    final actions = NameActions();
    var fail = true;
    Future<List<AccountSummary>> loader() async {
      if (fail) throw StateError('SECRET');
      return [];
    }

    await show(tester, actions, loader: loader);
    expect(find.textContaining('Could not read accounts'), findsOneWidget);
    expect(find.textContaining('SECRET'), findsNothing);
    fail = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.textContaining('No saved accounts'), findsOneWidget);
    expect(actions.opens, 0);
  });

  testWidgets('replacing the list source invalidates the open root editor', (
    tester,
  ) async {
    final actions = NameActions()..enabled = true;
    final showPage = ValueNotifier(true);
    await tester.pumpWidget(
      CupertinoApp(
        home: ValueListenableBuilder<bool>(
          valueListenable: showPage,
          builder: (context, current, _) => current
              ? AccountNamesPage(
                  actions: actions,
                  loadDirectory: () async => '/fixture',
                  loadAccounts: () async => [account],
                )
              : const SizedBox(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await edit(tester);
    await tester.enterText(
      find.byKey(const ValueKey('account-label')),
      'Unsaved',
    );
    showPage.value = false;
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.textContaining('original account is unavailable'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('save-account-names')),
          )
          .onPressed,
      isNull,
    );
    await tapKey(tester, 'cancel-account-names');
    expect(actions.calls, isEmpty);
    showPage.dispose();
  });

  testWidgets('obsolete connection completion cannot show a result', (
    tester,
  ) async {
    final actions = NameActions()
      ..enabled = true
      ..pendingConnection = Completer<void>();
    final visible = ValueNotifier(true);
    await tester.pumpWidget(
      CupertinoApp(
        home: ValueListenableBuilder<bool>(
          valueListenable: visible,
          builder: (context, current, _) => current
              ? AccountNamesPage(
                  actions: actions,
                  loadDirectory: () async => '/fixture/work',
                  loadAccounts: () async => [account],
                )
              : const SizedBox(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await edit(tester);
    await tapKey(tester, 'test-account-connection');
    visible.value = false;
    await tester.pumpAndSettle();
    actions.pendingConnection!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Incoming connection successful.'), findsNothing);
    expect(
      find.textContaining('original account is unavailable'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('test-account-connection')),
          )
          .onPressed,
      isNull,
    );
    await tapKey(tester, 'cancel-account-names');
    visible.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Chinese dark editor scrolls at maximum text and remains bounded on desktop',
    (tester) async {
      final previous = WidgetController.hitTestWarningShouldBeFatal;
      WidgetController.hitTestWarningShouldBeFatal = true;
      addTearDown(
        () => WidgetController.hitTestWarningShouldBeFatal = previous,
      );
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 900);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final actions = NameActions()..enabled = true;
      await show(
        tester,
        actions,
        scale: 3.2,
        brightness: Brightness.dark,
        locale: const Locale('zh'),
      );
      await edit(tester);
      await tapKey(tester, 'test-account-connection');
      expect(find.text('收信连接成功。'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey('account-label')));
      await tester.enterText(find.byKey(const ValueKey('account-label')), '工作');
      await tester.ensureVisible(
        find.byKey(const ValueKey('save-account-names')),
      );
      expect(tester.takeException(), isNull);
      await tapKey(tester, 'save-account-names');
      expect(actions.calls, hasLength(1));
      expect(find.byType(CupertinoPopupSurface), findsNothing);
      tester.view.physicalSize = const Size(1400, 900);
      await show(tester, actions);
      await edit(tester);
      expect(
        tester.getSize(find.byType(CupertinoPopupSurface)).width,
        lessThanOrEqualTo(600),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
