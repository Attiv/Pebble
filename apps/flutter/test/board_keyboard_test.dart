import 'test_lifecycle.dart';

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/board_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';

import 'support/reader_fixture.dart';

const _personal = AccountSummary(
  id: 'personal',
  email: 'personal@example.invalid',
  displayName: 'Personal',
  provider: 'gmail',
);

class _Actions extends ProfileMailActions {
  var authorizations = 0;
  @override
  bool get authorized => false;
  @override
  Future<bool> authorize({String? expectedDirectory, bool restoreOnly = false, bool autoStartSync = false}) async {
    if (restoreOnly) return false;
    authorizations++;
    return false;
  }
}

typedef _Scope = ({int revision, String? accountId});

MessagePreview _message(
  int index, {
  BoardColumn column = BoardColumn.todo,
  String accountId = 'work',
  String? folder = 'archive',
}) => MessagePreview(
  id: '${column.name}-$index',
  accountId: accountId,
  readerFolderId: folder,
  subject: 'Card ${column.name} $index',
  snippet: 'Stored card preview',
  fromAddress: 'sender@example.invalid',
  fromName: 'Sender',
  dateSeconds: 1795680000 - index,
  isRead: false,
  isStarred: false,
  hasAttachments: false,
);

void main() {
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);
  final navigator = GlobalKey<NavigatorState>();

  Future<({ValueNotifier<_Scope> scope, _Actions actions})> show(
    WidgetTester tester, {
    double width = 650,
    double scale = 1,
    LoadBoardMessages? load,
    ValueChanged<MessagePreview>? open,
    void Function(MessagePreview, AdjacentMailboxMessage)? openInList,
    String? accountId,
  }) async {
    tester.view.physicalSize = Size(width, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final scope = ValueNotifier<_Scope>((revision: 0, accountId: accountId));
    final actions = _Actions();
    addTearDown(scope.dispose);
    addTearDown(actions.dispose);
    final loader =
        load ??
        ({required accountId, required column, required offset}) async =>
            MessagePage(
              messages: List.generate(
                3,
                (index) => _message(index, column: column),
              ),
              hasMore: false,
            );
    await tester.pumpWidget(
      CupertinoApp(
        navigatorKey: navigator,
        theme: const CupertinoThemeData(brightness: Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: ValueListenableBuilder<_Scope>(
          valueListenable: scope,
          builder: (_, value, _) => BoardPage(
            accounts: const [readerAccount, _personal],
            accountId: value.accountId,
            source: value.revision,
            profileDirectory: '/fixture/profile',
            actions: actions,
            load: loader,
            onOpenMessage: open ?? (_) {},
            onOpenMessageInList: openInList,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (scope: scope, actions: actions);
  }

  Future<void> key(WidgetTester tester, LogicalKeyboardKey value) async {
    await tester.sendKeyEvent(
      value,
      // Flutter's Windows raw-key map omits Numpad Enter.
      platform: value == LogicalKeyboardKey.numpadEnter ? 'linux' : null,
    );
    await tester.pumpAndSettle();
  }

  List<BoardCard> selected(WidgetTester tester) => tester
      .widgetList<BoardCard>(find.byType(BoardCard))
      .where((row) => row.keyboardSelected)
      .toList();

  Future<void> focusColumn(WidgetTester tester, BoardColumn column) async {
    Focus.of(tester.element(find.byKey(ValueKey('board-lane-${column.name}'))))
        .requestFocus();
    await tester.pumpAndSettle();
  }

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('$platform board J/K and Enter never reorder cards', (
      tester,
    ) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      debugDefaultTargetPlatformOverride = platform;
      final opened = <String>[];
      final fixture = await show(
        tester,
        open: (message) => opened.add(message.id),
      );
      expect(selected(tester), isEmpty);
      await key(tester, LogicalKeyboardKey.keyK);
      await key(tester, LogicalKeyboardKey.keyK);
      expect(selected(tester).single.message.id, 'todo-0');
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(selected(tester).single.message.id, 'todo-1');
      expect(opened, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(opened, ['todo-1']);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(selected(tester).single.message.id, 'todo-2');
      await key(tester, LogicalKeyboardKey.numpadEnter);
      expect(opened, ['todo-1', 'todo-2']);
      expect(fixture.actions.authorizations, 0);
    });
  }

  testWidgets(
    'wide column focus retains independent cursors and bounded sequences',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      late AdjacentMailboxMessage adjacent;
      await show(tester, width: 1150, openInList: (_, next) => adjacent = next);
      await key(tester, LogicalKeyboardKey.enter);
      final todoSequence = adjacent;
      await key(tester, LogicalKeyboardKey.keyJ);
      await focusColumn(tester, BoardColumn.waiting);
      expect(selected(tester), isEmpty);
      expect(todoSequence(_message(0), 1), isNull);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(selected(tester).single.message.id, 'waiting-1');
      await key(tester, LogicalKeyboardKey.enter);
      final waitingSequence = adjacent;
      final first = _message(0, column: BoardColumn.waiting);
      expect(waitingSequence(first, 1)!.message.id, 'waiting-1');
      expect(waitingSequence(first, -1), isNull);
      expect(waitingSequence(first, 0), isNull);
      expect(waitingSequence(_message(0), 1), isNull);
      await focusColumn(tester, BoardColumn.todo);
      expect(selected(tester).single.message.id, 'todo-1');
      expect(waitingSequence(first, 1), isNull);
    },
  );

  testWidgets('compact column switching and refresh revoke old sequences', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    late AdjacentMailboxMessage adjacent;
    final fixture = await show(
      tester,
      openInList: (_, next) => adjacent = next,
    );
    await key(tester, LogicalKeyboardKey.enter);
    final previous = adjacent;
    await tester.tap(find.byKey(const ValueKey('board-column-waiting')));
    await tester.pumpAndSettle();
    expect(previous(_message(0), 1), isNull);
    expect(selected(tester), isEmpty);
    await key(tester, LogicalKeyboardKey.enter);
    final waiting = adjacent;
    final first = _message(0, column: BoardColumn.waiting);
    expect(waiting(first, 1)!.folderId, 'archive');
    await tester.tap(find.byKey(const ValueKey('board-refresh')));
    await tester.pumpAndSettle();
    expect(waiting(first, 1), isNull);
    expect(selected(tester), isEmpty);
    fixture.scope.value = (revision: 1, accountId: 'personal');
    await tester.pumpAndSettle();
    expect(waiting(first, 1), isNull);
    await tester.pumpWidget(const SizedBox());
    expect(waiting(first, 1), isNull);
  });

  testWidgets(
    'cross-account targets retain folders and reject invalid results',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      late AdjacentMailboxMessage adjacent;
      await show(
        tester,
        openInList: (_, next) => adjacent = next,
        load: ({required accountId, required column, required offset}) async =>
            MessagePage(
              messages: [
                _message(0),
                _message(1, accountId: 'personal', folder: 'personal-inbox'),
                _message(2, folder: null),
                _message(3, accountId: 'unknown'),
              ],
              hasMore: false,
            ),
      );
      await key(tester, LogicalKeyboardKey.enter);
      final target = adjacent(_message(0), 1)!;
      expect(target.message.accountId, 'personal');
      expect(target.folderId, 'personal-inbox');
      expect(adjacent(target.message, 1), isNull);
      expect(adjacent(_message(2), 1), isNull);
    },
  );

  testWidgets('explicit pagination retains cursor IDs and deduplicates cards', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final offsets = <int>[];
    await show(
      tester,
      load: ({required accountId, required column, required offset}) async {
        offsets.add(offset);
        return MessagePage(
          messages: offset == 0
              ? [_message(0), _message(1)]
              : [_message(1), _message(2)],
          hasMore: offset == 0,
        );
      },
    );
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.keyJ);
    expect(offsets, [0]);
    final more = find.text('Load more');
    await tester.ensureVisible(more);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(offsets, [0, 2]);
    expect(selected(tester).single.message.id, 'todo-1');
    expect(find.byKey(const ValueKey('board-card-todo-1')), findsOneWidget);
    await key(tester, LogicalKeyboardKey.keyJ);
    expect(selected(tester).single.message.id, 'todo-2');
  });

  testWidgets(
    'native card-action Enter stays an action and blocks navigation',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final opened = <String>[];
      final fixture = await show(
        tester,
        open: (message) => opened.add(message.id),
      );
      await key(tester, LogicalKeyboardKey.keyJ);
      final action = find.byKey(const ValueKey('board-actions-todo-0'));
      await tester.ensureVisible(action);
      Focus.of(
        tester.element(
          find.descendant(of: action, matching: find.byType(Text)),
        ),
      ).requestFocus();
      await tester.pump();
      await key(tester, LogicalKeyboardKey.enter);
      expect(find.byType(CupertinoActionSheet), findsOneWidget);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyK);
      expect(opened, isEmpty);
      expect(fixture.actions.authorizations, 0);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('active dragging suppresses all board keyboard navigation', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <String>[];
    final fixture = await show(
      tester,
      open: (message) => opened.add(message.id),
    );
    await key(tester, LogicalKeyboardKey.keyJ);
    final handle = find.byKey(const ValueKey('board-drag-todo-0'));
    await tester.ensureVisible(handle);
    final gesture = await tester.startGesture(tester.getCenter(handle));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(selected(tester).single.message.id, 'todo-0');
    expect(opened, isEmpty);
    expect(fixture.actions.authorizations, 0);
    await gesture.cancel();
    await tester.pumpAndSettle();
  });

  testWidgets(
    'modifiers, repeats, inactive and covered inputs cannot open cards',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final opened = <String>[];
      await show(tester, open: (message) => opened.add(message.id));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyJ);
      await tester.pumpAndSettle();
      expect(selected(tester).single.message.id, 'todo-0');
      for (final modifier in [
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.altLeft,
        LogicalKeyboardKey.shiftLeft,
      ]) {
        await tester.sendKeyDownEvent(modifier);
        await key(tester, LogicalKeyboardKey.keyJ);
        await key(tester, LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(modifier);
      }
      expect(selected(tester).single.message.id, 'todo-0');
      tester.binding.setTestLifecycleState(AppLifecycleState.inactive);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.enter);
      tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
      unawaited(
        navigator.currentState!.push<void>(
          CupertinoPageRoute(
            builder: (_) => const CupertinoPageScaffold(
              child: CupertinoTextField(autofocus: true),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.enter);
      expect(opened, isEmpty);
      expect(find.byType(CupertinoTextField), findsOneWidget);
    },
  );

  testWidgets(
    'large-text lazy cards reveal both ways without fetching a page',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var loads = 0;
      await show(
        tester,
        scale: 2.8,
        load: ({required accountId, required column, required offset}) async {
          loads++;
          return MessagePage(
            messages: List.generate(100, (index) => _message(index)),
            hasMore: true,
          );
        },
      );
      for (var index = 0; index < 45; index++) {
        await key(tester, LogicalKeyboardKey.keyJ);
      }
      final target = find.byKey(const ValueKey('board-card-todo-44'));
      expect(target, findsOneWidget);
      expect(tester.getRect(target).top, lessThan(1000));
      for (var index = 0; index < 45; index++) {
        await key(tester, LogicalKeyboardKey.keyK);
      }
      expect(selected(tester).single.message.id, 'todo-0');
      expect(loads, 1);
    },
  );

  testWidgets(
    'loading and stale source completions cannot dispatch old cards',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final pending = Completer<MessagePage>();
      var calls = 0;
      final opened = <String>[];
      final fixture = await show(
        tester,
        open: (message) => opened.add(message.id),
        load: ({required accountId, required column, required offset}) {
          calls++;
          return calls == 1
              ? pending.future
              : Future.value(const MessagePage(messages: [], hasMore: false));
        },
      );
      await focusColumn(tester, BoardColumn.todo);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.enter);
      fixture.scope.value = (revision: 1, accountId: null);
      await tester.pumpAndSettle();
      pending.complete(MessagePage(messages: [_message(0)], hasMore: false));
      await tester.pumpAndSettle();
      expect(find.byType(BoardCard), findsNothing);
      expect(opened, isEmpty);
      await key(tester, LogicalKeyboardKey.enter);
      expect(opened, isEmpty);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'failed columns retain redacted feedback and cannot open a card',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final opened = <String>[];
      await show(
        tester,
        open: (message) => opened.add(message.id),
        load: ({required accountId, required column, required offset}) async =>
            throw StateError('/private/SECRET-board.db'),
      );
      await focusColumn(tester, BoardColumn.todo);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.enter);
      expect(opened, isEmpty);
      expect(
        find.textContaining('Could not read the local board'),
        findsOneWidget,
      );
      expect(find.textContaining('SECRET'), findsNothing);
    },
  );

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('$platform keeps mobile pointer opening without desktop keys', (
      tester,
    ) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      debugDefaultTargetPlatformOverride = platform;
      final opened = <String>[];
      await show(
        tester,
        open: (message) => opened.add(message.id),
        openInList: (_, _) => fail('Mobile must use its original callback'),
      );
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyK);
      expect(selected(tester), isEmpty);
      final card = find.byKey(const ValueKey('board-card-todo-0'));
      await tester.ensureVisible(card);
      await tester.tap(card);
      await tester.pumpAndSettle();
      expect(opened, ['todo-0']);
    });
  }

  testWidgets(
    'the real shell board reader keeps the original column and return row',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(650, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var loads = 0;
      final readers = <(String, String?, String)>[];
      await tester.pumpWidget(
        PebbleApp(
          loadAccounts: () async => [readerAccount, _personal],
          loadFolders: (_) async => [],
          loadMessages: ({accountId, folderId, required offset}) async =>
              const MessagePage(messages: [], hasMore: false),
          loadBoard:
              ({required accountId, required column, required offset}) async {
                loads++;
                return MessagePage(
                  messages: [
                    _message(0),
                    _message(
                      1,
                      accountId: 'personal',
                      folder: 'personal-inbox',
                    ),
                  ],
                  hasMore: true,
                );
              },
          loadMessageDetail:
              ({
                required accountId,
                folderId,
                required messageId,
                required privacyMode,
              }) async {
                readers.add((accountId, folderId, messageId));
                return readerDetail(
                  id: messageId,
                  accountId: accountId,
                  folderId: folderId,
                );
              },
        ),
      );
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      await key(tester, LogicalKeyboardKey.enter);
      expect(readers, [('work', 'archive', 'todo-0')]);
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(readers.last, ('personal', 'personal-inbox', 'todo-1'));
      expect(find.byType(MessageDetailPage), findsOneWidget);
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(readers.length, 2);
      await key(tester, LogicalKeyboardKey.escape);
      expect(find.byType(MessageDetailPage), findsNothing);
      expect(selected(tester).single.message.id, 'todo-1');
      expect(loads, 1);
    },
  );
}
