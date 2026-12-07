import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

const _first = BoardReorderCard(
  messageId: 'a',
  position: -2147483648,
  createdAt: -9007199254740991,
  updatedAt: 9007199254740991,
);
const _second = BoardReorderCard(
  messageId: 'b',
  position: 2147483647,
  createdAt: 11,
  updatedAt: 13,
);
const _expected = BoardReorderSnapshot(
  accountId: 'work',
  column: BoardColumn.todo,
  cards: [_first, _second],
);
const _loadError =
    'The board order could not be loaded. Refresh the board and retry.';
const _saveError =
    'The board order could not be saved. Reload the complete column and retry.';

class _ReorderProfile extends FakeWritableProfile {
  final reads = <(String?, BoardColumn)>[];
  final reorders = <(BoardReorderSnapshot, List<String>)>[];
  BoardReorderSnapshot? response;
  Completer<BoardReorderSnapshot>? pendingRead;
  Completer<void>? pendingReorder;
  var failRead = false;
  var failReorder = false;

  @override
  Future<BoardReorderSnapshot> kanbanReorderSnapshot({
    required BoardColumn column,
    String? accountId,
  }) async {
    reads.add((accountId, column));
    if (failRead) throw StateError('/private/reorder/SECRET');
    return pendingRead == null
        ? response ??
              BoardReorderSnapshot(
                accountId: accountId,
                column: column,
                cards: [_first, _second],
              )
        : await pendingRead!.future;
  }

  @override
  Future<void> reorderKanbanCards({
    required BoardReorderSnapshot expected,
    required List<String> orderedIds,
  }) async {
    reorders.add((expected, orderedIds));
    if (failReorder) throw StateError('/private/reorder/SECRET');
    await pendingReorder?.future;
  }
}

