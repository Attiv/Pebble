import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart' show kPressTimeout;
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/board_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;
import 'mailbox_test.dart' as fixture;

MessagePreview _message(int index, {String accountId = 'work'}) =>
    MessagePreview(
      id: 'card-$index',
      accountId: accountId,
      readerFolderId: 'archive',
      subject: 'Subject $index',
      snippet: '',
      fromAddress: 'sender@example.invalid',
      fromName: 'Sender',
      dateSeconds: 1795680000,
      isRead: false,
      isStarred: false,
      hasAttachments: false,
    );

class _ColumnProfile extends FakeWritableProfile {
  List<MessagePreview> messages = [_message(0), _message(1)];
  final reads = <(String?, BoardColumn)>[];
  final reorders = <(BoardReorderSnapshot, List<String>)>[];
  var failRead = false;
  var failSave = false;
  Completer<void>? pendingSave;

  @override
  Future<BoardReorderSnapshot> kanbanReorderSnapshot({
    required BoardColumn column,
    String? accountId,
  }) async {
    reads.add((accountId, column));
    if (failRead) throw StateError('/private/column/SECRET');
    return BoardReorderSnapshot(
      accountId: accountId,
      column: column,
      cards: [
        for (var i = 0; i < messages.length; i++)
          BoardReorderCard(
            messageId: messages[i].id,
            position: i - 20,
            createdAt: -9007199254740991 + i,
            updatedAt: 9007199254740991 - i,
          ),
      ],
    );
  }

  @override
  Future<void> reorderKanbanCards({
    required BoardReorderSnapshot expected,
    required List<String> orderedIds,
  }) async {
    reorders.add((expected, orderedIds));
    if (failSave) throw StateError('/private/column/SECRET');
    await pendingSave?.future;
  }
}

