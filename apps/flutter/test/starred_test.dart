import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';

import 'mailbox_test.dart' as fixture;
import 'support/reader_fixture.dart';

const star = MessagePreview(
  id: 'archived',
  accountId: 'work',
  readerFolderId: 'archive',
  subject: 'Archived star',
  snippet: 'Saved for later',
  fromAddress: 'sender@example.invalid',
  fromName: 'Sender',
  dateSeconds: 1795680000,
  isRead: false,
  isStarred: true,
  hasAttachments: false,
);
const starPage = MessagePage(messages: [star], hasMore: false);

Future<void> pumpStarred(
  WidgetTester tester,
  LoadSavedMessages load, {
  Locale locale = const Locale('en'),
  LoadSavedMessages? loadSnoozed,
  bool selectWork = true,
}) async {
  tester.view.physicalSize = const Size(390, 1200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    PebbleApp(
      locale: locale,
      loadAccounts: fixture.accounts,
      loadFolders: fixture.folders,
      loadMessages: fixture.messages,
      loadBoard: fixture.emptyBoard,
      loadStarredMessages: load,
      loadSnoozedMessages:
          loadSnoozed ??
          ({required accountId, required offset}) async => fixture.emptyPage,
      loadMessageDetail:
          ({
            required accountId,
            folderId,
            required messageId,
            required privacyMode,
          }) async {
            expect(
              (accountId, folderId, messageId),
              ('work', 'archive', 'archived'),
            );
            return readerDetail(
              id: messageId,
              accountId: accountId,
              folderId: folderId,
            );
          },
    ),
  );
  await tester.pumpAndSettle();
  if (selectWork) {
    await tester.tap(find.byKey(const ValueKey('account-work')));
    await tester.pumpAndSettle();
  }
}

