import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';

import 'support/reader_fixture.dart';

void main() {
  Future<void> pumpReader(
    WidgetTester tester,
    UpdateMessageFlags update, {
    bool authorized = true,
    Future<bool> Function()? authorize,
    Future<MailArchiveUpdate> Function({
      required String accountId,
      String? folderId,
      required String messageId,
    })?
    archive,
    String account = 'work',
    String folderId = 'archive',
    bool trashed = false,
    bool read = false,
    double scale = 1,
    bool dark = false,
    Future<MailLifecycleUpdate> Function({
      required String accountId,
      String? folderId,
      required String messageId,
    })?
    deleteMessage,
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        theme: CupertinoThemeData(
          brightness: dark ? Brightness.dark : Brightness.light,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: MessageDetailPage(
          accountId: account,
          folderId: folderId,
          messageId: 'message',
          loadMessageDetail:
              ({
                required accountId,
                folderId,
                required messageId,
                required privacyMode,
              }) async => readerDetail(
                accountId: accountId,
                folderId: folderId,
                isTrashed: trashed,
                isRead: read,
              ),
          updateMessageFlags: update,
          archiveMessage:
              archive ??
              ({required accountId, folderId, required messageId}) async =>
                  const MailArchiveUpdate(queued: false, unreadCount: 0),
          editingAuthorized: () => authorized,
          authorizeEditing: authorize ?? () async => true,
          deleteMessage:
              deleteMessage ??
              ({required accountId, folderId, required messageId}) async =>
                  const MailLifecycleUpdate(queued: false, unreadCount: 0),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  MailFlagUpdate result({
    bool read = false,
    bool star = false,
    bool queued = false,
  }) => MailFlagUpdate(
    isRead: read,
    isStarred: star,
    queued: queued,
    unreadCount: 0,
  );

  testWidgets('passive reading and cancelling editing never dispatch writes', (
    tester,
  ) async {
    var calls = 0;
    await pumpReader(tester, ({
      required accountId,
      folderId,
      required messageId,
      isRead,
      isStarred,
    }) async {
      calls++;
      return result();
    }, authorized: false);
    expect(calls, 0);
    await tester.tap(find.byKey(const ValueKey('message-toggle-star')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Allow mail changes?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(calls, 0);
  });

  testWidgets(
    'confirmed scoped actions report success and update both button states',
    (tester) async {
      var grants = 0;
      final calls = <(String, String?, String, bool?, bool?)>[];
      await pumpReader(
        tester,
        ({
          required accountId,
          folderId,
          required messageId,
          isRead,
          isStarred,
        }) async {
          calls.add((accountId, folderId, messageId, isRead, isStarred));
          return result(read: isRead ?? false, star: isStarred ?? false);
        },
        authorized: false,
        authorize: () async {
          grants++;
          return true;
        },
      );
      await tester.tap(find.byKey(const ValueKey('message-toggle-read')));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(grants, 1);
      expect(calls, [('work', 'archive', 'message', true, null)]);
      expect(find.text('Mark unread'), findsOneWidget);
      expect(find.text('Change saved.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('cancelled native access never dispatches the requested action', (
    tester,
  ) async {
    var calls = 0;
    await pumpReader(
      tester,
      ({
        required accountId,
        folderId,
        required messageId,
        isRead,
        isStarred,
      }) async {
        calls++;
        return result();
      },
      authorized: false,
      authorize: () async => false,
    );
    await tester.tap(find.byKey(const ValueKey('message-toggle-star')));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('Allow changes'));
    await tester.pumpAndSettle();
    expect(calls, 0);
    expect(find.text('Change saved.'), findsNothing);
  });

  testWidgets('queued writes retain old local flags and show pending status', (
    tester,
  ) async {
    await pumpReader(
      tester,
      ({
        required accountId,
        folderId,
        required messageId,
        isRead,
        isStarred,
      }) async => result(queued: true),
    );
    await tester.tap(find.byKey(const ValueKey('message-toggle-star')));
    await tester.pumpAndSettle();
    expect(find.text('Add star'), findsOneWidget);
    expect(find.text('Remove star'), findsNothing);
    expect(find.textContaining('Change queued'), findsOneWidget);
    expect(find.text('Change saved.'), findsNothing);
  });

  testWidgets('sensitive errors are redacted and the user can retry', (
    tester,
  ) async {
    var calls = 0;
    await pumpReader(tester, ({
      required accountId,
      folderId,
      required messageId,
      isRead,
      isStarred,
    }) async {
      if (++calls == 1) throw StateError('/private/profile SECRET_TOKEN');
      return result(star: true);
    }, read: true);
    await tester.tap(find.byKey(const ValueKey('message-toggle-star')));
    await tester.pumpAndSettle();
    expect(find.textContaining('SECRET_TOKEN'), findsNothing);
    expect(find.textContaining('Change unavailable.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('message-toggle-star')));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('Remove star'), findsOneWidget);
  });

  testWidgets(
    'duplicate taps and stale completions cannot update another reader scope',
    (tester) async {
      final pending = Completer<MailFlagUpdate>();
      var calls = 0;
      Future<MailFlagUpdate> update({
        required String accountId,
        String? folderId,
        required String messageId,
        bool? isRead,
        bool? isStarred,
      }) {
        calls++;
        return pending.future;
      }

      await pumpReader(tester, update, read: true);
      await tester.tap(find.byKey(const ValueKey('message-toggle-read')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('message-toggle-read')));
      await tester.pump();
      expect(calls, 1);
      await pumpReader(tester, update, account: 'other', read: true);
      pending.complete(result(read: true));
      await tester.pumpAndSettle();
      expect(find.text('Mark unread'), findsOneWidget);
      expect(find.text('Change saved.'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('mail actions fit narrow dark layouts at maximum text size', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpReader(
      tester,
      ({
        required accountId,
        folderId,
        required messageId,
        isRead,
        isStarred,
      }) async => result(),
      scale: 3.2,
      dark: true,
    );
    expect(find.byKey(const ValueKey('message-toggle-read')), findsOneWidget);
    expect(find.byKey(const ValueKey('message-toggle-star')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('archive requires authorization and then returns to the inbox', (
    tester,
  ) async {
    final calls = <(String, String?, String)>[];
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      CupertinoApp(
        navigatorKey: navigator,
        home: Builder(
          builder: (context) => CupertinoPageScaffold(
            child: Center(
              child: CupertinoButton(
                key: const ValueKey('open-reader'),
                onPressed: () => Navigator.push<void>(
                  context,
                  CupertinoPageRoute<void>(
                    builder: (_) => MessageDetailPage(
                      accountId: 'work',
                      folderId: 'inbox',
                      messageId: 'message',
                      loadMessageDetail:
                          ({
                            required accountId,
                            folderId,
                            required messageId,
                            required privacyMode,
                          }) async => readerDetail(
                            accountId: accountId,
                            folderId: folderId,
                          ),
                      updateMessageFlags: ({
                        required accountId,
                        folderId,
                        required messageId,
                        isRead,
                        isStarred,
                      }) async => result(),
                      editingAuthorized: () => false,
                      authorizeEditing: () async => true,
                      archiveMessage:
                          ({
                            required accountId,
                            folderId,
                            required messageId,
                          }) async {
                            calls.add((accountId, folderId, messageId));
                            return const MailArchiveUpdate(
                              queued: false,
                              unreadCount: 0,
                            );
                          },
                    ),
                  ),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open-reader')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('message-archive')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Allow mail changes?'), findsOneWidget);
    await tester.tap(find.text('Allow changes'));
    await tester.pumpAndSettle();
    expect(calls, [('work', 'inbox', 'message')]);
    expect(navigator.currentState!.canPop(), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'queued archive stays local, reports retry, and blocks duplicate queueing',
    (tester) async {
      var calls = 0;
      await pumpReader(
        tester,
        ({
          required accountId,
          folderId,
          required messageId,
          isRead,
          isStarred,
        }) async => result(),
        archive: ({required accountId, folderId, required messageId}) async {
          calls++;
          return const MailArchiveUpdate(queued: true, unreadCount: 0);
        },
      );
      await tester.tap(find.byKey(const ValueKey('message-archive')));
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(
        find.text(
          'Archive or restore is queued and will retry when the account is reachable.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('message-archive')));
      await tester.pump();
      expect(calls, 1);
      expect(find.text('Archive'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('archive and restore labels follow the verified folder role', (
    tester,
  ) async {
    await tester.pumpWidget(
      CupertinoApp(
        home: MessageDetailPage(
          accountId: 'work',
          folderId: 'archive',
          messageId: 'message',
          loadMessageDetail:
              ({
                required accountId,
                folderId,
                required messageId,
                required privacyMode,
              }) async => readerDetail(
                accountId: accountId,
                folderId: folderId,
                isArchived: true,
              ),
          updateMessageFlags: ({
            required accountId,
            folderId,
            required messageId,
            isRead,
            isStarred,
          }) async => result(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Restore'), findsOneWidget);
  });

  testWidgets('permanent deletion is confirmed and remains profile scoped', (
    tester,
  ) async {
    var grants = 0;
    final calls = <(String, String?, String)>[];
    await pumpReader(
      tester,
      ({
        required accountId,
        folderId,
        required messageId,
        isRead,
        isStarred,
      }) async => result(),
      authorized: false,
      authorize: () async {
        grants++;
        return true;
      },
      folderId: 'trash',
      trashed: true,
      deleteMessage:
          ({required accountId, folderId, required messageId}) async {
            calls.add((accountId, folderId, messageId));
            return const MailLifecycleUpdate(queued: false, unreadCount: 0);
          },
    );

    await tester.tap(find.byKey(const ValueKey('message-delete-permanent')));
    await tester.pumpAndSettle();
    expect(find.text('Delete permanently?'), findsOneWidget);
    expect(
      find.text(
        'This message will be permanently deleted and cannot be restored.',
      ),
      findsOneWidget,
    );
    expect(calls, isEmpty);
    expect(grants, 0);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);

    await tester.tap(find.byKey(const ValueKey('message-delete-permanent')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CupertinoDialogAction, 'Delete permanently'),
    );
    await tester.pumpAndSettle();
    expect(find.text('Allow mail changes?'), findsOneWidget);
    expect(calls, isEmpty);
    await tester.tap(find.text('Allow changes'));
    await tester.pumpAndSettle();
    expect(grants, 1);
    expect(calls, [('work', 'trash', 'message')]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('permanent-delete confirmation fits large dark text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpReader(
      tester,
      ({
        required accountId,
        folderId,
        required messageId,
        isRead,
        isStarred,
      }) async => result(),
      folderId: 'trash',
      trashed: true,
      scale: 3.2,
      dark: true,
    );
    await tester.ensureVisible(
      find.byKey(const ValueKey('message-delete-permanent')),
    );
    await tester.tap(find.byKey(const ValueKey('message-delete-permanent')));
    await tester.pumpAndSettle();
    expect(find.text('Delete permanently?'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an in-flight archive disables other mail writes', (
    tester,
  ) async {
    final pending = Completer<MailArchiveUpdate>();
    var flagCalls = 0;
    await pumpReader(
      tester,
      ({
        required accountId,
        folderId,
        required messageId,
        isRead,
        isStarred,
      }) async {
        flagCalls++;
        return result();
      },
      archive: ({required accountId, folderId, required messageId}) =>
          pending.future,
      read: true,
    );
    await tester.tap(find.byKey(const ValueKey('message-archive')));
    await tester.pump();
    for (final key in [
      'message-toggle-read',
      'message-toggle-star',
      'message-archive',
    ]) {
      expect(
        tester.widget<CupertinoButton>(find.byKey(ValueKey(key))).onPressed,
        isNull,
      );
    }
    expect(flagCalls, 0);
    pending.complete(const MailArchiveUpdate(queued: true, unreadCount: 0));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a replaced reader ignores an old archive completion in the same scope',
    (tester) async {
      final pending = Completer<MailArchiveUpdate>();
      Future<MailArchiveUpdate> archive({
        required String accountId,
        String? folderId,
        required String messageId,
      }) => pending.future;
      Future<MailFlagUpdate> update({
        required String accountId,
        String? folderId,
        required String messageId,
        bool? isRead,
        bool? isStarred,
      }) async => result();
      await pumpReader(tester, update, archive: archive);
      await tester.tap(find.byKey(const ValueKey('message-archive')));
      await tester.pump();
      await pumpReader(tester, update, archive: archive);
      pending.complete(const MailArchiveUpdate(queued: true, unreadCount: 0));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Archive or restore is queued and will retry when the account is reachable.',
        ),
        findsNothing,
      );
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('message-archive')),
            )
            .onPressed,
        isNotNull,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
