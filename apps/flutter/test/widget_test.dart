import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/profile_accounts.dart' show FirstIosProfileRequired;
import 'package:pebble/rust_api.dart';

Future<List<AccountSummary>> emptyAccounts() async => [];
Future<List<FolderSummary>> emptyFolders(String accountId) async => [];
Future<MessagePage> emptyMessages({
  String? accountId,
  String? folderId,
  required int offset,
}) async => const MessagePage(messages: [], hasMore: false);

const workAccount = AccountSummary(
  id: 'work',
  email: 'work@example.invalid',
  displayName: 'Work',
  provider: 'imap',
);

const personalAccount = AccountSummary(
  id: 'personal',
  email: 'personal@example.invalid',
  displayName: 'Personal',
  provider: 'gmail',
);

void main() {
  testWidgets('compact shell exposes all five Cupertino destinations', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const PebbleApp(
        loadFolders: emptyFolders,
        loadMessages: emptyMessages,
        loadAccounts: emptyAccounts,
      ),
    );

    expect(find.byType(CupertinoTabScaffold), findsOneWidget);
    for (final label in ['Inbox', 'Board', 'Search', 'Contacts', 'Settings']) {
      expect(find.text(label), findsWidgets);
    }
  });

  testWidgets('wide shell switches to the Cupertino sidebar', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const PebbleApp(
        loadFolders: emptyFolders,
        loadMessages: emptyMessages,
        loadAccounts: emptyAccounts,
      ),
    );

    expect(find.byType(CupertinoTabScaffold), findsNothing);
    expect(find.text('Contacts'), findsOneWidget);
  });

  testWidgets('system Chinese locale uses the Chinese navigation labels', (
    tester,
  ) async {
    await tester.pumpWidget(
      const PebbleApp(
        loadFolders: emptyFolders,
        loadMessages: emptyMessages,
        locale: Locale('zh'),
        loadAccounts: emptyAccounts,
      ),
    );

    expect(find.byType(CupertinoTabScaffold), findsOneWidget);
    expect(find.text('收件箱'), findsWidgets);
    expect(find.text('Settings'), findsNothing);
  });

  testWidgets('shows loading before an empty profile result', (tester) async {
    final result = Completer<List<AccountSummary>>();
    await tester.pumpWidget(
      PebbleApp(
        loadFolders: emptyFolders,
        loadMessages: emptyMessages,
        loadAccounts: () => result.future,
      ),
    );

    expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
    expect(find.text('No accounts in this profile'), findsNothing);

    result.complete([]);
    await tester.pumpAndSettle();
    expect(find.text('No accounts in this profile'), findsOneWidget);
    expect(find.byType(CupertinoActivityIndicator), findsNothing);
  });

  testWidgets('fresh iOS profile is created only after tapping setup', (tester) async {
    var created = false;
    await tester.pumpWidget(PebbleApp(
      loadFolders: emptyFolders, loadMessages: emptyMessages,
      loadAccounts: () async {
        if (!created) throw FirstIosProfileRequired(() async { created = true; });
        return [];
      },
    ));
    await tester.pumpAndSettle();
    expect(created, isFalse);
    expect(find.text('Create local profile'), findsOneWidget);
    expect(find.text('Existing profile unavailable'), findsNothing);
    await tester.tap(find.text('Create local profile'));
    await tester.pumpAndSettle();
    expect(created, isTrue);
    expect(find.text('No accounts in this profile'), findsOneWidget);
  });

  testWidgets('read errors hide native details and can retry successfully', (
    tester,
  ) async {
    var calls = 0;
    await tester.pumpWidget(
      PebbleApp(
        loadFolders: emptyFolders,
        loadMessages: emptyMessages,
        loadAccounts: () async {
          if (calls++ == 0) {
            throw StateError(
              '/private/profile/secret.db: private database details',
            );
          }
          return [workAccount];
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Existing profile unavailable'), findsOneWidget);
    expect(find.textContaining('secret.db'), findsNothing);
    expect(find.text('No accounts in this profile'), findsNothing);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(calls, 2);
    expect(find.text('Work'), findsOneWidget);
    expect(find.text('Existing profile unavailable'), findsNothing);
  });

  testWidgets('account and destination selections survive tabs and resizing', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var calls = 0;
    await tester.pumpWidget(
      PebbleApp(
        loadFolders: emptyFolders,
        loadMessages: emptyMessages,
        loadBoard: ({
          required accountId,
          required column,
          required offset,
        }) async => const MessagePage(messages: [], hasMore: false),
        loadAccounts: () async {
          calls++;
          return [workAccount, personalAccount];
        },
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('account-work')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('selected-mailbox'))).data,
      workAccount.email,
    );

    await tester.tap(find.text('Board'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(1200, 800);
    await tester.pumpAndSettle();
    expect(find.byType(CupertinoTabScaffold), findsNothing);
    expect(find.text('Board'), findsWidgets);

    await tester.tap(find.text('Inbox'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('selected-mailbox'))).data,
      workAccount.email,
    );
    expect(calls, 1);

    await tester.tap(find.byKey(const ValueKey('all-mailboxes')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('selected-mailbox'))).data,
      'All Mailboxes',
    );
  });

  testWidgets('refresh handles an account removed by the existing client', (
    tester,
  ) async {
    var calls = 0;
    await tester.pumpWidget(
      PebbleApp(
        loadFolders: emptyFolders,
        loadMessages: emptyMessages,
        loadAccounts: () async =>
            calls++ == 0 ? [workAccount, personalAccount] : [personalAccount],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('account-work')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Refresh'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('account-work')), findsNothing);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('selected-mailbox'))).data,
      'All Mailboxes',
    );
  });

  testWidgets('long account labels fit a narrow view with large system text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      PebbleApp(
        loadFolders: emptyFolders,
        loadMessages: emptyMessages,
        loadAccounts: () async => [
          const AccountSummary(
            id: 'long',
            email: 'a-very-long-mailbox-address@example.invalid',
            displayName: 'A very long account display name that must remain inside the screen',
            provider: 'imap',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('account-long')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