Future<void> chooseStars(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('choose-folder')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('view-starred')));
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  testWidgets(
    'account stars open archived mail in its verified folder and survive navigation',
    (tester) async {
      final calls = <(String?, int)>[];
      await pumpStarred(tester, ({required accountId, required offset}) async {
        calls.add((accountId, offset));
        return starPage;
      });
      expect(calls, isEmpty);
      await chooseStars(tester);
      await tester.pumpAndSettle();
      expect(calls, [('work', 0)]);
      final navigation = tester.widget<CupertinoSliverNavigationBar>(
        find.byType(CupertinoSliverNavigationBar),
      );
      expect((navigation.middle as Text).data, 'Starred');
      expect(navigation.alwaysShowMiddle, isFalse);
      final viewLabel = tester.widget<Text>(find.text('Mail view: Starred'));
      expect(
        viewLabel.style?.color,
        CupertinoColors.label.resolveFrom(
          tester.element(find.text('Mail view: Starred')),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('message-archived')));
      await tester.pumpAndSettle();
      expect(find.byType(MessageDetailPage), findsOneWidget);
      await tester.tap(find.byType(CupertinoNavigationBarBackButton));
      await tester.pumpAndSettle();
      expect(find.text('Mail view: Starred'), findsOneWidget);
      await tester.tap(find.text('Board'));
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(1200, 1000);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Inbox'));
      await tester.pumpAndSettle();
      expect(find.text('Archived star'), findsOneWidget);
      expect(find.text('Mail view: Starred'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('choose-folder')));
      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byType(CupertinoActionSheet)).width,
        lessThanOrEqualTo(600),
      );
      await tester.tap(find.byKey(const ValueKey('folder-archive')));
      await tester.pumpAndSettle();
      expect(find.text('Folders: Archive'), findsOneWidget);
      expect(find.text('Archived star'), findsNothing);
    },
  );

  testWidgets(
    'star pages preserve rows, raw offsets, and account scope on retries',
    (tester) async {
      final calls = <(String?, int)>[];
      var failed = false;
      await pumpStarred(tester, ({required accountId, required offset}) async {
        calls.add((accountId, offset));
        if (accountId != 'work') return fixture.emptyPage;
        if (offset == 0) {
          return const MessagePage(messages: [star], hasMore: true);
        }
        if (!failed) {
          failed = true;
          throw StateError('/private/secret.db');
        }
        return const MessagePage(
          messages: [star, fixture.first],
          hasMore: true,
        );
      });
      await chooseStars(tester);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Load more'));
      await tester.tap(find.text('Load more'));
      await tester.pumpAndSettle();
      expect(find.text('Archived star'), findsOneWidget);
      expect(find.textContaining('secret.db'), findsNothing);
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(calls, [('work', 0), ('work', 1), ('work', 1)]);
      await tester.ensureVisible(find.text('Load more'));
      await tester.tap(find.text('Load more'));
      await tester.pumpAndSettle();
      expect(calls.last, ('work', 3));
      await tester.ensureVisible(
        find.byKey(const ValueKey('account-personal')),
      );
      await tester.tap(find.byKey(const ValueKey('account-personal')));
      await tester.pumpAndSettle();
      expect(calls.last, ('personal', 0));
      expect(find.text('No local starred messages'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('all-mailboxes')));
      await tester.pumpAndSettle();
      expect(calls.last, (null, 0));
      expect(find.text('Mail view: Starred'), findsOneWidget);
      expect(find.byKey(const ValueKey('choose-folder')), findsOneWidget);
    },
  );

  testWidgets('late stars and disposed requests cannot replace current mail', (
    tester,
  ) async {
    final pending = Completer<MessagePage>();
    await pumpStarred(
      tester,
      ({required accountId, required offset}) =>
          accountId == null ? Future.value(fixture.emptyPage) : pending.future,
    );
    await chooseStars(tester);
    await tester.tap(find.byKey(const ValueKey('all-mailboxes')));
    await tester.pumpAndSettle();
    pending.complete(starPage);
    await tester.pumpAndSettle();
    expect(find.text('Archived star'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    final disposed = Completer<MessagePage>();
    await pumpStarred(
      tester,
      ({required accountId, required offset}) => disposed.future,
    );
    await chooseStars(tester);
    await tester.pumpWidget(const SizedBox());
    disposed.complete(starPage);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'unified stars and snoozed mail keep mailbox scope and reader folder',
    (tester) async {
      final stars = <(String?, int)>[];
      final snoozes = <(String?, int)>[];
      await pumpStarred(
        tester,
        ({required accountId, required offset}) async {
          stars.add((accountId, offset));
          return starPage;
        },
        selectWork: false,
        loadSnoozed: ({required accountId, required offset}) async {
          snoozes.add((accountId, offset));
          return MessagePage(
            messages: [
              MessagePreview(
                id: star.id,
                accountId: star.accountId,
                readerFolderId: star.readerFolderId,
                subject: star.subject,
                snippet: star.snippet,
                fromAddress: star.fromAddress,
                fromName: star.fromName,
                dateSeconds: star.dateSeconds,
                snoozedUntilSeconds: 1795766400,
                isRead: star.isRead,
                isStarred: star.isStarred,
                hasAttachments: star.hasAttachments,
              ),
            ],
            hasMore: false,
          );
        },
      );
      await chooseStars(tester);
      await tester.pumpAndSettle();
      expect(stars, [(null, 0)]);
      await tester.tap(find.byKey(const ValueKey('choose-folder')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('view-snoozed')));
      await tester.pumpAndSettle();
      expect(snoozes, [(null, 0)]);
      expect(find.text('Mail view: Snoozed'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('account-work')));
      await tester.pumpAndSettle();
      expect(snoozes.last, ('work', 0));
      await tester.ensureVisible(
        find.byKey(const ValueKey('message-archived')),
      );
      expect(find.textContaining('Snoozed until'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('message-archived')));
      await tester.pumpAndSettle();
      expect(find.byType(MessageDetailPage), findsOneWidget);
    },
  );

  testWidgets(
    'initial star failure is redacted, retryable, and refresh stays scoped',
    (tester) async {
      var calls = 0;
      await pumpStarred(tester, ({required accountId, required offset}) async {
        expect((accountId, offset), ('work', 0));
        if (++calls == 1) throw StateError('/private/secret.db');
        return starPage;
      });
      await chooseStars(tester);
      await tester.pumpAndSettle();
      expect(find.text('Local mail unavailable'), findsOneWidget);
      expect(find.textContaining('secret.db'), findsNothing);
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.text('Archived star'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Refresh'));
      await tester.pumpAndSettle();
      expect(calls, 3);
      expect(find.text('Mail view: Starred'), findsOneWidget);
    },
  );

  testWidgets(
    'cancelled, dismissed, duplicate and obsolete view callbacks do not change scope',
    (tester) async {
      var calls = 0;
      await pumpStarred(tester, ({required accountId, required offset}) async {
        calls++;
        return starPage;
      });
      await tester.tap(find.byKey(const ValueKey('choose-folder')));
      await tester.pumpAndSettle();
      final old = tester
          .widget<CupertinoActionSheetAction>(
            find.byKey(const ValueKey('view-starred')),
          )
          .onPressed;
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      old();
      await tester.pumpAndSettle();
      expect(calls, 0);
      await tester.tap(find.byKey(const ValueKey('choose-folder')));
      await tester.pumpAndSettle();
      final select = tester
          .widget<CupertinoActionSheetAction>(
            find.byKey(const ValueKey('view-starred')),
          )
          .onPressed;
      select();
      select();
      await tester.pumpAndSettle();
      expect(calls, 1);
      final row = tester
          .widget<CupertinoButton>(
            find.descendant(
              of: find.byKey(const ValueKey('message-archived')),
              matching: find.byType(CupertinoButton),
            ),
          )
          .onPressed!;
      await tester.tap(find.byKey(const ValueKey('all-mailboxes')));
      await tester.pumpAndSettle();
      row();
      await tester.pumpAndSettle();
      expect(find.byType(MessageDetailPage), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'replacing a starred loader invalidates its pending page and view sheet',
    (tester) async {
      final pending = Completer<MessagePage>();
      await pumpStarred(
        tester,
        ({required accountId, required offset}) => pending.future,
      );
      await chooseStars(tester);
      await tester.tap(find.byKey(const ValueKey('choose-folder')));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final oldSelection = tester
          .widget<CupertinoActionSheetAction>(
            find.byKey(const ValueKey('folder-archive')),
          )
          .onPressed;
      var replacements = 0;
      await tester.pumpWidget(
        PebbleApp(
          loadAccounts: fixture.accounts,
          loadFolders: fixture.folders,
          loadMessages: fixture.messages,
          loadStarredMessages: ({required accountId, required offset}) async {
            replacements++;
            return fixture.emptyPage;
          },
        ),
      );
      await tester.pumpAndSettle();
      oldSelection();
      await tester.pumpAndSettle();
      pending.complete(starPage);
      await tester.pumpAndSettle();
      expect(replacements, 1);
      expect(find.text('Mail view: Starred'), findsOneWidget);
      expect(find.text('No local starred messages'), findsOneWidget);
      expect(find.text('Archived star'), findsNothing);
      expect(find.byType(CupertinoActionSheet), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('stars remain available for an account without folders', (
    tester,
  ) async {
    await pumpStarred(
      tester,
      ({required accountId, required offset}) async => fixture.emptyPage,
    );
    await tester.tap(find.byKey(const ValueKey('account-personal')));
    await tester.pumpAndSettle();
    await chooseStars(tester);
    await tester.pumpAndSettle();
    expect(find.text('No local starred messages'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Chinese dark 320pt maximum text keeps view actions reachable', (
    tester,
  ) async {
    await pumpStarred(
      tester,
      ({required accountId, required offset}) async => fixture.emptyPage,
      locale: const Locale('zh'),
    );
    tester.view.physicalSize = const Size(320, 1000);
    tester.platformDispatcher.textScaleFactorTestValue = 3.2;
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('account-work')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('choose-folder')));
    expect(
      MediaQuery.textScalerOf(
        tester.element(find.byKey(const ValueKey('choose-folder'))),
      ).scale(1),
      3.2,
    );
    expect(
      CupertinoTheme.brightnessOf(
        tester.element(find.byKey(const ValueKey('choose-folder'))),
      ),
      Brightness.dark,
    );
    expect(
      tester.getSize(find.byKey(const ValueKey('choose-folder'))).height,
      greaterThanOrEqualTo(44),
    );
    await chooseStars(tester);
    await tester.pumpAndSettle();
    expect(find.text('还没有本地星标邮件'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