void main() {
  const channel = MethodChannel('pebble/test-board-reorder-editor');
  late _ColumnProfile profile;
  late ProfileMailActions actions;
  late String directory;
  late bool grant;
  late List<String> native;
  late List<int> offsets;
  MessagePage? overridePage;
  Completer<MessagePage>? pendingPage;

  void setUpActions() {
    profile = _ColumnProfile();
    directory = '/fixture';
    grant = true;
    native = [];
    offsets = [];
    overridePage = null;
    pendingPage = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          native.add(call.method);
          return call.method == 'authorizeProfileEditing' ? grant : null;
        });
    actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => directory,
      openProfile: ({required profileDir}) async => profile,
    );
    addTearDown(() {
      actions.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
  }

  Future<MessagePage> load({
    required String? accountId,
    required BoardColumn column,
    required int offset,
  }) async {
    if (column != BoardColumn.todo) {
      return const MessagePage(messages: [], hasMore: false);
    }
    offsets.add(offset);
    if (pendingPage != null) return pendingPage!.future;
    return overridePage ??
        MessagePage(
          messages: profile.messages.skip(offset).take(50).toList(),
          hasMore: offset + 50 < profile.messages.length,
        );
  }

  Widget app({
    String? accountId = 'work',
    String path = '/fixture',
    bool zh = false,
    double scale = 1,
    double keyboard = 0,
    bool reduceMotion = false,
    bool accessibleNavigation = false,
  }) => CupertinoApp(
    locale: Locale(zh ? 'zh' : 'en'),
    supportedLocales: const [Locale('en'), Locale('zh')],
    localizationsDelegates: GlobalCupertinoLocalizations.delegates,
    theme: const CupertinoThemeData(brightness: Brightness.dark),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(scale),
        viewInsets: EdgeInsets.only(bottom: keyboard),
        disableAnimations: reduceMotion,
        accessibleNavigation: accessibleNavigation,
      ),
      child: child!,
    ),
    home: BoardPage(
      accounts: const [fixture.work, fixture.personal],
      accountId: accountId,
      profileDirectory: path,
      actions: actions,
      source: 0,
      load: load,
      onOpenMessage: (_) {},
    ),
  );
  final save = find.byKey(const ValueKey('save-board-reorder'));
  final cancel = find.byKey(const ValueKey('cancel-board-reorder'));
  final retry = find.byKey(const ValueKey('retry-board-reorder'));
  final down = find.byKey(const ValueKey('reorder-card-0-1'));
  Finder editorScroll() => find
      .descendant(
        of: find.byKey(const ValueKey('board-reorder-list')),
        matching: find.byType(Scrollable),
      )
      .first;
  Future<void> reveal(WidgetTester tester, Finder finder) async {
    await tester.scrollUntilVisible(
      finder,
      250,
      scrollable: editorScroll(),
      maxScrolls: 100,
    );
    await tester.pump();
  }

  Future<void> open(WidgetTester tester, {bool confirm = true}) async {
    final card = find.byKey(const ValueKey('board-actions-card-0'));
    await tester.ensureVisible(card);
    await tester.pump();
    await tester.tap(card);
    await tester.pumpAndSettle();
    final action = find.byKey(const ValueKey('board-reorder'));
    await tester.ensureVisible(action);
    await tester.pump();
    await tester.tap(action);
    await tester.pumpAndSettle();
    if (confirm && find.text('Allow changes').evaluate().isNotEmpty) {
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
    }
  }

  Future<void> moveFirst(WidgetTester tester) async {
    await reveal(tester, down);
    await tester.tap(down);
    await tester.pumpAndSettle();
  }

  Finder handle(int index) => find.byKey(ValueKey('drag-reorder-card-$index'));

  Future<TestGesture> startDrag(
    WidgetTester tester,
    int index, {
    double direction = 1,
  }) async {
    await reveal(tester, handle(index));
    final extent = tester
        .getSize(find.byKey(ValueKey('reorder-card-card-$index')))
        .height;
    final drag = await tester.startGesture(tester.getCenter(handle(index)));
    await tester.pump(kPressTimeout);
    await drag.moveBy(Offset(0, 10 * direction));
    await tester.pump();
    for (var step = 0; step < 4; step++) {
      await drag.moveBy(Offset(0, extent / 4 * direction));
      await tester.pump(kPressTimeout);
    }
    return drag;
  }

  testWidgets('column reads require consent and a native editing grant', (
    tester,
  ) async {
    setUpActions();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester, confirm: false);
    expect(profile.reads, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(native, isEmpty);
    grant = false;
    await open(tester);
    expect(profile.reads, isEmpty);
    expect(profile.reorders, isEmpty);
  });

  testWidgets('all 51 unified cards are checked before one atomic reorder', (
    tester,
  ) async {
    setUpActions();
    profile.messages = [
      for (var i = 0; i < 51; i++)
        _message(i, accountId: i.isEven ? 'work' : 'personal'),
    ];
    await tester.pumpWidget(app(accountId: null));
    await tester.pumpAndSettle();
    offsets.clear();
    await open(tester);
    expect(profile.reads.single, (null, BoardColumn.todo));
    expect(offsets, [0, 50]);
    await moveFirst(tester);
    await reveal(tester, save);
    final before = offsets.length;
    await tester.tap(save);
    await tester.pumpAndSettle();
    final (snapshot, order) = profile.reorders.single;
    expect(snapshot.accountId, isNull);
    expect(snapshot.column, BoardColumn.todo);
    expect(snapshot.cards, hasLength(51));
    expect(snapshot.cards.first.position, -20);
    expect(snapshot.cards.first.createdAt, -9007199254740991);
    expect(snapshot.cards.first.updatedAt, 9007199254740991);
    expect(order, ['card-1', 'card-0', for (var i = 2; i < 51; i++) 'card-$i']);
    expect(offsets.length, greaterThan(before));
    expect(profile.boardCalls, isEmpty);
    expect(profile.positionWrites, isEmpty);
    expect(profile.noteWrites, isEmpty);
    expect(find.text('Board updated.'), findsOneWidget);
  });

  for (final kind in [
    'partial',
    'empty-progress',
    'phantom-more',
    'extra',
    'duplicate',
    'order',
    'foreign',
    'unknown',
  ]) {
    testWidgets('$kind previews never enable a partial-column write', (
      tester,
    ) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      overridePage = switch (kind) {
        'partial' => MessagePage(messages: [_message(0)], hasMore: false),
        'empty-progress' => const MessagePage(messages: [], hasMore: true),
        'phantom-more' => MessagePage(
          messages: [_message(0), _message(1)],
          hasMore: true,
        ),
        'extra' => MessagePage(
          messages: [_message(0), _message(1), _message(2)],
          hasMore: false,
        ),
        'duplicate' => MessagePage(
          messages: [_message(0), _message(0)],
          hasMore: false,
        ),
        'order' => MessagePage(
          messages: [_message(1), _message(0)],
          hasMore: false,
        ),
        'foreign' => MessagePage(
          messages: [
            _message(0, accountId: 'personal'),
            _message(1),
          ],
          hasMore: false,
        ),
        _ => MessagePage(
          messages: [
            _message(0, accountId: 'missing'),
            _message(1),
          ],
          hasMore: false,
        ),
      };
      await open(tester);
      expect(
        find.text('Could not load the complete column. Please retry.'),
        findsOneWidget,
      );
      expect(save, findsNothing);
      expect(down, findsNothing);
      expect(profile.reorders, isEmpty);
    });
  }

  testWidgets(
    'redacted load errors retry, and closed retry callbacks do nothing',
    (tester) async {
      setUpActions();
      profile.failRead = true;
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      expect(find.textContaining('SECRET'), findsNothing);
      final callback = tester.widget<CupertinoButton>(retry).onPressed!;
      profile.failRead = false;
      await tester.tap(retry);
      await tester.pumpAndSettle();
      await reveal(tester, cancel);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      callback();
      await tester.pumpAndSettle();
      expect(profile.reads, hasLength(2));
      expect(profile.reorders, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('unchanged and discarded orders never write', (tester) async {
    setUpActions();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester);
    await reveal(tester, save);
    expect(tester.widget<CupertinoButton>(save).onPressed, isNull);
    await tester.drag(
      find.byKey(const ValueKey('board-reorder-list')),
      const Offset(0, 800),
    );
    await tester.pumpAndSettle();
    await reveal(tester, down);
    final staleMove = tester.widget<CupertinoButton>(down).onPressed!;
    await moveFirst(tester);
    await reveal(tester, cancel);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Keep editing'));
    await tester.pumpAndSettle();
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    staleMove();
    await tester.pumpAndSettle();
    expect(profile.reorders, isEmpty);
    expect(find.text('Board updated.'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final count in [0, 1]) {
    testWidgets('$count current cards keep saving disabled', (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      profile.messages = [for (var i = 0; i < count; i++) _message(i)];
      await open(tester);
      await reveal(tester, save);
      expect(tester.widget<CupertinoButton>(save).onPressed, isNull);
      expect(profile.reorders, isEmpty);
    });
  }

  testWidgets(
    'save failures keep the complete order for retry and block duplicate saves',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      await moveFirst(tester);
      await reveal(tester, save);
      profile.failSave = true;
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(find.textContaining('Changes are kept.'), findsOneWidget);
      expect(find.textContaining('SECRET'), findsNothing);
      profile.failSave = false;
      profile.pendingSave = Completer<void>();
      final callback = tester.widget<CupertinoButton>(save).onPressed!;
      callback();
      callback();
      await tester.pumpAndSettle();
      expect(profile.reorders, hasLength(2));
      expect(profile.reorders.last.$2, ['card-1', 'card-0']);
      profile.pendingSave!.complete();
      await tester.pumpAndSettle();
      callback();
      await tester.pumpAndSettle();
      expect(profile.reorders, hasLength(2));
    },
  );

  for (final change in ['account', 'profile']) {
    testWidgets('$change changes discard late complete-column previews', (
      tester,
    ) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      pendingPage = Completer<MessagePage>();
      await open(tester);
      await tester.pumpWidget(
        app(
          accountId: change == 'account' ? 'personal' : 'work',
          path: change == 'profile' ? '/different' : '/fixture',
        ),
      );
      await tester.pumpAndSettle();
      pendingPage!.complete(
        MessagePage(messages: profile.messages, hasMore: false),
      );
      await tester.pumpAndSettle();
      expect(save, findsNothing);
      expect(down, findsNothing);
      expect(profile.reorders, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'revoking during save retains the writer and rejects the completion',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      await moveFirst(tester);
      await reveal(tester, save);
      profile.pendingSave = Completer<void>();
      await tester.tap(save);
      await tester.pumpAndSettle();
      actions.close();
      await tester.pumpAndSettle();
      expect(profile.disposals, 0);
      expect(native, isNot(contains('releaseProfileEditing')));
      expect(profile.reorders, hasLength(1));
      profile.pendingSave!.complete();
      await tester.pumpAndSettle();
      expect(profile.disposals, 1);
      expect(native, contains('releaseProfileEditing'));
      expect(find.text('Board updated.'), findsNothing);
      expect(save, findsNothing);
    },
  );

  for (final index in [0, 1]) {
    testWidgets('dragging card $index saves one complete column on request', (
      tester,
    ) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      await reveal(tester, handle(index));
      final size = tester.getSize(handle(index));
      expect(size.width, greaterThanOrEqualTo(44));
      expect(size.height, greaterThanOrEqualTo(44));
      final drag = await startDrag(
        tester,
        index,
        direction: index == 0 ? 1 : -1,
      );
      await drag.up();
      await tester.pumpAndSettle();
      expect(profile.reorders, isEmpty);
      await reveal(tester, save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      final (snapshot, order) = profile.reorders.single;
      expect(order, ['card-1', 'card-0']);
      expect(snapshot.accountId, 'work');
      expect(snapshot.column, BoardColumn.todo);
      expect(snapshot.cards.map((card) => card.messageId), [
        'card-0',
        'card-1',
      ]);
      expect(snapshot.cards.first.position, -20);
      expect(snapshot.cards.first.createdAt, -9007199254740991);
      expect(snapshot.cards.first.updatedAt, 9007199254740991);
      expect(profile.boardCalls, isEmpty);
      expect(profile.positionWrites, isEmpty);
      expect(profile.noteWrites, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('cancelling a pointer drag leaves the saved order unchanged', (
    tester,
  ) async {
    setUpActions();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester);
    final drag = await startDrag(tester, 0);
    await drag.cancel();
    await tester.pumpAndSettle();
    await reveal(tester, save);
    expect(tester.widget<CupertinoButton>(save).onPressed, isNull);
    expect(profile.reorders, isEmpty);
    await tester.drag(
      find.byKey(const ValueKey('board-reorder-list')),
      const Offset(0, 800),
    );
    await tester.pumpAndSettle();
    await moveFirst(tester);
    await reveal(tester, save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(profile.reorders.single.$2, ['card-1', 'card-0']);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'drag auto-scroll keeps all 51 unified cards in one atomic save',
    (tester) async {
      setUpActions();
      profile.messages = [
        for (var i = 0; i < 51; i++)
          _message(i, accountId: i.isEven ? 'work' : 'personal'),
      ];
      await tester.pumpWidget(app(accountId: null));
      await tester.pumpAndSettle();
      await open(tester);
      final scroll = tester.state<ScrollableState>(editorScroll());
      final before = scroll.position.pixels;
      final drag = await startDrag(tester, 0);
      final rect = tester.getRect(
        find.byKey(const ValueKey('board-reorder-list')),
      );
      await drag.moveTo(Offset(rect.center.dx, rect.bottom - 8));
      for (var frame = 0; frame < 12; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(scroll.position.pixels, greaterThan(before));
      await drag.up();
      await tester.pumpAndSettle();
      expect(profile.reorders, isEmpty);
      await reveal(tester, save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      final (snapshot, order) = profile.reorders.single;
      expect(snapshot.accountId, isNull);
      expect(snapshot.cards, hasLength(51));
      expect(order, hasLength(51));
      expect(
        order.toSet(),
        profile.messages.map((message) => message.id).toSet(),
      );
      expect(order.first, isNot('card-0'));
      expect(profile.boardCalls, isEmpty);
      expect(profile.positionWrites, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  for (final accessibility in ['reduced motion', 'accessible navigation']) {
    testWidgets('$accessibility retains instant up/down sorting', (
      tester,
    ) async {
      setUpActions();
      await tester.pumpWidget(
        app(
          reduceMotion: accessibility == 'reduced motion',
          accessibleNavigation: accessibility == 'accessible navigation',
        ),
      );
      await tester.pumpAndSettle();
      await open(tester);
      expect(find.byType(ReorderableDragStartListener), findsNothing);
      await moveFirst(tester);
      await reveal(tester, save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(profile.reorders.single.$2, ['card-1', 'card-0']);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a changed accessibility preference cancels an active drag', (
    tester,
  ) async {
    setUpActions();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester);
    final drag = await startDrag(tester, 0);
    await tester.pumpWidget(app(reduceMotion: true));
    await tester.pump();
    await drag.up();
    await tester.pumpAndSettle();
    expect(find.byType(ReorderableDragStartListener), findsNothing);
    await reveal(tester, save);
    expect(tester.widget<CupertinoButton>(save).onPressed, isNull);
    expect(profile.reorders, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'competing moves and discard dialogs invalidate old drag callbacks',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      final beforeMove = tester
          .widget<SliverReorderableList>(find.byType(SliverReorderableList))
          .onReorderItem!;
      await moveFirst(tester);
      beforeMove(0, 1);
      await tester.pumpAndSettle();
      final beforeDialog = tester
          .widget<SliverReorderableList>(find.byType(SliverReorderableList))
          .onReorderItem!;
      await reveal(tester, cancel);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep editing'));
      await tester.pumpAndSettle();
      beforeDialog(0, 1);
      await tester.pumpAndSettle();
      await reveal(tester, save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      beforeDialog(0, 1);
      expect(profile.reorders.single.$2, ['card-1', 'card-0']);
      expect(tester.takeException(), isNull);
    },
  );

  for (final change in ['account', 'profile', 'revocation']) {
    testWidgets('$change invalidation cancels an active drag without writing', (
      tester,
    ) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      final callback = tester
          .widget<SliverReorderableList>(find.byType(SliverReorderableList))
          .onReorderItem!;
      final drag = await startDrag(tester, 0);
      if (change == 'revocation') {
        actions.close();
      } else {
        await tester.pumpWidget(
          app(
            accountId: change == 'account' ? 'personal' : 'work',
            path: change == 'profile' ? '/different' : '/fixture',
          ),
        );
      }
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();
      callback(0, 1);
      expect(save, findsNothing);
      expect(find.byType(ReorderableDragStartListener), findsNothing);
      expect(profile.reorders, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('saving cancels an active drag and blocks its late completion', (
    tester,
  ) async {
    setUpActions();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester);
    await moveFirst(tester);
    final lateReorder = tester
        .widget<SliverReorderableList>(find.byType(SliverReorderableList))
        .onReorderItem!;
    await reveal(tester, save);
    final saveCallback = tester.widget<CupertinoButton>(save).onPressed!;
    profile.pendingSave = Completer<void>();
    final drag = await startDrag(tester, 1);
    saveCallback();
    saveCallback();
    await tester.pump();
    lateReorder(0, 1);
    await drag.up();
    await tester.pumpAndSettle();
    expect(profile.reorders.single.$2, ['card-1', 'card-0']);
    profile.pendingSave!.complete();
    await tester.pumpAndSettle();
    expect(profile.reorders, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Chinese dark large text keeps reorder controls reachable', (
    tester,
  ) async {
    setUpActions();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await actions.authorize(expectedDirectory: directory);
    await tester.pumpWidget(app(zh: true, scale: 3.2, keyboard: 250));
    await tester.pumpAndSettle();
    await open(tester);
    await moveFirst(tester);
    await reveal(tester, save);
    expect(save.hitTestable(), findsOneWidget);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(profile.reorders.single.$2, ['card-1', 'card-0']);
    expect(tester.takeException(), isNull);
  });
}
