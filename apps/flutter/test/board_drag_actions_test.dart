import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

void main() {
  const channel = MethodChannel('pebble/test-conditional-board-move');
  const expected = BoardCardPosition(column: BoardColumn.todo, position: 5);
  late FakeWritableProfile profile;
  late ProfileMailActions actions;
  late List<String> native;
  var directory = '/fixture';
  var grant = true;
  var current = true;
  Completer<String>? directoryCheck;
  final redacted = isA<StateError>().having(
    (error) => error.message,
    'message',
    'The card could not be moved. Refresh the board and retry.',
  );

  void setUpActions() {
    profile = FakeWritableProfile();
    native = [];
    directory = '/fixture';
    grant = true;
    current = true;
    directoryCheck = null;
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

  Future<void> move({
    BoardCardPosition snapshot = expected,
    BoardColumn column = BoardColumn.done,
  }) => actions.moveExistingBoardCard(
    profileDirectory: '/fixture',
    accountId: 'work',
    folderId: 'archive',
    messageId: 'card',
    expected: snapshot,
    column: column,
    isCurrent: () => current,
  );

  testWidgets(
    'conditional moves require editing authorization and a native grant',
    (tester) async {
      setUpActions();
      await expectLater(move(), throwsA(redacted));
      expect(native, isEmpty);
      grant = false;
      expect(await actions.authorize(expectedDirectory: directory), isFalse);
      await expectLater(move(), throwsA(redacted));
      expect(profile.conditionalBoardMoves, isEmpty);
    },
  );

  testWidgets(
    'the exact signed source and destination use only conditional move',
    (tester) async {
      setUpActions();
      const snapshot = BoardCardPosition(
        column: BoardColumn.todo,
        position: -2147483648,
      );
      profile.storedBoardPosition = snapshot;
      await actions.authorize(expectedDirectory: directory);
      await move(snapshot: snapshot);
      expect(profile.conditionalBoardMoves.single, (
        'work',
        'archive',
        'card',
        BoardColumn.todo,
        -2147483648,
        BoardColumn.done,
      ));
      expect(profile.storedBoardPosition!.column, BoardColumn.done);
      expect(profile.storedBoardPosition!.position, 0);
      expect(profile.boardCalls, isEmpty);
      expect(profile.positionWrites, isEmpty);
      expect(profile.noteWrites, isEmpty);
      expect(profile.calls, isEmpty);
    },
  );

  for (final change in ['removed', 'column', 'position', 'same-target']) {
    testWidgets('$change source state rejects the move without an upsert', (
      tester,
    ) async {
      setUpActions();
      await actions.authorize(expectedDirectory: directory);
      profile.storedBoardPosition = switch (change) {
        'removed' => null,
        'column' => const BoardCardPosition(
          column: BoardColumn.waiting,
          position: 5,
        ),
        'position' => const BoardCardPosition(
          column: BoardColumn.todo,
          position: 6,
        ),
        _ => expected,
      };
      await expectLater(
        move(
          column: change == 'same-target' ? BoardColumn.todo : BoardColumn.done,
        ),
        throwsA(redacted),
      );
      expect(profile.boardCalls, isEmpty);
      expect(
        profile.conditionalBoardMoves,
        hasLength(change == 'same-target' ? 0 : 1),
      );
      if (change == 'removed') expect(profile.storedBoardPosition, isNull);
    });
  }

  testWidgets(
    'scope is checked again after asynchronous directory validation',
    (tester) async {
      setUpActions();
      await actions.authorize(expectedDirectory: directory);
      directoryCheck = Completer<String>();
      final operation = expectLater(move(), throwsA(redacted));
      await tester.pump();
      current = false;
      directoryCheck!.complete(directory);
      await operation;
      expect(profile.conditionalBoardMoves, isEmpty);
    },
  );

  testWidgets('a different profile is rejected before dispatch', (
    tester,
  ) async {
    setUpActions();
    await actions.authorize(expectedDirectory: directory);
    directory = '/different-profile';
    await expectLater(move(), throwsA(redacted));
    expect(profile.conditionalBoardMoves, isEmpty);
    expect(profile.boardCalls, isEmpty);
  });

  testWidgets(
    'revocation retains an in-flight writer but rejects its completion',
    (tester) async {
      setUpActions();
      await actions.authorize(expectedDirectory: directory);
      profile.pendingConditionalMove = Completer<void>();
      final operation = expectLater(move(), throwsA(redacted));
      await tester.pump();
      expect(profile.conditionalBoardMoves, hasLength(1));
      actions.close();
      expect(profile.disposals, 0);
      expect(native, isNot(contains('releaseProfileEditing')));
      profile.pendingConditionalMove!.complete();
      await operation;
      await tester.pump();
      expect(profile.disposals, 1);
      expect(native, contains('releaseProfileEditing'));
      expect(profile.conditionalBoardMoves, hasLength(1));
      expect(profile.boardCalls, isEmpty);
    },
  );
}
