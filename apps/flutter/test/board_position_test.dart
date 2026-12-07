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
  const channel = MethodChannel('pebble/test-board-position');
  late FakeWritableProfile profile;
  late ProfileMailActions actions;
  late String directory;
  late bool grant;
  late List<String> native;
  late int loads;

  void setUpActions() {
    profile = FakeWritableProfile();
    directory = '/fixture';
    grant = true;
    native = [];
    loads = 0;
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
    loads++;
    return MessagePage(
      messages: accountId != 'personal' && column == BoardColumn.todo
          ? [card]
          : [],
      hasMore: false,
    );
  }

  Widget app({
    String? accountId = 'work',
    bool zh = false,
    double scale = 1,
    double keyboard = 0,
  }) => CupertinoApp(
    locale: Locale(zh ? 'zh' : 'en'),
    supportedLocales: const [Locale('en'), Locale('zh')],
    localizationsDelegates: GlobalCupertinoLocalizations.delegates,
    theme: const CupertinoThemeData(brightness: Brightness.dark),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(scale),
        viewInsets: EdgeInsets.only(bottom: keyboard),
      ),
      child: child!,
    ),
    home: BoardPage(
      accounts: const [fixture.work, fixture.personal],
      accountId: accountId,
      source: 0,
      load: load,
      onOpenMessage: (_) {},
      profileDirectory: '/fixture',
      actions: actions,
    ),
  );
  final input = find.byKey(const ValueKey('board-position-text'));
  final save = find.byKey(const ValueKey('save-board-position'));
  final cancel = find.byKey(const ValueKey('cancel-board-position'));
  Future<void> open(WidgetTester tester, {bool confirm = true}) async {
    await tester.tap(find.byKey(const ValueKey('board-actions-card')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('board-position')));
    await tester.pumpAndSettle();
    if (confirm && find.text('Allow changes').evaluate().isNotEmpty) {
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
    }
  }

  testWidgets('position reads require explicit consent and a native grant', (
    tester,
  ) async {
    setUpActions();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester, confirm: false);
    expect(profile.positionReads, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(native, isEmpty);
    grant = false;
    await open(tester);
    expect(profile.positionReads, isEmpty);
    expect(profile.positionWrites, isEmpty);
    expect(profile.boardCalls, isEmpty);
  });

  testWidgets(
    'unified cards use actual persisted column and position, then refresh',
    (tester) async {
      setUpActions();
      profile.storedBoardPosition = const BoardCardPosition(
        column: BoardColumn.waiting,
        position: -17,
      );
      await tester.pumpWidget(app(accountId: null));
      await tester.pumpAndSettle();
      await open(tester);
      expect(profile.positionReads.single, ('work', 'archive', 'card'));
      expect(tester.widget<CupertinoTextField>(input).controller!.text, '-17');
      expect(find.text('Column: Waiting'), findsOneWidget);
      final before = loads;
      await tester.enterText(input, '8');
      await tester.pump();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(profile.positionWrites.single, (
        'work',
        'archive',
        'card',
        BoardColumn.waiting,
        -17,
        8,
      ));
      expect(profile.boardCalls, isEmpty);
      expect(profile.noteReads, isEmpty);
      expect(profile.noteWrites, isEmpty);
      expect(loads, greaterThan(before));
      expect(find.text('Board updated.'), findsOneWidget);
    },
  );

  testWidgets(
    'position input rejects nondecimal and out-of-range values and accepts both limits',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      for (final value in ['1.5', '2147483648', '-2147483649', '0x10', '']) {
        await tester.enterText(input, value);
        await tester.pump();
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(profile.positionWrites, isEmpty);
        expect(
          find.text('Enter an integer from -2147483648 to 2147483647.'),
          findsOneWidget,
        );
      }
      for (final value in [-2147483648, 2147483647]) {
        if (input.evaluate().isEmpty) await open(tester);
        await tester.enterText(input, value.toString());
        await tester.pump();
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(profile.positionWrites.last.$6, value);
      }
    },
  );

  testWidgets('unchanged and dirty cancellation preserve the saved position', (
    tester,
  ) async {
    setUpActions();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester);
    expect(tester.widget<CupertinoButton>(save).onPressed, isNull);
    await tester.enterText(input, '9');
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Discard order changes?'), findsOneWidget);
    await tester.tap(find.text('Keep editing'));
    await tester.pumpAndSettle();
    expect(tester.widget<CupertinoTextField>(input).controller!.text, '9');
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(profile.positionWrites, isEmpty);
    expect(profile.storedBoardPosition!.position, 5);
  });

  testWidgets(
    'missing cards and failures are redacted, failed saves retain input',
    (tester) async {
      setUpActions();
      profile.failPositionRead = true;
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      expect(input, findsNothing);
      expect(find.textContaining('SECRET'), findsNothing);
      profile.failPositionRead = false;
      profile.storedBoardPosition = null;
      await tester.tap(find.byKey(const ValueKey('retry-board-position')));
      await tester.pumpAndSettle();
      expect(
        find.text('This email is no longer on the board. Close and refresh.'),
        findsOneWidget,
      );
      expect(save, findsNothing);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      profile.storedBoardPosition = const BoardCardPosition(
        column: BoardColumn.todo,
        position: 5,
      );
      await open(tester);
      profile.failPositionWrite = true;
      await tester.enterText(input, '7');
      await tester.pump();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(tester.widget<CupertinoTextField>(input).controller!.text, '7');
      expect(find.textContaining('SECRET'), findsNothing);
      profile.failPositionWrite = false;
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(profile.storedBoardPosition!.position, 7);
    },
  );

  testWidgets(
    'changed columns and removed cards are not overwritten or recreated',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      profile.storedBoardPosition = const BoardCardPosition(
        column: BoardColumn.waiting,
        position: 5,
      );
      await tester.enterText(input, '9');
      await tester.pump();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(profile.storedBoardPosition!.column, BoardColumn.waiting);
      expect(profile.storedBoardPosition!.position, 5);
      expect(find.text('Board updated.'), findsNothing);
      expect(find.textContaining('STALE'), findsNothing);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      await open(tester);
      profile.storedBoardPosition = null;
      await tester.enterText(input, '10');
      await tester.pump();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(profile.storedBoardPosition, isNull);
      expect(profile.boardCalls, isEmpty);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('obsolete scopes suppress late position loads', (tester) async {
    setUpActions();
    profile.pendingPositionRead = Completer<BoardCardPosition?>();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester);
    await tester.pumpWidget(app(accountId: 'personal'));
    await tester.pumpAndSettle();
    profile.pendingPositionRead!.complete(
      const BoardCardPosition(column: BoardColumn.done, position: 999),
    );
    await tester.pumpAndSettle();
    expect(input, findsNothing);
    expect(save, findsNothing);
    expect(profile.positionWrites, isEmpty);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
  });

  testWidgets(
    'revoked saves retain the writer and reject duplicates and stale success',
    (tester) async {
      setUpActions();
      profile.pendingPositionWrite = Completer<void>();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      await tester.enterText(input, '9');
      await tester.pump();
      final callback = tester.widget<CupertinoButton>(save).onPressed!;
      callback();
      callback();
      await tester.pumpAndSettle();
      expect(profile.positionWrites, hasLength(1));
      actions.close();
      await tester.pumpAndSettle();
      expect(profile.disposals, 0);
      expect(native, isNot(contains('releaseProfileEditing')));
      profile.pendingPositionWrite!.complete();
      await tester.pumpAndSettle();
      expect(profile.disposals, 1);
      expect(find.text('Board updated.'), findsNothing);
      expect(input, findsNothing);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      callback();
      await tester.pumpAndSettle();
      expect(profile.positionWrites, hasLength(1));
    },
  );

  testWidgets('closed editor retry callbacks cannot dispatch another read', (
    tester,
  ) async {
    setUpActions();
    profile.failPositionRead = true;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester);
    final retry = tester
        .widget<CupertinoButton>(
          find.byKey(const ValueKey('retry-board-position')),
        )
        .onPressed!;
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    retry();
    await tester.pumpAndSettle();
    expect(profile.positionReads, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Chinese dark large text keeps keyboard-scrolled position actions reachable',
    (tester) async {
      setUpActions();
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await actions.authorize(expectedDirectory: directory);
      await tester.pumpWidget(app(zh: true, scale: 3.2, keyboard: 250));
      await tester.pumpAndSettle();
      final button = find.byKey(const ValueKey('board-actions-card'));
      await tester.ensureVisible(button);
      await tester.pump();
      expect(button.hitTestable(), findsOneWidget);
      await tester.tap(button);
      await tester.pumpAndSettle();
      final action = find.byKey(const ValueKey('board-position'));
      await tester.ensureVisible(action);
      await tester.pump();
      await tester.tap(action);
      await tester.pumpAndSettle();
      await tester.ensureVisible(input);
      await tester.pump();
      await tester.enterText(input, '17');
      await tester.pump();
      await tester.ensureVisible(save);
      await tester.pump();
      expect(save.hitTestable(), findsOneWidget);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(profile.positionWrites.single.$6, 17);
      expect(tester.takeException(), isNull);
    },
  );
}
