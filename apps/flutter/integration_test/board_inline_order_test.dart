import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/board_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

const _account = AccountSummary(
  id: 'work',
  email: 'work@example.invalid',
  displayName: 'Work',
  provider: 'imap',
);

MessagePreview _card(int i) => MessagePreview(
  id: 'native-$i',
  accountId: 'work',
  readerFolderId: 'archive',
  subject: 'Native card $i',
  snippet: '',
  fromAddress: 'sender@example.invalid',
  fromName: 'Sender',
  dateSeconds: 1795680000,
  isRead: true,
  isStarred: false,
  hasAttachments: false,
);

class _NativeActions extends ProfileMailActions {
  _NativeActions({int count = 2})
    : messages = [for (var i = 0; i < count; i++) _card(i)];

  final List<MessagePreview> messages;
  BoardReorderSnapshot? original;
  final saves = <List<String>>[];

  @override
  bool get authorized => true;

  @override
  Future<bool> authorize({String? expectedDirectory}) async => true;

  @override
  Future<BoardReorderSnapshot> getBoardReorderSnapshot({
    required String profileDirectory,
    required String? accountId,
    required BoardColumn column,
  }) async => original = BoardReorderSnapshot(
    accountId: accountId,
    column: column,
    cards: [
      for (var i = 0; i < messages.length; i++)
        BoardReorderCard(
          messageId: messages[i].id,
          position: i,
          createdAt: 1,
          updatedAt: 1,
        ),
    ],
  );

  @override
  Future<void> reorderBoardCards({
    required String profileDirectory,
    required BoardReorderSnapshot expected,
    required List<String> orderedIds,
    bool Function()? isCurrent,
  }) async {
    if (isCurrent?.call() != true || !identical(expected, original)) {
      throw StateError('The synthetic board scope changed');
    }
    saves.add(orderedIds);
    final byId = {for (final m in messages) m.id: m};
    messages.replaceRange(
      0,
      messages.length,
      orderedIds.map((id) => byId[id]!),
    );
  }

  Future<MessagePage> load({
    required String? accountId,
    required BoardColumn column,
    required int offset,
  }) async => MessagePage(
    messages: column == BoardColumn.todo
        ? messages.skip(offset).take(50).toList()
        : [],
    hasMore: column == BoardColumn.todo && offset + 50 < messages.length,
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'native inline drops preserve the exact snapshot in both directions',
    (tester) async {
      final actions = _NativeActions();
      await tester.pumpWidget(
        CupertinoApp(
          theme: const CupertinoThemeData(primaryColor: Color(0xffd4714e)),
          home: BoardPage(
            accounts: const [_account],
            accountId: 'work',
            profileDirectory: '/synthetic-only',
            source: 0,
            actions: actions,
            load: actions.load,
            onOpenMessage: (_) => fail('Dragging must not open mail'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final after in [true, false]) {
        final handle = find.byKey(const ValueKey('board-drag-native-0'));
        final target = find.byKey(
          const ValueKey('board-order-target-native-1'),
        );
        await tester.ensureVisible(handle);
        await tester.pumpAndSettle();
        final start = tester.getCenter(handle);
        final box = tester.getRect(target);
        final end = box.topCenter + Offset(0, box.height * (after ? .8 : .2));
        final gesture = await tester.startGesture(start);
        await tester.pump(const Duration(milliseconds: 700));
        expect(find.text('Native card 0'), findsNWidgets(2));
        for (var step = 1; step <= 10; step++) {
          await gesture.moveTo(Offset.lerp(start, end, step / 10)!);
          await tester.pump(const Duration(milliseconds: 30));
        }
        await gesture.up();
        await tester.pumpAndSettle();
        expect(actions.saves, hasLength(after ? 1 : 2));
        expect(
          actions.saves.last,
          after ? ['native-1', 'native-0'] : ['native-0', 'native-1'],
        );
        expect(find.text('Board updated.'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(const CupertinoApp(home: SizedBox()));
      await tester.pumpAndSettle();
      actions.dispose();
    },
  );

  testWidgets('native edge scroll drops onto the current visible card', (
    tester,
  ) async {
    final actions = _NativeActions(count: 51);
    await tester.pumpWidget(
      CupertinoApp(
        theme: const CupertinoThemeData(primaryColor: Color(0xffd4714e)),
        home: BoardPage(
          accounts: const [_account],
          accountId: 'work',
          profileDirectory: '/synthetic-only',
          source: 0,
          actions: actions,
          load: actions.load,
          onOpenMessage: (_) => fail('Dragging must not open mail'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final lane = find.byKey(const ValueKey('board-lane-todo'));
    final position = tester
        .state<ScrollableState>(
          find.descendant(of: lane, matching: find.byType(Scrollable)),
        )
        .position;
    final bounds = tester.getRect(lane);
    final pointer = Offset(bounds.center.dx, bounds.bottom - 12);
    final handle = find.byKey(const ValueKey('board-drag-native-0'));
    await tester.ensureVisible(handle);
    await tester.pumpAndSettle();
    final gesture = await tester.startGesture(tester.getCenter(handle));
    await tester.pump(const Duration(milliseconds: 700));
    await gesture.moveTo(pointer);
    await tester.pump();
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(position.pixels, greaterThan(bounds.height));
    expect(actions.saves, isEmpty);

    final targets = find.byWidgetPredicate(
      (widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith(
            'board-order-target-native-',
          ),
    );
    final target = tester
        .widgetList<DecoratedBox>(targets)
        .singleWhere(
          (box) => tester.getRect(find.byKey(box.key!)).contains(pointer),
        );
    final rect = tester.getRect(find.byKey(target.key!));
    final targetId = (target.key! as ValueKey<String>).value.replaceFirst(
      'board-order-target-',
      '',
    );
    final expected = [for (var i = 1; i < 51; i++) 'native-$i'];
    expected.insert(
      expected.indexOf(targetId) + (pointer.dy >= rect.center.dy ? 1 : 0),
      'native-0',
    );
    await gesture.up();
    await tester.pumpAndSettle();
    expect(actions.saves.single, expected);
    expect(actions.messages.last.id, 'native-50');
    expect(find.text('Board updated.'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const CupertinoApp(home: SizedBox()));
    await tester.pumpAndSettle();
    actions.dispose();
  });
}
