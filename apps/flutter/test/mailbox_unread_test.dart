import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/rust_api.dart';

import 'mailbox_test.dart' show work, personal, archive, first, emptyPage;

const accounts = AsyncSnapshot<List<AccountSummary>>.withData(
  ConnectionState.done,
  [work, personal],
);
Future<List<FolderSummary>> folders(String accountId) async =>
    accountId == 'work' ? [archive] : [];
Future<MessagePage> messages({
  String? accountId,
  String? folderId,
  required int offset,
}) async => const MessagePage(messages: [first], hasMore: false);
Future<MessagePage> saved({
  required String? accountId,
  required int offset,
}) async => emptyPage;

Future<void> pumpMailbox(
  WidgetTester tester, {
  required LoadMailboxUnreadCounts load,
  String? accountId = 'work',
  String directory = '/fixture/one',
  int revision = 0,
  double textScale = 1,
  Locale locale = const Locale('en'),
}) async {
  tester.view.physicalSize = const Size(390, 1100);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    CupertinoApp(
      theme: const CupertinoThemeData(brightness: Brightness.dark),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: MailboxPage(
        accounts: accounts,
        selectedAccountId: accountId,
        selectedFolderId: null,
        profileDirectory: directory,
        revision: revision,
        view: MailboxView.folders,
        onSelectAccount: (_) {},
        onSelectFolder: (_) {},
        onSelectView: (_) {},
        onReload: () {},
        loadFolders: folders,
        loadMessages: messages,
        loadStarredMessages: saved,
        loadSnoozedMessages: saved,
        onOpenMessage: (_) {},
        loadUnreadCounts: load,
        locale: locale,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'account and folder counts retain selection and exact accessible values',
    (tester) async {
      final calls = <(String, String?)>[];
      await pumpMailbox(
        tester,
        load: ({required directory, required accountId}) async {
          calls.add((directory, accountId));
          return MailboxUnreadCounts(
            accountId: accountId,
            accounts: const {'work': 1234, 'personal': 0, 'foreign': 99},
            folders: const {'archive': 4},
          );
        },
      );
      expect(calls, [('/fixture/one', 'work')]);
      final workRow = find.byKey(const ValueKey('account-work'));
      expect(
        find.descendant(of: workRow, matching: find.text('999+')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(
              find.descendant(of: workRow, matching: find.text('999+')),
            )
            .semanticsLabel,
        '1234 unread messages',
      );
      expect(
        find.descendant(
          of: workRow,
          matching: find.byIcon(CupertinoIcons.check_mark),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('account-personal')),
          matching: find.text('0'),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('all-mailboxes')),
          matching: find.text('999+'),
        ),
        findsOneWidget,
      );
      await tester.ensureVisible(find.byKey(const ValueKey('choose-folder')));
      await tester.tap(find.byKey(const ValueKey('choose-folder')));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('folder-archive')),
          matching: find.text('4'),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets('count failure leaves the message list readable', (tester) async {
    await pumpMailbox(
      tester,
      load: ({required directory, required accountId}) async {
        throw StateError('private diagnostic');
      },
    );
    expect(find.text(first.subject), findsOneWidget);
    expect(find.textContaining('private diagnostic'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'late account and profile count responses cannot replace current counts',
    (tester) async {
      final old = Completer<MailboxUnreadCounts>();
      Future<MailboxUnreadCounts> load({
        required String directory,
        required String? accountId,
      }) => directory == '/fixture/one'
          ? old.future
          : Future.value(
              MailboxUnreadCounts(
                accountId: accountId,
                accounts: const {'personal': 7},
                folders: const {},
              ),
            );
      await pumpMailbox(tester, load: load);
      await pumpMailbox(
        tester,
        load: load,
        accountId: 'personal',
        directory: '/fixture/two',
      );
      old.complete(
        const MailboxUnreadCounts(
          accountId: 'work',
          accounts: {'work': 88},
          folders: {},
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('88'), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('account-personal')),
          matching: find.text('7'),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'mail revisions reload counts and mismatched account responses stay hidden',
    (tester) async {
      var calls = 0;
      Future<MailboxUnreadCounts> load({
        required String directory,
        required String? accountId,
      }) async => MailboxUnreadCounts(
        accountId: ++calls == 1 ? accountId : 'personal',
        accounts: const {'work': 5},
        folders: const {},
      );
      await pumpMailbox(tester, load: load);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('account-work')),
          matching: find.text('5'),
        ),
        findsOneWidget,
      );
      await pumpMailbox(tester, load: load, revision: 1);
      expect(calls, 2);
      // The mismatched response is discarded; the current account's
      // counts stay on screen instead of blanking during the refresh.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('account-work')),
          matching: find.text('5'),
        ),
        findsOneWidget,
      );
      expect(find.text(first.subject), findsOneWidget);
    },
  );

  testWidgets(
    'the app shell passes the profile and unread loader to the mailbox',
    (tester) async {
      tester.view.physicalSize = const Size(390, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final calls = <(String, String?)>[];
      await tester.pumpWidget(
        PebbleApp(
          loadSyncAccounts: () async =>
              (directory: '/fixture/shell', accounts: [work, personal]),
          loadFolders: folders,
          loadMessages: messages,
          loadUnreadCounts: ({required directory, required accountId}) async {
            calls.add((directory, accountId));
            return MailboxUnreadCounts(
              accountId: accountId,
              accounts: const {'work': 3},
              folders: const {},
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, contains(('/fixture/shell', null)));
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('account-work')),
          matching: find.text('3'),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'narrow Chinese large text moves counts below account names without overflow',
    (tester) async {
      await pumpMailbox(
        tester,
        textScale: 3.2,
        locale: const Locale('zh'),
        load: ({required directory, required accountId}) async =>
            MailboxUnreadCounts(
              accountId: accountId,
              accounts: const {'work': 1234},
              folders: const {'archive': 9876},
            ),
      );
      final workRow = find.byKey(const ValueKey('account-work'));
      await tester.ensureVisible(workRow);
      expect(
        find.descendant(of: workRow, matching: find.text('999+')),
        findsOneWidget,
      );
      final badgeRect = tester.getRect(
        find.descendant(of: workRow, matching: find.text('999+')),
      );
      final rowRect = tester.getRect(workRow);
      expect(badgeRect.center.dx, lessThan(rowRect.center.dx));
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.byKey(const ValueKey('choose-folder')));
      await tester.tap(find.byKey(const ValueKey('choose-folder')));
      await tester.pumpAndSettle();
      final badge = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('folder-archive')),
          matching: find.text('999+'),
        ),
      );
      expect(badge.semanticsLabel, '9876 封未读邮件');
      expect(tester.takeException(), isNull);
    },
  );
}
