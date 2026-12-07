import 'test_lifecycle.dart';

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/shortcut_bindings.dart';

import 'support/reader_fixture.dart';
import 'support/theme_preferences_fixture.dart';

typedef _Compose = Future<void> Function(ReplyIntent, bool Function());

Future<MessageDetail?> _load({
  required String accountId,
  String? folderId,
  required String messageId,
  required MessagePrivacyMode privacyMode,
}) async =>
    readerDetail(id: messageId, accountId: accountId, folderId: folderId);

Future<MessageDetail?> _loadRead({
  required String accountId,
  String? folderId,
  required String messageId,
  required MessagePrivacyMode privacyMode,
}) async => readerDetail(
  id: messageId,
  accountId: accountId,
  folderId: folderId,
  isRead: true,
);

void main() {
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  final navigator = GlobalKey<NavigatorState>();

  Future<ValueNotifier<MessageDetailPage>> show(
    WidgetTester tester, {
    _Compose? compose,
    UpdateMessageFlags? update,
    Future<MailArchiveUpdate> Function({
      required String accountId,
      String? folderId,
      required String messageId,
    })?
    archive,
    LoadMessageDetail load = _load,
    bool authorized = true,
    Future<bool> Function()? authorize,
    bool Function()? editingAuthorized,
    ValueChanged<int>? navigate,
    ShortcutPreferences? preferences,
  }) async {
    final page = ValueNotifier(
      MessageDetailPage(
        accountId: 'work',
        folderId: 'archive',
        messageId: 'message',
        loadMessageDetail: load,
        onCompose: compose,
        onNavigateMessage: navigate,
        updateMessageFlags:
            update ??
            ({
              required accountId,
              folderId,
              required messageId,
              isRead,
              isStarred,
            }) async => MailFlagUpdate(
              isRead: isRead ?? false,
              isStarred: isStarred ?? false,
              queued: false,
              unreadCount: 0,
            ),
        archiveMessage:
            archive ??
            ({required accountId, folderId, required messageId}) async =>
                const MailArchiveUpdate(queued: false, unreadCount: 0),
        editingAuthorized: editingAuthorized ?? () => authorized,
        authorizeEditing: authorize ?? () async => true,
      ),
    );
    addTearDown(page.dispose);
    await tester.pumpWidget(
      CupertinoApp(
        builder: (_, child) =>
            ShortcutScope(preferences: preferences, child: child!),
        navigatorKey: navigator,
        home: CupertinoPageScaffold(
          child: CupertinoButton(
            onPressed: () => navigator.currentState!.push<void>(
              CupertinoPageRoute(
                builder: (_) => ValueListenableBuilder<MessageDetailPage>(
                  valueListenable: page,
                  builder: (_, reader, _) => reader,
                ),
              ),
            ),
            child: const Text('Mailbox'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Mailbox'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    return page;
  }

  Future<void> key(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await tester.pump();
  }

  testWidgets(
    'custom reader bindings replace defaults while Escape remains available',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final preferences = ShortcutPreferences(
        namespace: () async => 'fixture',
        storage: MemoryThemeStorage(),
      );
      await tester.pump();
      await preferences.set(MailShortcut.reply, 'X');
      await preferences.set(MailShortcut.next, 'N');
      await preferences.set(MailShortcut.close, 'Z');
      final replies = <ReplyIntent>[];
      final offsets = <int>[];
      await show(
        tester,
        preferences: preferences,
        navigate: offsets.add,
        compose: (intent, _) async => replies.add(intent),
      );
      await key(tester, LogicalKeyboardKey.keyR);
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(replies, isEmpty);
      expect(offsets, isEmpty);
      await key(tester, LogicalKeyboardKey.keyX);
      await key(tester, LogicalKeyboardKey.keyN);
      expect(replies, [ReplyIntent.reply]);
      expect(offsets, [1]);
      await key(tester, LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(MessageDetailPage), findsNothing);
      await tester.pumpWidget(const SizedBox());
      preferences.dispose();
    },
  );

  Future<void> cover(WidgetTester tester, Widget content) async {
    unawaited(
      navigator.currentState!.push<void>(
        CupertinoPageRoute(
          builder: (_) => CupertinoPageScaffold(child: content),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
  }

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets(
      '$platform reader J/K navigate without requiring a loaded body',
      (tester) async {
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        debugDefaultTargetPlatformOverride = platform;
        final pending = Completer<MessageDetail?>();
        final offsets = <int>[];
        await show(
          tester,
          navigate: offsets.add,
          load: ({
            required accountId,
            folderId,
            required messageId,
            required privacyMode,
          }) => pending.future,
        );
        await key(tester, LogicalKeyboardKey.keyJ);
        await key(tester, LogicalKeyboardKey.keyK);
        expect(offsets, [1, -1]);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyJ);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyJ);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyJ);
        await tester.pump();
        expect(offsets, [1, -1, 1]);
        for (final modifier in [
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.metaLeft,
          LogicalKeyboardKey.altLeft,
          LogicalKeyboardKey.shiftLeft,
        ]) {
          await tester.sendKeyDownEvent(modifier);
          await key(tester, LogicalKeyboardKey.keyJ);
          await tester.sendKeyUpEvent(modifier);
        }
        expect(offsets, [1, -1, 1]);
        pending.completeError(StateError('Fixture body failure'));
        await tester.pump();
        await tester.pump();
        await key(tester, LogicalKeyboardKey.keyK);
        expect(offsets.last, -1);
        expect(offsets.length, 4);
      },
    );

    testWidgets(
      '$platform reply keys reuse scoped callbacks and coalesce an active reply',
      (tester) async {
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        debugDefaultTargetPlatformOverride = platform;
        final calls = <ReplyIntent>[];
        final offsets = <int>[];
        final completion = Completer<void>();
        late bool Function() current;
        await show(
          tester,
          navigate: offsets.add,
          compose: (intent, valid) async {
            calls.add(intent);
            current = valid;
            if (intent == ReplyIntent.reply) await completion.future;
          },
        );
        await key(tester, LogicalKeyboardKey.keyR);
        expect(current(), isTrue);
        await key(tester, LogicalKeyboardKey.keyR);
        await key(tester, LogicalKeyboardKey.keyA);
        await key(tester, LogicalKeyboardKey.keyF);
        await key(tester, LogicalKeyboardKey.keyJ);
        await key(tester, LogicalKeyboardKey.keyK);
        expect(calls, [ReplyIntent.reply]);
        expect(offsets, isEmpty);
        completion.complete();
        await tester.pump();
        await key(tester, LogicalKeyboardKey.keyA);
        await key(tester, LogicalKeyboardKey.keyF);
        expect(calls, [
          ReplyIntent.reply,
          ReplyIntent.replyAll,
          ReplyIntent.forward,
        ]);
      },
    );
  }

  testWidgets('star uses the displayed receipt and the exact message scope', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final calls = <(String, String?, String, bool?, bool?)>[];
    await show(
      tester,
      update:
          ({
            required accountId,
            folderId,
            required messageId,
            isRead,
            isStarred,
          }) async {
            calls.add((accountId, folderId, messageId, isRead, isStarred));
            return MailFlagUpdate(
              isRead: false,
              isStarred: isStarred!,
              queued: false,
              unreadCount: 0,
            );
          },
      load: _loadRead,
    );
    await key(tester, LogicalKeyboardKey.keyS);
    await tester.pump();
    expect(find.text('Remove star'), findsOneWidget);
    await key(tester, LogicalKeyboardKey.keyS);
    expect(calls, [
      ('work', 'archive', 'message', null, true),
      ('work', 'archive', 'message', null, false),
    ]);
  });

  testWidgets('reply buttons and keys share the same in-flight owner', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final pending = Completer<void>();
    final calls = <ReplyIntent>[];
    await show(
      tester,
      compose: (intent, _) async {
        calls.add(intent);
        await pending.future;
      },
    );
    await tester.ensureVisible(find.text('Reply'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply'));
    await tester.pump();
    await key(tester, LogicalKeyboardKey.keyA);
    expect(calls, [ReplyIntent.reply]);
    pending.complete();
    await tester.pump();
  });

  testWidgets(
    'star requires consent and native authorization before dispatch',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var grants = 0;
      var writes = 0;
      await show(
        tester,
        authorized: false,
        authorize: () async {
          grants++;
          return false;
        },
        update:
            ({
              required accountId,
              folderId,
              required messageId,
              isRead,
              isStarred,
            }) async {
              writes++;
              return const MailFlagUpdate(
                isRead: false,
                isStarred: true,
                queued: false,
                unreadCount: 0,
              );
            },
      );
      await key(tester, LogicalKeyboardKey.keyS);
      await tester.pump(const Duration(milliseconds: 400));
      expect(writes, 0);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(grants, 0);
      await key(tester, LogicalKeyboardKey.keyS);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(
        find.widgetWithText(CupertinoDialogAction, 'Allow changes'),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(grants, 1);
      expect(writes, 0);
    },
  );

  testWidgets(
    'archive repeats coalesce and queued receipts keep the reader open',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final completion = Completer<MailArchiveUpdate>();
      final calls = <(String, String?, String)>[];
      await show(
        tester,
        archive: ({required accountId, folderId, required messageId}) {
          calls.add((accountId, folderId, messageId));
          return completion.future;
        },
      );
      await key(tester, LogicalKeyboardKey.keyE);
      await key(tester, LogicalKeyboardKey.keyE);
      expect(calls, [('work', 'archive', 'message')]);
      completion.complete(
        const MailArchiveUpdate(queued: true, unreadCount: 0),
      );
      await tester.pump();
      await key(tester, LogicalKeyboardKey.keyE);
      expect(calls, hasLength(1));
      expect(find.byType(MessageDetailPage), findsOneWidget);
      expect(
        find.textContaining('Archive or restore is queued'),
        findsOneWidget,
      );
    },
  );

  testWidgets('successful archive returns to the original mailbox route', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await show(tester);
    await key(tester, LogicalKeyboardKey.keyE);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(MessageDetailPage), findsNothing);
    expect(find.text('Mailbox'), findsOneWidget);
  });

  testWidgets(
    'archive failure leaves the existing error and permits manual retry',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var attempts = 0;
      await show(
        tester,
        archive: ({required accountId, folderId, required messageId}) async {
          attempts++;
          throw StateError('PRIVATE_PROVIDER_ERROR');
        },
      );
      await key(tester, LogicalKeyboardKey.keyE);
      expect(
        find.textContaining('Could not archive or restore.'),
        findsOneWidget,
      );
      expect(find.textContaining('PRIVATE_PROVIDER_ERROR'), findsNothing);
      await key(tester, LogicalKeyboardKey.keyE);
      expect(attempts, 2);
      expect(find.byType(MessageDetailPage), findsOneWidget);
    },
  );

  testWidgets('Escape closes one reader layer without causing any write', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    var writes = 0;
    await show(
      tester,
      update:
          ({
            required accountId,
            folderId,
            required messageId,
            isRead,
            isStarred,
          }) async {
            writes++;
            throw StateError('Unexpected write');
          },
      load: _loadRead,
    );
    await key(tester, LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(MessageDetailPage), findsNothing);
    expect(find.text('Mailbox'), findsOneWidget);
    expect(writes, 0);
  });

  testWidgets(
    'loading mail cannot queue a reply or write for later execution',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final pending = Completer<MessageDetail?>();
      var replies = 0;
      var writes = 0;
      await show(
        tester,
        load: ({
          required accountId,
          folderId,
          required messageId,
          required privacyMode,
        }) => pending.future,
        compose: (_, _) async {
          replies++;
        },
        update:
            ({
              required accountId,
              folderId,
              required messageId,
              isRead,
              isStarred,
            }) async {
              writes++;
              throw StateError('Unexpected write');
            },
      );
      for (final letter in [
        LogicalKeyboardKey.keyR,
        LogicalKeyboardKey.keyS,
        LogicalKeyboardKey.keyE,
      ]) {
        await key(tester, letter);
      }
      pending.complete(readerDetail(folderId: 'archive', isRead: true));
      await tester.pump();
      await tester.pump();
      expect(replies, 0);
      expect(writes, 0);
      expect(find.byType(MessageDetailPage), findsOneWidget);
    },
  );

  testWidgets(
    'held keys and modifier combinations never repeat or become a write',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var replies = 0;
      var writes = 0;
      await show(
        tester,
        compose: (_, _) async {
          replies++;
        },
        update:
            ({
              required accountId,
              folderId,
              required messageId,
              isRead,
              isStarred,
            }) async {
              writes++;
              throw StateError('Unexpected write');
            },
        load: _loadRead,
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyR);
      await tester.pump();
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyR);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyR);
      for (final modifier in [
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.altLeft,
        LogicalKeyboardKey.shiftLeft,
      ]) {
        await tester.sendKeyDownEvent(modifier);
        await key(tester, LogicalKeyboardKey.keyS);
        await tester.sendKeyUpEvent(modifier);
      }
      expect(replies, 1);
      expect(writes, 0);
    },
  );

  testWidgets(
    'a covering editor owns input and cannot be popped by a reader key',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var replies = 0;
      final offsets = <int>[];
      await show(
        tester,
        navigate: offsets.add,
        compose: (_, _) async {
          replies++;
        },
      );
      final text = TextEditingController(text: 'Unfinished message');
      addTearDown(text.dispose);
      await cover(
        tester,
        CupertinoTextField(controller: text, autofocus: true),
      );
      for (final letter in [
        LogicalKeyboardKey.keyR,
        LogicalKeyboardKey.keyS,
        LogicalKeyboardKey.keyE,
        LogicalKeyboardKey.keyJ,
        LogicalKeyboardKey.keyK,
        LogicalKeyboardKey.escape,
      ]) {
        await key(tester, letter);
      }
      expect(text.text, 'Unfinished message');
      expect(find.byType(CupertinoTextField), findsOneWidget);
      expect(replies, 0);
      expect(offsets, isEmpty);
    },
  );

  testWidgets('a late successful archive never pops a covering route', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final completion = Completer<MailArchiveUpdate>();
    await show(
      tester,
      archive: ({required accountId, folderId, required messageId}) =>
          completion.future,
    );
    await key(tester, LogicalKeyboardKey.keyE);
    await cover(tester, const Text('Keep this dialog'));
    completion.complete(const MailArchiveUpdate(queued: false, unreadCount: 0));
    await tester.pump();
    await tester.pump();
    expect(find.text('Keep this dialog'), findsOneWidget);
    navigator.currentState!.pop();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(MessageDetailPage), findsOneWidget);
  });

  testWidgets(
    'scope replacement invalidates an old reply without clearing a newer one',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final first = Completer<void>();
      final second = Completer<void>();
      late bool Function() firstCurrent;
      late bool Function() secondCurrent;
      var newerReplies = 0;
      final page = await show(
        tester,
        compose: (_, valid) async {
          firstCurrent = valid;
          await first.future;
        },
      );
      await key(tester, LogicalKeyboardKey.keyR);
      page.value = MessageDetailPage(
        accountId: 'personal',
        folderId: 'inbox',
        messageId: 'other-message',
        loadMessageDetail: _load,
        onCompose: (_, valid) async {
          newerReplies++;
          secondCurrent = valid;
          await second.future;
        },
      );
      await tester.pump();
      await tester.pump();
      expect(firstCurrent(), isFalse);
      await key(tester, LogicalKeyboardKey.keyR);
      expect(secondCurrent(), isTrue);
      first.complete();
      await tester.pump();
      await key(tester, LogicalKeyboardKey.keyF);
      expect(newerReplies, 1);
      expect(secondCurrent(), isTrue);
      second.complete();
      await tester.pump();
    },
  );

  testWidgets(
    'a closing reader invalidates reply preparation before disposal',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final pending = Completer<void>();
      late bool Function() current;
      var opened = false;
      await show(
        tester,
        compose: (_, valid) async {
          current = valid;
          await pending.future;
          if (valid()) opened = true;
        },
      );
      await key(tester, LogicalKeyboardKey.keyR);
      expect(current(), isTrue);
      await key(tester, LogicalKeyboardKey.escape);
      expect(current(), isFalse);
      pending.complete();
      await tester.pump(const Duration(milliseconds: 400));
      expect(opened, isFalse);
      expect(find.text('Mailbox'), findsOneWidget);
    },
  );

  testWidgets(
    'inactive reader keys do not become delayed commands after resume',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var replies = 0;
      final offsets = <int>[];
      await show(
        tester,
        navigate: offsets.add,
        compose: (_, _) async {
          replies++;
        },
      );
      tester.binding.setTestLifecycleState(AppLifecycleState.inactive);
      await key(tester, LogicalKeyboardKey.keyR);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyK);
      await key(tester, LogicalKeyboardKey.escape);
      expect(replies, 0);
      expect(offsets, isEmpty);
      expect(find.byType(MessageDetailPage), findsOneWidget);
      tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(replies, 0);
      await key(tester, LogicalKeyboardKey.keyR);
      expect(replies, 1);
    },
  );

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('$platform does not activate desktop reader commands', (
      tester,
    ) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      debugDefaultTargetPlatformOverride = platform;
      var replies = 0;
      final offsets = <int>[];
      await show(
        tester,
        navigate: offsets.add,
        compose: (_, _) async {
          replies++;
        },
      );
      await key(tester, LogicalKeyboardKey.keyR);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyK);
      await key(tester, LogicalKeyboardKey.escape);
      expect(replies, 0);
      expect(offsets, isEmpty);
      expect(find.byType(MessageDetailPage), findsOneWidget);
    });
  }
}
