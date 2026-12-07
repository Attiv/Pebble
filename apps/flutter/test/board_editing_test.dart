import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/board_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;
import 'mailbox_test.dart' as fixture;

const card = MessagePreview(
  id: 'card',
  accountId: 'work',
  readerFolderId: 'archive',
  subject: 'Board fixture',
  snippet: 'Local board card',
  fromAddress: 'sender@example.invalid',
  fromName: 'Sender',
  dateSeconds: 1795680000,
  isRead: false,
  isStarred: false,
  hasAttachments: false,
);

void main() {
  const channel = MethodChannel('pebble/test-board-editing');
  late FakeWritableProfile profile;
  late ProfileMailActions actions;
  late String directory;
  late List<String> nativeCalls;

  void setUpActions() {
    directory = '/fixture';
    nativeCalls = [];
    profile = FakeWritableProfile();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          nativeCalls.add(call.method);
          return call.method == 'authorizeProfileEditing' ? true : null;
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
    final target = profile.boardCalls.isEmpty
        ? BoardColumn.todo
        : profile.boardCalls.last.$4;
    return MessagePage(
      messages: accountId != 'personal' && column == target ? [card] : [],
      hasMore: false,
    );
  }

  Widget app({
    String? accountId = 'work',
    String? path = '/fixture',
    bool chinese = false,
    double scale = 1,
  }) => CupertinoApp(
    locale: Locale(chinese ? 'zh' : 'en'),
    supportedLocales: const [Locale('en'), Locale('zh')],
    localizationsDelegates: GlobalCupertinoLocalizations.delegates,
    theme: const CupertinoThemeData(brightness: Brightness.dark),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(scale)),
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

  Future<void> choose(WidgetTester tester, String key) async {
    await tester.tap(find.byKey(const ValueKey('board-actions-card')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey(key)));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'cancelling card actions and editing consent never opens a writer',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('board-actions-card')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(nativeCalls, isEmpty);
      await choose(tester, 'board-remove');
      expect(find.text('Allow changes to this profile?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(nativeCalls, isEmpty);
      expect(profile.boardCalls, isEmpty);
      expect(find.byKey(const ValueKey('board-card-card')), findsOneWidget);
    },
  );

  testWidgets(
    'moving and removing use the original reader scope and refresh all columns',
    (tester) async {
      setUpActions();
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(app(accountId: null));
      await tester.pumpAndSettle();
      await choose(tester, 'board-move-waiting');
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(profile.boardCalls, [
        ('work', 'archive', 'card', BoardColumn.waiting),
      ]);
      expect(find.text('Board updated.'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('board-lane-todo')),
          matching: find.byKey(const ValueKey('board-card-card')),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('board-lane-waiting')),
          matching: find.byKey(const ValueKey('board-card-card')),
        ),
        findsOneWidget,
      );
      await choose(tester, 'board-remove');
      expect(profile.boardCalls.last, ('work', 'archive', 'card', null));
      expect(find.byKey(const ValueKey('board-card-card')), findsNothing);
      expect(
        nativeCalls.where((call) => call == 'authorizeProfileEditing'),
        hasLength(1),
      );
    },
  );

  testWidgets('obsolete sheet callbacks cannot edit a different mailbox', (
    tester,
  ) async {
    setUpActions();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('board-actions-card')));
    await tester.pumpAndSettle();
    final stale = tester
        .widget<CupertinoActionSheetAction>(
          find.byKey(const ValueKey('board-remove')),
        )
        .onPressed;
    await tester.pumpWidget(app(accountId: 'personal'));
    await tester.pumpAndSettle();
    stale();
    await tester.pumpAndSettle();
    expect(profile.boardCalls, isEmpty);
    expect(nativeCalls, isEmpty);
    expect(find.byKey(const ValueKey('board-remove')), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'late write completions do not report success in another mailbox',
    (tester) async {
      setUpActions();
      await actions.authorize(expectedDirectory: directory);
      profile.pendingBoard = Completer<void>();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await choose(tester, 'board-move-done');
      expect(profile.boardCalls, hasLength(1));
      final button = tester.widget<CupertinoButton>(
        find.byKey(const ValueKey('board-actions-card')),
      );
      expect(button.onPressed, isNull);
      await tester.pumpWidget(app(accountId: 'personal'));
      await tester.pumpAndSettle();
      profile.pendingBoard!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Board updated.'), findsNothing);
    },
  );

  testWidgets(
    'changed profiles are rejected before native permission or writer creation',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await choose(tester, 'board-move-done');
      directory = '/different-profile';
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(nativeCalls, isEmpty);
      expect(profile.boardCalls, isEmpty);
      expect(
        find.text('Could not update the board. Refresh and retry.'),
        findsOneWidget,
      );
    },
  );

  testWidgets('disposed board sheets ignore saved action callbacks', (
    tester,
  ) async {
    setUpActions();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('board-actions-card')));
    await tester.pumpAndSettle();
    final stale = tester
        .widget<CupertinoActionSheetAction>(
          find.byKey(const ValueKey('board-remove')),
        )
        .onPressed;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    stale();
    expect(tester.takeException(), isNull);
    expect(profile.boardCalls, isEmpty);
  });

  testWidgets('write failures are redacted and retain the card for retry', (
    tester,
  ) async {
    setUpActions();
    await actions.authorize(expectedDirectory: directory);
    profile.failBoard = true;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await choose(tester, 'board-remove');
    expect(
      find.text('Could not update the board. Refresh and retry.'),
      findsOneWidget,
    );
    expect(find.textContaining('SECRET'), findsNothing);
    expect(find.byKey(const ValueKey('board-card-card')), findsOneWidget);
    profile.failBoard = false;
    await choose(tester, 'board-remove');
    expect(find.text('Board updated.'), findsOneWidget);
    expect(find.byKey(const ValueKey('board-card-card')), findsNothing);
  });

  testWidgets('Chinese dark large-text actions remain bounded and scrollable', (
    tester,
  ) async {
    setUpActions();
    tester.view.physicalSize = const Size(390, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(app(chinese: true, scale: 3.2));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey('board-actions-card')),
    );
    await tester.tap(find.byKey(const ValueKey('board-actions-card')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('board-remove')));
    expect(find.text('移除卡片（不删除邮件）'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'controller forwards omitted and signed board positions unchanged',
    (tester) async {
      setUpActions();
      await actions.authorize(expectedDirectory: directory);
      const positions = <int?>[null, -2147483648, -1, 0, 17, 2147483647];
      for (final position in positions) {
        await actions.updateBoardCard(
          profileDirectory: directory,
          accountId: 'work',
          folderId: 'archive',
          messageId: 'card',
          column: BoardColumn.waiting,
          position: position,
        );
      }
      expect(profile.boardPositions, positions);
      expect(
        profile.boardCalls,
        everyElement(('work', 'archive', 'card', BoardColumn.waiting)),
      );
      expect(profile.noteReads, isEmpty);
      expect(profile.noteWrites, isEmpty);
      expect(profile.calls, isEmpty);
    },
  );

  testWidgets('a position without a column cannot accidentally remove a card', (
    tester,
  ) async {
    setUpActions();
    await actions.authorize(expectedDirectory: directory);
    await expectLater(
      actions.updateBoardCard(
        profileDirectory: directory,
        accountId: 'work',
        folderId: 'archive',
        messageId: 'card',
        column: null,
        position: 0,
      ),
      throwsStateError,
    );
    expect(profile.boardCalls, isEmpty);
    await actions.updateBoardCard(
      profileDirectory: directory,
      accountId: 'work',
      folderId: 'archive',
      messageId: 'card',
      column: null,
    );
    expect(profile.boardCalls.single, ('work', 'archive', 'card', null));
    expect(profile.boardPositions, isEmpty);
  });

  testWidgets(
    'failed position writes do not announce success and can be retried',
    (tester) async {
      setUpActions();
      await actions.authorize(expectedDirectory: directory);
      await tester.pump();
      var notifications = 0;
      actions.addListener(() => notifications++);
      Future<void> save() => actions.updateBoardCard(
        profileDirectory: directory,
        accountId: 'work',
        folderId: 'archive',
        messageId: 'card',
        column: BoardColumn.todo,
        position: -7,
      );
      profile.failBoard = true;
      await expectLater(save(), throwsStateError);
      expect(notifications, 0);
      profile.failBoard = false;
      await save();
      expect(notifications, 1);
      expect(profile.boardPositions, [-7, -7]);
    },
  );

  testWidgets(
    'controller rejects unauthorized and mismatched profiles before dispatch',
    (tester) async {
      setUpActions();
      Future<void> edit(String path) => actions.updateBoardCard(
        profileDirectory: path,
        accountId: 'work',
        folderId: 'archive',
        messageId: 'card',
        column: BoardColumn.waiting,
        position: -7,
      );
      await expectLater(edit('/fixture'), throwsStateError);
      await actions.authorize(expectedDirectory: directory);
      await expectLater(edit('/other'), throwsStateError);
      expect(profile.boardCalls, isEmpty);
      expect(profile.boardPositions, isEmpty);
    },
  );

  testWidgets(
    'closing during a positioned write retains the writer and native grant',
    (tester) async {
      setUpActions();
      await actions.authorize(expectedDirectory: directory);
      await tester.pump();
      profile.pendingBoard = Completer<void>();
      final writing = expectLater(
        actions.updateBoardCard(
          profileDirectory: directory,
          accountId: 'work',
          folderId: 'archive',
          messageId: 'card',
          column: BoardColumn.todo,
          position: -7,
        ),
        throwsStateError,
      );
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      expect(nativeCalls, isNot(contains('releaseProfileEditing')));
      profile.pendingBoard!.complete();
      await writing;
      await tester.pump();
      expect(profile.disposals, 1);
      expect(
        nativeCalls.where((call) => call == 'releaseProfileEditing'),
        hasLength(1),
      );
      expect(profile.boardCalls.single, (
        'work',
        'archive',
        'card',
        BoardColumn.todo,
      ));
      expect(profile.boardPositions.single, -7);
    },
  );

  testWidgets(
    'closing during a board write retains the writer until completion',
    (tester) async {
      setUpActions();
      await actions.authorize(expectedDirectory: directory);
      profile.pendingBoard = Completer<void>();
      final write = actions.updateBoardCard(
        profileDirectory: directory,
        accountId: 'work',
        folderId: 'archive',
        messageId: 'card',
        column: null,
      );
      final result = expectLater(write, throwsStateError);
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      profile.pendingBoard!.complete();
      await result;
      expect(profile.disposals, 1);
      expect(profile.boardCalls.single, ('work', 'archive', 'card', null));
    },
  );
}
