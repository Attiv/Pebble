import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/pebble_tokens.dart';
import 'package:pebble/rust_api.dart';

const work = AccountSummary(
  id: 'work',
  email: 'work@example.invalid',
  displayName: 'Work',
  provider: 'imap',
);
const personal = AccountSummary(
  id: 'personal',
  email: 'personal@example.invalid',
  displayName: 'Personal',
  provider: 'gmail',
);
const archive = FolderSummary(
  id: 'archive',
  accountId: 'work',
  name: 'Archive',
);
const first = MessagePreview(
  id: 'first',
  accountId: 'work',
  subject: 'Project update',
  snippet: 'A plain text preview',
  fromAddress: 'sender@example.invalid',
  fromName: 'Sender',
  dateSeconds: 1795680000,
  isRead: false,
  isStarred: true,
  hasAttachments: true,
);
const second = MessagePreview(
  id: 'second',
  accountId: 'personal',
  subject: 'Other message',
  snippet: 'Another preview',
  fromAddress: 'other@example.invalid',
  fromName: 'Other sender',
  dateSeconds: 1795593600,
  isRead: true,
  isStarred: false,
  hasAttachments: false,
);
const emptyPage = MessagePage(messages: [], hasMore: false);

Future<List<FolderSummary>> folders(String accountId) async =>
    accountId == 'work' ? [archive] : [];
Future<MessagePage> messages({
  String? accountId,
  String? folderId,
  required int offset,
}) async => emptyPage;
Future<List<AccountSummary>> accounts() async => [work, personal];
Future<MessagePage> emptyBoard({
  required String? accountId,
  required BoardColumn column,
  required int offset,
}) async => emptyPage;

Future<void> pumpMailbox(
  WidgetTester tester, {
  LoadFolders loadFolders = folders,
  LoadMessages loadMessages = messages,
}) async {
  tester.view.physicalSize = const Size(390, 1100);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    PebbleApp(
      loadAccounts: accounts,
      loadFolders: loadFolders,
      loadMessages: loadMessages,
      loadBoard: emptyBoard,
    ),
  );
  await tester.pump();
}

