import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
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
      snippet: 'Local board card',
      fromAddress: 'sender@example.invalid',
      fromName: 'Sender',
      dateSeconds: 1795680000,
      isRead: false,
      isStarred: false,
      hasAttachments: false,
    );

class _InlineProfile extends FakeWritableProfile {
  List<MessagePreview> messages = [_message(0), _message(1)];
  final reads = <BoardReorderSnapshot>[];
  final reorders = <(BoardReorderSnapshot, List<String>)>[];
  List<String>? snapshotIds;
  Completer<void>? pendingRead;
  Completer<void>? pendingSave;
  var failSave = false;

  @override
  Future<BoardReorderSnapshot> kanbanReorderSnapshot({
    required BoardColumn column,
    String? accountId,
  }) async {
    final ids = snapshotIds ?? messages.map((m) => m.id).toList();
    final snapshot = BoardReorderSnapshot(
      accountId: accountId,
      column: column,
      cards: [
        for (var i = 0; i < ids.length; i++)
          BoardReorderCard(
            messageId: ids[i],
            position: i - 20,
            createdAt: -9007199254740991 + i,
            updatedAt: 9007199254740991 - i,
          ),
      ],
    );
    reads.add(snapshot);
    await pendingRead?.future;
    return snapshot;
  }

  @override
  Future<void> reorderKanbanCards({
    required BoardReorderSnapshot expected,
    required List<String> orderedIds,
  }) async {
    reorders.add((expected, orderedIds));
    if (failSave) throw StateError('/private/inline/SECRET');
    await pendingSave?.future;
    final byId = {for (final m in messages) m.id: m};
    messages = [for (final id in orderedIds) byId[id]!];
  }
}

