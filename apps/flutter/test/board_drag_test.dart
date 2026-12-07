import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/board_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'board_editing_test.dart' show card;
import 'mail_actions_test.dart' show FakeWritableProfile;
import 'mailbox_test.dart' as fixture;

void main() {
  const channel = MethodChannel('pebble/test-board-column-drag');
  late FakeWritableProfile profile;
  late ProfileMailActions actions;
  late List<String> native;
  var grant = true;
  var opens = 0;

  void setUpActions() {
    profile = FakeWritableProfile();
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
    messages:
        accountId != 'personal' &&
            column == (profile.storedBoardPosition?.column ?? BoardColumn.todo)
        ? [card]
        : [],
    hasMore: false,
  );

  Widget app({
    String? accountId = 'work',
    String? path = '/fixture',
    int source = 0,
    bool reduceMotion = false,
    bool accessibleNavigation = false,
    bool chinese = false,
    double scale = 1,
  }) => CupertinoApp(
    locale: Locale(chinese ? 'zh' : 'en'),
    supportedLocales: const [Locale('en'), Locale('zh')],
    localizationsDelegates: GlobalCupertinoLocalizations.delegates,
    theme: const CupertinoThemeData(brightness: Brightness.dark),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: reduceMotion,
        accessibleNavigation: accessibleNavigation,
        textScaler: TextScaler.linear(scale),
      ),
      child: child!,
    ),
    home: BoardPage(
      accounts: const [fixture.work, fixture.personal],
      accountId: accountId,
      source: source,
      load: load,
      onOpenMessage: (_) => opens++,
      profileDirectory: path,
      actions: actions,
    ),
  );

  final handle = find.byKey(const ValueKey('board-drag-card'));
  Finder target(BoardColumn column) =>
      find.byKey(ValueKey('board-drop-${column.name}'));

  void viewport(WidgetTester tester, double width) {
    tester.view.physicalSize = Size(width, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Future<TestGesture> begin(WidgetTester tester) async {
    await tester.ensureVisible(handle);
    final gesture = await tester.startGesture(tester.getCenter(handle));
    await tester.pump(const Duration(milliseconds: 600));
    return gesture;
  }

  Future<void> drop(
    WidgetTester tester, {
    BoardColumn column = BoardColumn.waiting,
  }) async {
    final gesture = await begin(tester);
    await gesture.moveTo(tester.getCenter(target(column)));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
  }

  for (final width in [390.0, 1100.0]) {
    testWidgets(
      '$width-point unified board moves one scoped card conditionally',
      (tester) async {
        setUpActions();
        viewport(tester, width);
        await tester.pumpWidget(app(accountId: null));
        await tester.pumpAndSettle();
        final size = tester.getSize(handle);
        expect(size.width, greaterThanOrEqualTo(44));
        expect(size.height, greaterThanOrEqualTo(44));
        await drop(tester);
        expect(profile.positionReads, isEmpty);
        expect(find.text('Allow changes to this profile?'), findsOneWidget);
        await tester.tap(find.text('Allow changes'));
        await tester.pumpAndSettle();
        expect(profile.positionReads, [('work', 'archive', 'card')]);
        expect(profile.conditionalBoardMoves.single, (
          'work',
          'archive',
          'card',
          BoardColumn.todo,
          5,
          BoardColumn.waiting,
        ));
        expect(profile.storedBoardPosition!.position, 0);
        expect(profile.boardCalls, isEmpty);
        expect(profile.positionWrites, isEmpty);
        expect(profile.noteWrites, isEmpty);
        expect(profile.calls, isEmpty);
        expect(opens, 0);
        expect(find.text('Board updated.'), findsOneWidget);
        expect(find.byKey(const ValueKey('board-card-card')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'cancelling consent and native denial never read or move a card',
    (tester) async {
      setUpActions();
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
      expect(profile.positionReads, isEmpty);
      expect(profile.conditionalBoardMoves, isEmpty);
      expect(profile.boardCalls, isEmpty);
    },
  );

  for (final ending in ['cancel', 'same-column']) {
    testWidgets('$ending drag never authorizes or writes', (tester) async {
      setUpActions();
      viewport(tester, 390);
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      final gesture = await begin(tester);
      if (ending == 'cancel') {
        await gesture.cancel();
      } else {
        await gesture.moveTo(tester.getCenter(target(BoardColumn.todo)));
        await tester.pump();
        await gesture.up();
      }
      await tester.pumpAndSettle();
      expect(native, isEmpty);
      expect(profile.positionReads, isEmpty);
      expect(profile.conditionalBoardMoves, isEmpty);
      expect(opens, 0);
    });
  }

  for (final scope in ['account', 'profile', 'source']) {
    testWidgets('changing $scope invalidates a live drag', (tester) async {
      setUpActions();
      viewport(tester, 390);
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      final gesture = await begin(tester);
      await tester.pumpWidget(
        app(
          accountId: scope == 'account' ? 'personal' : 'work',
          path: scope == 'profile' ? '/different' : '/fixture',
          source: scope == 'source' ? 1 : 0,
        ),
      );
      await tester.pump();
      await gesture.moveTo(tester.getCenter(target(BoardColumn.waiting)));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(native, isEmpty);
      expect(profile.positionReads, isEmpty);
      expect(profile.conditionalBoardMoves, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  for (final change in ['removed', 'column']) {
    testWidgets('$change card at drop never falls back to upsert', (
      tester,
    ) async {
      setUpActions();
      viewport(tester, 390);
      await actions.authorize(expectedDirectory: '/fixture');
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      final gesture = await begin(tester);
      profile.storedBoardPosition = change == 'removed'
          ? null
          : const BoardCardPosition(column: BoardColumn.done, position: 5);
      await gesture.moveTo(tester.getCenter(target(BoardColumn.waiting)));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(profile.positionReads, hasLength(1));
      expect(profile.conditionalBoardMoves, isEmpty);
      expect(profile.boardCalls, isEmpty);
      expect(find.textContaining('Could not update the board'), findsOneWidget);
    });
  }

  for (final scope in ['account', 'profile']) {
    testWidgets('changing $scope while reading metadata prevents dispatch', (
      tester,
    ) async {
      setUpActions();
      viewport(tester, 390);
      await actions.authorize(expectedDirectory: '/fixture');
      profile.pendingPositionRead = Completer<BoardCardPosition?>();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await drop(tester);
      await tester.pumpWidget(
        app(
          accountId: scope == 'account' ? 'personal' : 'work',
          path: scope == 'profile' ? '/different' : '/fixture',
        ),
      );
      await tester.pumpAndSettle();
      profile.pendingPositionRead!.complete(
        const BoardCardPosition(column: BoardColumn.todo, position: 5),
      );
      await tester.pumpAndSettle();
      expect(profile.conditionalBoardMoves, isEmpty);
      expect(find.text('Board updated.'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a rejected move preserves the source and can be retried', (
    tester,
  ) async {
    setUpActions();
    viewport(tester, 390);
    await actions.authorize(expectedDirectory: '/fixture');
    profile.failConditionalMove = true;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await drop(tester);
    expect(find.textContaining('SECRET'), findsNothing);
    expect(profile.storedBoardPosition!.column, BoardColumn.todo);
    profile.failConditionalMove = false;
    await drop(tester);
    expect(profile.conditionalBoardMoves, hasLength(2));
    expect(profile.storedBoardPosition!.column, BoardColumn.waiting);
    expect(profile.boardCalls, isEmpty);
    expect(find.text('Board updated.'), findsOneWidget);
  });

  for (final setting in [
    'reduced motion',
    'accessible navigation',
    'large text',
    'read-only',
  ]) {
    testWidgets('$setting hides drag handles and retains card controls', (
      tester,
    ) async {
      setUpActions();
      viewport(tester, 390);
      await tester.pumpWidget(
        app(
          path: setting == 'read-only' ? null : '/fixture',
          reduceMotion: setting == 'reduced motion',
          accessibleNavigation: setting == 'accessible navigation',
          scale: setting == 'large text' ? 3.2 : 1,
        ),
      );
      await tester.pumpAndSettle();
      expect(handle, findsNothing);
      final button = find.byKey(const ValueKey('board-actions-card'));
      expect(button, findsOneWidget);
      expect(
        tester.widget<CupertinoButton>(button).onPressed != null,
        setting != 'read-only',
      );
      expect(profile.conditionalBoardMoves, isEmpty);
    });
  }
}