Future<void> chooseArchive(WidgetTester tester) async {
  await tester.ensureVisible(find.byKey(const ValueKey('account-work')));
  await tester.tap(find.byKey(const ValueKey('account-work')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('choose-folder')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('folder-archive')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'account selection uses the local label while retaining mailbox identity',
    (tester) async {
      await tester.pumpWidget(
        PebbleApp(
          loadAccounts: () async => [
            const AccountSummary(
              id: 'work',
              email: 'work@example.invalid',
              displayName: 'Sender Name',
              provider: 'imap',
              accountLabel: 'Team mailbox',
            ),
          ],
          loadFolders: folders,
          loadMessages: messages,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Team mailbox'), findsOneWidget);
      expect(find.text('Sender Name'), findsNothing);
      await tester.ensureVisible(find.byKey(const ValueKey('account-work')));
      await tester.tap(find.byKey(const ValueKey('account-work')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('selected-mailbox')))
            .data,
        'work@example.invalid',
      );
    },
  );

  testWidgets(
    'message loading resolves to plain previews with accessible flags',
    (tester) async {
      final result = Completer<MessagePage>();
      await pumpMailbox(
        tester,
        loadMessages: ({accountId, folderId, required offset}) => result.future,
      );
      expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
      expect(find.text('No local messages in this folder'), findsNothing);
      result.complete(const MessagePage(messages: [first], hasMore: false));
      await tester.pumpAndSettle();
      expect(find.text('Sender'), findsOneWidget);
      expect(find.text('Project update'), findsOneWidget);
      final subjectContext = tester.element(find.text('Project update'));
      expect(
        DefaultTextStyle.of(subjectContext).style.color,
        PebbleColors.text.resolveFrom(subjectContext),
      );
      expect(find.text('A plain text preview'), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.paperclip), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.star_fill), findsOneWidget);
      final semantics = tester.ensureSemantics();
      expect(
        find.bySemanticsLabel(RegExp('Unread.*Sender', dotAll: true)),
        findsOneWidget,
      );
      semantics.dispose();
    },
  );

  testWidgets(
    'folder selection is scoped and survives tabs and responsive changes',
    (tester) async {
      final calls = <(String?, String?, int)>[];
      await pumpMailbox(
        tester,
        loadMessages: ({accountId, folderId, required offset}) async {
          calls.add((accountId, folderId, offset));
          return MessagePage(
            messages: [folderId == 'archive' ? first : second],
            hasMore: false,
          );
        },
      );
      await tester.pumpAndSettle();
      await chooseArchive(tester);
      expect(calls.last, ('work', 'archive', 0));
      expect(find.text('Project update'), findsOneWidget);
      await tester.tap(find.text('Board'));
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(1200, 1000);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Inbox'));
      await tester.pumpAndSettle();
      expect(find.text('Folders: Archive'), findsOneWidget);
      expect(find.text('Project update'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey('all-mailboxes')));
      await tester.tap(find.byKey(const ValueKey('all-mailboxes')));
      await tester.pumpAndSettle();
      expect(calls.last, (null, null, 0));
      expect(find.text('Project update'), findsNothing);
      expect(find.text('Other message'), findsOneWidget);
    },
  );

  testWidgets('late message results never overwrite the selected account', (
    tester,
  ) async {
    final old = Completer<MessagePage>();
    await pumpMailbox(
      tester,
      loadMessages: ({accountId, folderId, required offset}) async {
        if (accountId == 'work') return old.future;
        return const MessagePage(messages: [second], hasMore: false);
      },
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('account-work')));
    await tester.tap(find.byKey(const ValueKey('account-work')));
    await tester.pump();
    // Switching accounts keeps the current list on screen while the
    // new account loads in the background: no spinner, no blanking.
    expect(find.byType(CupertinoActivityIndicator), findsNothing);
    expect(find.text('Other message'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('account-personal')));
    await tester.tap(find.byKey(const ValueKey('account-personal')));
    await tester.pumpAndSettle();
    old.complete(const MessagePage(messages: [first], hasMore: false));
    await tester.pumpAndSettle();
    expect(find.text('Other message'), findsOneWidget);
    expect(find.text('Project update'), findsNothing);
  });

  testWidgets('late folder results do not start a stale message request', (
    tester,
  ) async {
    final old = Completer<List<FolderSummary>>();
    final calls = <String?>[];
    await pumpMailbox(
      tester,
      loadFolders: (accountId) async => accountId == 'work' ? old.future : [],
      loadMessages: ({accountId, folderId, required offset}) async {
        calls.add(accountId);
        return emptyPage;
      },
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('account-work')));
    await tester.tap(find.byKey(const ValueKey('account-work')));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('account-personal')));
    await tester.tap(find.byKey(const ValueKey('account-personal')));
    await tester.pumpAndSettle();
    old.complete([archive]);
    await tester.pumpAndSettle();
    expect(calls, [null, 'personal']);
    expect(find.text('Folders: Archive'), findsNothing);
  });

  testWidgets(
    'pagination retries the same offset and retains and deduplicates rows',
    (tester) async {
      final offsets = <int>[];
      var fail = true;
      await pumpMailbox(
        tester,
        loadMessages: ({accountId, folderId, required offset}) async {
          offsets.add(offset);
          if (offset == 0) {
            return const MessagePage(messages: [first], hasMore: true);
          }
          if (fail) {
            fail = false;
            throw StateError('/private/profile/secret.db');
          }
          return const MessagePage(messages: [first, second], hasMore: false);
        },
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Load more'));
      await tester.tap(find.text('Load more'));
      await tester.pumpAndSettle();
      expect(find.text('Project update'), findsOneWidget);
      expect(find.textContaining('secret.db'), findsNothing);
      await tester.ensureVisible(find.text('Retry'));
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(offsets, [0, 1, 1]);
      expect(find.byKey(const ValueKey('message-first')), findsOneWidget);
      expect(find.byKey(const ValueKey('message-second')), findsOneWidget);
      expect(find.text('Load more'), findsNothing);
      expect(find.text('Retry'), findsNothing);
    },
  );

  testWidgets('folder failure hides native details and can retry', (
    tester,
  ) async {
    var fail = true;
    await pumpMailbox(
      tester,
      loadFolders: (accountId) async {
        if (fail) {
          fail = false;
          throw StateError('/private/profile/secret.db');
        }
        return [archive];
      },
      loadMessages: ({accountId, folderId, required offset}) async =>
          const MessagePage(messages: [first], hasMore: false),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('account-work')));
    await tester.tap(find.byKey(const ValueKey('account-work')));
    await tester.pumpAndSettle();
    // A failed folder load keeps the current list on screen: no error
    // page, and native details stay hidden.
    expect(find.text('Local mail unavailable'), findsNothing);
    expect(find.textContaining('secret.db'), findsNothing);
    expect(find.text('Project update'), findsOneWidget);
    // Selecting the account again retries the load.
    await tester.ensureVisible(find.byKey(const ValueKey('account-personal')));
    await tester.tap(find.byKey(const ValueKey('account-personal')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('account-work')));
    await tester.tap(find.byKey(const ValueKey('account-work')));
    await tester.pumpAndSettle();
    expect(find.text('Project update'), findsOneWidget);
  });

  testWidgets(
    'refresh falls back to inbox when the selected folder is removed',
    (tester) async {
      var removed = false;
      final scopes = <String?>[];
      await pumpMailbox(
        tester,
        loadFolders: (accountId) async => removed ? [] : [archive],
        loadMessages: ({accountId, folderId, required offset}) async {
          scopes.add(folderId);
          return emptyPage;
        },
      );
      await tester.pumpAndSettle();
      await chooseArchive(tester);
      expect(scopes.last, 'archive');
      removed = true;
      await tester.tap(find.bySemanticsLabel('Refresh'));
      await tester.pumpAndSettle();
      expect(scopes.last, isNull);
      expect(find.text('Folders: Inbox'), findsOneWidget);
      expect(find.text('No local messages in this folder'), findsOneWidget);
    },
  );

  testWidgets(
    'long mail and invalid timestamps fit large text in dark Chinese layout',
    (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 3.2;
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      tester.view.physicalSize = const Size(320, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const longMail = MessagePreview(
        id: 'long',
        accountId: 'work',
        subject: '',
        snippet: '<script>plain untrusted preview text</script>',
        fromAddress: 'long-sender-address@example.invalid',
        fromName: '',
        dateSeconds: 9223372036854775807,
        isRead: false,
        isStarred: false,
        hasAttachments: false,
      );
      await tester.pumpWidget(
        PebbleApp(
          locale: const Locale('zh'),
          loadAccounts: () async => [work],
          loadFolders: folders,
          loadMessages: ({accountId, folderId, required offset}) async =>
              const MessagePage(messages: [longMail, first], hasMore: false),
        ),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('（无主题）'),
        100,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('（无主题）'), findsOneWidget);
      expect(
        find.text('<script>plain untrusted preview text</script>'),
        findsOneWidget,
      );
      await tester.scrollUntilVisible(
        find.text('Project update'),
        100,
        scrollable: find.byType(Scrollable).first,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
