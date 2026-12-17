import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/mail_search_page.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/main.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/shell_commands.dart';

const _account = AccountSummary(
  id: 'work',
  email: 'work@example.invalid',
  displayName: 'Work',
  provider: 'imap',
);
const _empty = MessagePage(messages: [], hasMore: false);

class _Actions extends ProfileMailActions {
  var authorizations = 0;
  var notifications = 0;
  @override
  bool get authorized => false;
  @override
  Future<bool> authorize({String? expectedDirectory, bool restoreOnly = false, bool autoStartSync = false}) async {
    if (restoreOnly) return false;
    authorizations++;
    return false;
  }

  @override
  Future<bool> setNotificationsEnabled(bool enabled) async {
    notifications++;
    return false;
  }

  void refreshAccounts() => notifyListeners();
}

void main() {
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  Future<void> chord(
    WidgetTester tester,
    LogicalKeyboardKey key, {
    bool shift = false,
  }) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(key);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
  }

  Future<_Actions> show(
    WidgetTester tester, {
    double width = 1150,
    LoadSyncAccounts? load,
    List<AccountSummary> accounts = const [_account],
  }) async {
    tester.view.physicalSize = Size(width, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final actions = _Actions();
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      PebbleApp(
        syncActions: actions,
        loadAccounts: () async => accounts,
        loadSyncAccounts:
            load ??
            () async => (directory: '/fixture/work', accounts: accounts),
        loadFolders: (_) async => [],
        loadMessages: ({accountId, folderId, required offset}) async => _empty,
        loadStarredMessages: ({required accountId, required offset}) async =>
            _empty,
        loadSnoozedMessages: ({required accountId, required offset}) async =>
            _empty,
        loadBoard: ({
          required accountId,
          required column,
          required offset,
        }) async => _empty,
        loadContacts: ({query, required favoriteOnly, required offset}) async =>
            const SavedContactPage(contacts: [], hasMore: false),
        searchMessages: ({required accountId, required query}) async => _empty,
      ),
    );
    await tester.pumpAndSettle();
    return actions;
  }

  MailboxPage mailbox(WidgetTester tester) =>
      tester.widget<MailboxPage>(find.byType(MailboxPage));
  NavigatorState navigator(WidgetTester tester) => Navigator.of(
    tester.element(find.byType(PebbleShell, skipOffstage: false)),
    rootNavigator: true,
  );

  testWidgets(
    'search shortcut selects the destination and focuses the real query',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final actions = await show(tester);
      await chord(tester, LogicalKeyboardKey.keyF, shift: true);
      expect(find.byType(MailSearchPage), findsOneWidget);
      final query = tester.widget<CupertinoSearchTextField>(
        find.byKey(const ValueKey('mail-search-query')),
      );
      expect(query.focusNode!.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.pump();
      expect(actions.authorizations, 0);
      expect(find.byType(CupertinoAlertDialog), findsNothing);
      query.focusNode!.unfocus();
      await tester.pump();
      await chord(tester, LogicalKeyboardKey.keyI, shift: true);
      expect(find.byType(MailboxPage), findsOneWidget);
    },
  );

  testWidgets('sidebar palette selects the existing scoped starred view', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final actions = await show(tester);
    mailbox(tester).onSelectAccount(_account.id);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('open-command-palette')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('command-query')),
      'starred',
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(mailbox(tester).view, MailboxView.starred);
    expect(mailbox(tester).selectedAccountId, _account.id);
    expect(actions.authorizations, 0);
    expect(actions.notifications, 0);
  });

  testWidgets(
    'cancelling the palette preserves and refocuses the search input',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final actions = await show(tester);
      await chord(tester, LogicalKeyboardKey.keyF, shift: true);
      final query = find.byKey(const ValueKey('mail-search-query'));
      await tester.enterText(query, 'Unfinished search');
      await chord(tester, LogicalKeyboardKey.keyK);
      expect(find.byType(ShellCommandPalette), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      final field = tester.widget<CupertinoSearchTextField>(query);
      expect(field.controller!.text, 'Unfinished search');
      expect(field.focusNode!.hasFocus, isTrue);
      expect(actions.authorizations, 0);
    },
  );

  testWidgets(
    'compose shortcut still requires explicit authorization and coalesces repeats',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final actions = await show(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoAlertDialog), findsOneWidget);
      expect(actions.authorizations, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.pump();
      expect(find.byType(CupertinoAlertDialog), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(actions.authorizations, 0);
    },
  );

  testWidgets('palette cannot launch a draft for an unavailable account', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final actions = await show(tester, accounts: const []);
    await chord(tester, LogicalKeyboardKey.keyK);
    expect(
      tester
          .widget<CupertinoButton>(find.byKey(const ValueKey('command-drafts')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('command-compose')),
          )
          .onPressed,
      isNull,
    );
    expect(actions.authorizations, 0);
  });

  testWidgets(
    'a changed profile invalidates a command selected from the old palette',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var directory = '/fixture/work';
      final actions = await show(
        tester,
        load: () async => (directory: directory, accounts: [_account]),
      );
      await chord(tester, LogicalKeyboardKey.keyK);
      directory = '/fixture/replacement';
      actions.refreshAccounts();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('command-compose')));
      await tester.pumpAndSettle();
      expect(find.byType(ShellCommandPalette), findsNothing);
      expect(find.byType(CupertinoAlertDialog), findsNothing);
      expect(mailbox(tester).profileDirectory, '/fixture/replacement');
      expect(actions.authorizations, 0);
    },
  );

  testWidgets('commands never replace a covered editor or modify its text', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final actions = await show(tester);
    final text = TextEditingController(text: 'Unfinished message');
    addTearDown(text.dispose);
    unawaited(
      navigator(tester).push<void>(
        CupertinoPageRoute(
          builder: (_) => CupertinoPageScaffold(
            child: CupertinoTextField(controller: text, autofocus: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.keyK);
    await chord(tester, LogicalKeyboardKey.keyI, shift: true);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.pump();
    expect(find.byType(ShellCommandPalette), findsNothing);
    expect(text.text, 'Unfinished message');
    expect(actions.authorizations, 0);
    navigator(tester).pop();
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.keyK);
    expect(find.byType(ShellCommandPalette), findsOneWidget);
  });

  testWidgets('the compact desktop settings keep a pointer entry to commands', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await show(tester, width: 390);
    await chord(tester, LogicalKeyboardKey.keyB, shift: true);
    final category=find.byKey(const ValueKey('settings-chapter-display'));
    await tester.ensureVisible(category); await tester.tap(category); await tester.pumpAndSettle();
    final entry = find.byKey(const ValueKey('settings-command-palette'));
    await tester.ensureVisible(entry);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(ShellCommandPalette), findsOneWidget);
  });
}