void main() {
  const channel = MethodChannel('pebble/test-board-reorder');
  late _ReorderProfile profile;
  late ProfileMailActions actions;
  late String directory;
  late bool grant;
  late List<String> native;
  Completer<String>? directoryCheck;
  final redactedLoad = isA<StateError>().having(
    (error) => error.message,
    'message',
    _loadError,
  );
  final redactedSave = isA<StateError>().having(
    (error) => error.message,
    'message',
    _saveError,
  );

  void setUpActions() {
    profile = _ReorderProfile();
    directory = '/fixture';
    directoryCheck = null;
    grant = true;
    native = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          native.add(call.method);
          return call.method == 'authorizeProfileEditing' ? grant : null;
        });
    actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () => directoryCheck?.future ?? Future.value(directory),
      openProfile: ({required profileDir}) async => profile,
    );
    addTearDown(() {
      actions.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
  }

  Future<BoardReorderSnapshot> load({
    String? accountId = 'work',
    BoardColumn column = BoardColumn.todo,
  }) => actions.getBoardReorderSnapshot(
    profileDirectory: '/fixture',
    accountId: accountId,
    column: column,
  );
  Future<void> save({
    BoardReorderSnapshot expected = _expected,
    List<String> order = const ['b', 'a'],
    bool Function()? isCurrent,
  }) => actions.reorderBoardCards(
    profileDirectory: '/fixture',
    expected: expected,
    orderedIds: order,
    isCurrent: isCurrent,
  );

  testWidgets(
    'reorder rechecks selection after asynchronous directory validation',
    (tester) async {
      setUpActions();
      await actions.authorize(expectedDirectory: directory);
      var current = true;
      directoryCheck = Completer<String>();
      final result = expectLater(
        save(isCurrent: () => current),
        throwsA(redactedSave),
      );
      await tester.pump();
      current = false;
      directoryCheck!.complete(directory);
      await result;
      expect(profile.reorders, isEmpty);
    },
  );

  testWidgets(
    'snapshot and reorder require editing authorization and a grant',
    (tester) async {
      setUpActions();
      await expectLater(load(), throwsA(redactedLoad));
      await expectLater(save(), throwsA(redactedSave));
      expect(native, isEmpty);
      grant = false;
      expect(await actions.authorize(expectedDirectory: '/fixture'), isFalse);
      await expectLater(load(), throwsA(redactedLoad));
      await expectLater(save(), throwsA(redactedSave));
      expect(profile.reads, isEmpty);
      expect(profile.reorders, isEmpty);
    },
  );

  testWidgets(
    'complete snapshots keep selected and unified scopes and metadata',
    (tester) async {
      setUpActions();
      await actions.authorize(expectedDirectory: '/fixture');
      await tester.pump();
      final cards = [
        _first,
        _second,
        for (var i = 0; i < 49; i++)
          BoardReorderCard(
            messageId: 'extra-$i',
            position: i,
            createdAt: 11,
            updatedAt: 13,
          ),
      ];
      profile.response = BoardReorderSnapshot(
        accountId: 'work',
        column: BoardColumn.todo,
        cards: cards,
      );
      final selected = await load();
      expect(selected.accountId, 'work');
      expect(selected.cards, hasLength(51));
      expect(selected.cards.first, _first);
      cards.clear();
      expect(selected.cards, hasLength(51));
      expect(() => selected.cards.clear(), throwsUnsupportedError);
      profile.response = null;
      final unified = await load(accountId: null, column: BoardColumn.waiting);
      expect(unified.accountId, isNull);
      expect(unified.column, BoardColumn.waiting);
      expect(profile.reads, [
        ('work', BoardColumn.todo),
        (null, BoardColumn.waiting),
      ]);
      var changes = 0;
      actions.addListener(() => changes++);
      await save(expected: unified);
      expect(profile.reorders.single.$1.accountId, isNull);
      expect(profile.reorders.single.$1.column, BoardColumn.waiting);
      expect(profile.reorders.single.$1.cards, unified.cards);
      expect(profile.reorders.single.$2, ['b', 'a']);
      expect(changes, 1);
      expect(profile.boardCalls, isEmpty);
      expect(profile.positionWrites, isEmpty);
      expect(profile.noteWrites, isEmpty);
    },
  );

  testWidgets('mismatched snapshot accounts and columns are rejected', (
    tester,
  ) async {
    setUpActions();
    await actions.authorize(expectedDirectory: '/fixture');
    for (final response in [
      const BoardReorderSnapshot(
        accountId: 'personal',
        column: BoardColumn.todo,
        cards: [],
      ),
      const BoardReorderSnapshot(
        accountId: 'work',
        column: BoardColumn.done,
        cards: [],
      ),
      const BoardReorderSnapshot(column: BoardColumn.todo, cards: []),
    ]) {
      profile.response = response;
      await expectLater(load(), throwsA(redactedLoad));
    }
    expect(profile.reorders, isEmpty);
  });

  testWidgets('original directory changes prevent both bridge calls', (
    tester,
  ) async {
    setUpActions();
    await actions.authorize(expectedDirectory: '/fixture');
    await tester.pump();
    await expectLater(
      actions.getBoardReorderSnapshot(
        profileDirectory: '/other',
        accountId: 'work',
        column: BoardColumn.todo,
      ),
      throwsA(redactedLoad),
    );
    expect(profile.reads, isEmpty);
    expect(actions.authorized, isFalse);
    await actions.authorize(expectedDirectory: '/fixture');
    await tester.pump();
    directory = '/other';
    await expectLater(save(), throwsA(redactedSave));
    expect(profile.reorders, isEmpty);
    expect(actions.authorized, isFalse);
  });

  testWidgets('raw bridge errors are redacted and retry retains the request', (
    tester,
  ) async {
    setUpActions();
    await actions.authorize(expectedDirectory: '/fixture');
    await tester.pump();
    profile.failRead = true;
    await expectLater(load(), throwsA(redactedLoad));
    profile.failRead = false;
    final snapshot = await load();
    var changes = 0;
    actions.addListener(() => changes++);
    profile.failReorder = true;
    await expectLater(save(expected: snapshot), throwsA(redactedSave));
    expect(changes, 0);
    profile.failReorder = false;
    await save(expected: snapshot);
    expect(changes, 1);
    expect(profile.reorders, hasLength(2));
    expect(profile.reorders[0].$1.cards, profile.reorders[1].$1.cards);
    expect(profile.reorders[0].$2, profile.reorders[1].$2);
  });

  testWidgets('revoked loads retain writer and grant and suppress the result', (
    tester,
  ) async {
    setUpActions();
    await actions.authorize(expectedDirectory: '/fixture');
    await tester.pump();
    profile.pendingRead = Completer<BoardReorderSnapshot>();
    final pending = load();
    final rejected = expectLater(pending, throwsA(redactedLoad));
    await tester.pump();
    expect(profile.reads, hasLength(1));
    actions.close();
    expect(profile.disposals, 0);
    expect(native, isNot(contains('releaseProfileEditing')));
    profile.pendingRead!.complete(_expected);
    await rejected;
    await tester.pump();
    expect(profile.disposals, 1);
    expect(native, contains('releaseProfileEditing'));
  });

  testWidgets('revoked reorders retain writer and grant without late success', (
    tester,
  ) async {
    setUpActions();
    await actions.authorize(expectedDirectory: '/fixture');
    await tester.pump();
    profile.pendingReorder = Completer<void>();
    final pending = save();
    final rejected = expectLater(pending, throwsA(redactedSave));
    await tester.pump();
    expect(profile.reorders, hasLength(1));
    actions.close();
    var changes = 0;
    actions.addListener(() => changes++);
    expect(profile.disposals, 0);
    expect(native, isNot(contains('releaseProfileEditing')));
    profile.pendingReorder!.complete();
    await rejected;
    await tester.pump();
    expect(profile.disposals, 1);
    expect(native, contains('releaseProfileEditing'));
    expect(changes, 0);
  });

  testWidgets('revocation during directory validation cannot dispatch', (
    tester,
  ) async {
    setUpActions();
    for (final reading in [true, false]) {
      await actions.authorize(expectedDirectory: '/fixture');
      await tester.pump();
      directoryCheck = Completer<String>();
      final pending = reading ? load() : save();
      final rejected = expectLater(
        pending,
        throwsA(reading ? redactedLoad : redactedSave),
      );
      actions.close();
      directoryCheck!.complete('/fixture');
      await rejected;
      directoryCheck = null;
      await tester.pump();
    }
    expect(profile.reads, isEmpty);
    expect(profile.reorders, isEmpty);
  });

  testWidgets('requests copy card and order lists before asynchronous checks', (
    tester,
  ) async {
    setUpActions();
    await actions.authorize(expectedDirectory: '/fixture');
    await tester.pump();
    final cards = [_first, _second];
    final order = ['b', 'a'];
    directoryCheck = Completer<String>();
    final pending = save(
      expected: BoardReorderSnapshot(
        accountId: 'work',
        column: BoardColumn.todo,
        cards: cards,
      ),
      order: order,
    );
    cards.clear();
    order[0] = 'foreign';
    directoryCheck!.complete('/fixture');
    await pending;
    final request = profile.reorders.single;
    expect(request.$1.cards, [_first, _second]);
    expect(request.$2, ['b', 'a']);
    expect(() => request.$1.cards.clear(), throwsUnsupportedError);
    expect(() => request.$2.clear(), throwsUnsupportedError);
  });
}