void main() {
  const channel = MethodChannel('pebble/test-board-inline-order');
  late _InlineProfile profile;
  late ProfileMailActions actions;
  late List<String> native;
  var grant = true;
  var opens = 0;

  void setup() {
    profile = _InlineProfile();
    native = [];
    grant = true;
    opens = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          native.add(call.method);
          return call.method == 'authorizeProfileEditing' ? grant : null;
        });
    actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => '/fixture',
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
  }) async => MessagePage(
    messages: column == BoardColumn.todo
        ? profile.messages.skip(offset).take(50).toList()
        : [],
    hasMore:
        column == BoardColumn.todo && offset + 50 < profile.messages.length,
  );

  Widget app({
    String? accountId = 'work',
    String path = '/fixture',
    int source = 0,
  }) => CupertinoApp(
    theme: const CupertinoThemeData(primaryColor: Color(0xffd4714e)),
    home: BoardPage(
      accounts: const [fixture.work, fixture.personal],
      accountId: accountId,
      profileDirectory: path,
      source: source,
      actions: actions,
      load: load,
      onOpenMessage: (_) => opens++,
    ),
  );

  void viewport(WidgetTester tester, double width, {double height = 1100}) {
    tester.view.physicalSize = Size(width, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Future<TestGesture> begin(WidgetTester tester, int from) async {
    final handle = find.byKey(ValueKey('board-drag-card-$from'));
    await tester.ensureVisible(handle);
    final gesture = await tester.startGesture(tester.getCenter(handle));
    await tester.pump(const Duration(milliseconds: 600));
    return gesture;
  }

  Future<void> drop(
    WidgetTester tester, {
    int from = 0,
    int onto = 1,
    bool after = true,
  }) async {
    final gesture = await begin(tester, from);
    final rect = tester.getRect(
      find.byKey(ValueKey('board-order-target-card-$onto')),
    );
    await gesture.moveTo(
      rect.topCenter + Offset(0, rect.height * (after ? .75 : .25)),
    );
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
  }

  void onlyReorders() {
    expect(profile.boardCalls, isEmpty);
    expect(profile.conditionalBoardMoves, isEmpty);
    expect(profile.positionWrites, isEmpty);
    expect(profile.noteWrites, isEmpty);
    expect(profile.calls, isEmpty);
    expect(opens, 0);
  }

  for (final width in [390.0, 1100.0]) {
    for (final after in [false, true]) {
      testWidgets('$width-point board inserts ${after ? 'after' : 'before'}', (
        tester,
      ) async {
        setup();
        viewport(tester, width);
        await tester.pumpWidget(app());
        await tester.pumpAndSettle();
        await drop(
          tester,
          from: after ? 0 : 1,
          onto: after ? 1 : 0,
          after: after,
        );
        expect(profile.reads, isEmpty);
        await tester.tap(find.text('Allow changes'));
        await tester.pumpAndSettle();
        final (expected, order) = profile.reorders.single;
        expect(expected.accountId, 'work');
        expect(expected.column, BoardColumn.todo);
        expect(expected.cards, profile.reads.single.cards);
        expect(order, ['card-1', 'card-0']);
        expect(profile.messages.first.id, 'card-1');
        expect(find.text('Board updated.'), findsOneWidget);
        onlyReorders();
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets(
    'unified paginated lane submits every ID without loading previews',
    (tester) async {
      setup();
      viewport(tester, 390);
      profile.messages = [
        for (var i = 0; i < 51; i++)
          _message(i, accountId: i.isEven ? 'work' : 'personal'),
      ];
      await actions.authorize(expectedDirectory: '/fixture');
      await tester.pumpWidget(app(accountId: null));
      await tester.pumpAndSettle();
      await drop(tester);
      final (expected, order) = profile.reorders.single;
      expect(expected.accountId, isNull);
      expect(expected.cards, hasLength(51));
      expect(order, [
        'card-1',
        'card-0',
        for (var i = 2; i < 51; i++) 'card-$i',
      ]);
      expect(expected.cards.first.position, -20);
      expect(expected.cards.last.updatedAt, 9007199254740941);
      onlyReorders();
    },
  );

  testWidgets(
    'inline drag scrolls at both lane edges and stops when released',
    (tester) async {
      setup();
      viewport(tester, 390, height: 720);
      profile.messages = [for (var i = 0; i < 51; i++) _message(i)];
      await actions.authorize(expectedDirectory: '/fixture');
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();

      final lane = find.byKey(const ValueKey('board-lane-todo'));
      final scrollable = find.descendant(
        of: lane,
        matching: find.byType(Scrollable),
      );
      final position = tester.state<ScrollableState>(scrollable).position;
      final gesture = await begin(tester, 0);
      final bounds = tester.getRect(lane);

      await gesture.moveTo(Offset(bounds.center.dx, bounds.bottom - 4));
      await tester.pump();
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(position.pixels, greaterThan(bounds.height));

      await gesture.moveTo(Offset(bounds.center.dx, bounds.top + 4));
      await tester.pump();
      final lower = position.pixels;
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(position.pixels, lessThan(lower));

      await gesture.cancel();
      await tester.pumpAndSettle();
      final released = position.pixels;
      await tester.pump(const Duration(milliseconds: 200));
      expect(position.pixels, released);
      expect(profile.reorders, isEmpty);
      onlyReorders();
      expect(tester.takeException(), isNull);
    },
  );

  for (final width in [390.0, 1100.0]) {
    testWidgets(
      '$width-point edge drop uses the card now beneath the pointer',
      (tester) async {
        setup();
        viewport(tester, width, height: 720);
        profile.messages = [
          for (var i = 0; i < 51; i++)
            _message(i, accountId: i.isEven ? 'work' : 'personal'),
        ];
        await actions.authorize(expectedDirectory: '/fixture');
        await tester.pumpWidget(app(accountId: null));
        await tester.pumpAndSettle();
        final lane = find.byKey(const ValueKey('board-lane-todo'));
        final bounds = tester.getRect(lane);
        final pointer = Offset(bounds.center.dx, bounds.bottom - 12);
        final gesture = await begin(tester, 0);
        await gesture.moveTo(pointer);
        await tester.pump();
        for (var i = 0; i < 60; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        final targets = find.byWidgetPredicate(
          (widget) =>
              widget.key is ValueKey<String> &&
              (widget.key! as ValueKey<String>).value.startsWith(
                'board-order-target-card-',
              ),
        );
        final target = tester.widgetList<DecoratedBox>(targets).singleWhere((
          box,
        ) {
          return tester.getRect(find.byKey(box.key!)).contains(pointer);
        });
        final targetId = (target.key! as ValueKey<String>).value.replaceFirst(
          'board-order-target-',
          '',
        );
        final rect = tester.getRect(find.byKey(target.key!));
        final after = pointer.dy >= rect.center.dy;
        final original = profile.messages.map((m) => m.id).toList();
        final expected = original.where((id) => id != 'card-0').toList();
        expected.insert(expected.indexOf(targetId) + (after ? 1 : 0), 'card-0');
        expect(original.indexOf(targetId), greaterThan(3));
        expect(profile.reads, isEmpty);
        await gesture.up();
        await tester.pumpAndSettle();
        expect(profile.reorders.single.$1.cards, hasLength(51));
        expect(profile.reorders.single.$2, expected);
        expect(profile.messages.last.id, 'card-50');
        expect(find.text('Board updated.'), findsOneWidget);
        onlyReorders();
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final exit in ['center', 'outside']) {
    testWidgets('moving into $exit stops edge scrolling without a write', (
      tester,
    ) async {
      setup();
      viewport(tester, 390, height: 720);
      profile.messages = [for (var i = 0; i < 51; i++) _message(i)];
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      final lane = find.byKey(const ValueKey('board-lane-todo'));
      final scrollable = find.descendant(
        of: lane,
        matching: find.byType(Scrollable),
      );
      final position = tester.state<ScrollableState>(scrollable).position;
      final bounds = tester.getRect(lane);
      final gesture = await begin(tester, 0);
      await gesture.moveTo(Offset(bounds.center.dx, bounds.bottom - 4));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(position.pixels, greaterThan(0));
      await gesture.moveTo(
        exit == 'center'
            ? bounds.center
            : Offset(bounds.right + 20, bounds.bottom - 4),
      );
      await tester.pumpAndSettle();
      final stopped = position.pixels;
      await tester.pump(const Duration(milliseconds: 300));
      expect(position.pixels, stopped);
      await gesture.cancel();
      await tester.pumpAndSettle();
      expect(native, isEmpty);
      expect(profile.reads, isEmpty);
      onlyReorders();
    });
  }

  for (final change in [
    'source',
    'account',
    'profile',
    'dispose',
    'accessibility',
  ]) {
    testWidgets('$change invalidates an edge-scrolling drag', (tester) async {
      setup();
      viewport(tester, 390, height: 720);
      profile.messages = [for (var i = 0; i < 51; i++) _message(i)];
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      final bounds = tester.getRect(
        find.byKey(const ValueKey('board-lane-todo')),
      );
      final gesture = await begin(tester, 0);
      await gesture.moveTo(Offset(bounds.center.dx, bounds.bottom - 4));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      if (change == 'accessibility') {
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        await tester.pump();
      } else {
        await tester.pumpWidget(
          change == 'dispose'
              ? const CupertinoApp(home: SizedBox())
              : app(
                  accountId: change == 'account' ? 'personal' : 'work',
                  path: change == 'profile' ? '/other' : '/fixture',
                  source: change == 'source' ? 1 : 0,
                ),
        );
      }
      await gesture.up();
      await tester.pumpAndSettle();
      expect(native, isEmpty);
      expect(profile.reads, isEmpty);
      expect(profile.reorders, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('consent cancellation and native denial never load a snapshot', (
    tester,
  ) async {
    setup();
    viewport(tester, 390);
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await drop(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(native, isEmpty);
    grant = false;
    await drop(tester);
    await tester.tap(find.text('Allow changes'));
    await tester.pumpAndSettle();
    expect(profile.reads, isEmpty);
    expect(profile.reorders, isEmpty);
    onlyReorders();
  });

  for (final invalid in ['partial', 'duplicate', 'stale', 'extra', 'empty']) {
    testWidgets('$invalid snapshot cannot renumber a column', (tester) async {
      setup();
      viewport(tester, 390);
      profile.snapshotIds = switch (invalid) {
        'partial' => ['card-0'],
        'duplicate' => ['card-0', 'card-0'],
        'stale' => ['card-1', 'card-0'],
        'extra' => ['card-0', 'card-1', 'unseen'],
        _ => ['', 'card-1'],
      };
      await actions.authorize(expectedDirectory: '/fixture');
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await drop(tester);
      expect(profile.reorders, isEmpty);
      expect(find.textContaining('Could not update the board'), findsOneWidget);
      onlyReorders();
    });
  }

  for (final scope in ['account', 'profile', 'source', 'dispose']) {
    testWidgets('$scope change during snapshot loading rejects the drop', (
      tester,
    ) async {
      setup();
      viewport(tester, 390);
      await actions.authorize(expectedDirectory: '/fixture');
      profile.pendingRead = Completer<void>();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await drop(tester);
      await tester.pumpWidget(
        scope == 'dispose'
            ? const CupertinoApp(home: SizedBox())
            : app(
                accountId: scope == 'account' ? 'personal' : 'work',
                path: scope == 'profile' ? '/different' : '/fixture',
                source: scope == 'source' ? 1 : 0,
              ),
      );
      await tester.pumpAndSettle();
      profile.pendingRead!.complete();
      await tester.pumpAndSettle();
      expect(profile.reorders, isEmpty);
      expect(find.text('Board updated.'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('failed save is redacted and preserves cards for a fresh retry', (
    tester,
  ) async {
    setup();
    viewport(tester, 390);
    await actions.authorize(expectedDirectory: '/fixture');
    profile.failSave = true;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await drop(tester);
    expect(profile.messages.first.id, 'card-0');
    expect(find.textContaining('SECRET'), findsNothing);
    profile.failSave = false;
    await drop(tester);
    expect(profile.reads, hasLength(2));
    expect(profile.messages.first.id, 'card-1');
    expect(find.text('Board updated.'), findsOneWidget);
    onlyReorders();
  });

  testWidgets('same-card and cancelled drags never authorize or write', (
    tester,
  ) async {
    setup();
    viewport(tester, 390);
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await drop(tester, onto: 0);
    final gesture = await begin(tester, 0);
    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(native, isEmpty);
    expect(profile.reads, isEmpty);
    expect(profile.reorders, isEmpty);
  });

  testWidgets('a drop at the existing insertion point never writes', (
    tester,
  ) async {
    setup();
    viewport(tester, 390);
    await actions.authorize(expectedDirectory: '/fixture');
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await drop(tester, after: false);
    expect(profile.reads, hasLength(1));
    expect(profile.reorders, isEmpty);
    expect(profile.messages.first.id, 'card-0');
    onlyReorders();
  });

  for (final change in ['refresh', 'accessibility']) {
    testWidgets('$change before release cancels the inline target', (
      tester,
    ) async {
      setup();
      viewport(tester, 390);
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      final gesture = await begin(tester, 0);
      final rect = tester.getRect(
        find.byKey(const ValueKey('board-order-target-card-1')),
      );
      await gesture.moveTo(rect.bottomCenter - const Offset(0, 20));
      await tester.pump();
      if (change == 'refresh') {
        await tester.pumpWidget(app(source: 1));
      } else {
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
      }
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(native, isEmpty);
      expect(profile.reorders, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('revocation retains a pending writer and suppresses success', (
    tester,
  ) async {
    setup();
    viewport(tester, 390);
    await actions.authorize(expectedDirectory: '/fixture');
    profile.pendingSave = Completer<void>();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await drop(tester);
    expect(profile.reorders, hasLength(1));
    expect(find.byKey(const ValueKey('board-drag-card-0')), findsNothing);
    actions.close();
    expect(profile.disposals, 0);
    expect(native, isNot(contains('releaseProfileEditing')));
    profile.pendingSave!.complete();
    await tester.pumpAndSettle();
    expect(profile.disposals, 1);
    expect(native, contains('releaseProfileEditing'));
    expect(find.text('Board updated.'), findsNothing);
    expect(profile.reorders, hasLength(1));
    onlyReorders();
  });
}
