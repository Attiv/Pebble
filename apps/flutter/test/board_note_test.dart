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
  const channel = MethodChannel('pebble/test-board-notes');
  late FakeWritableProfile profile;
  late ProfileMailActions actions;
  late String directory;
  late bool grant;
  late List<String> native;

  void setUpActions() {
    profile = FakeWritableProfile();
    directory = '/fixture';
    grant = true;
    native = [];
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
  }) async => MessagePage(
    messages: accountId != 'personal' && column == BoardColumn.todo
        ? [card]
        : [],
    hasMore: false,
  );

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

  Future<void> open(WidgetTester tester, {bool confirm = true}) async {
    await tester.tap(find.byKey(const ValueKey('board-actions-card')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('board-note')));
    await tester.pumpAndSettle();
    if (confirm && find.text('Allow changes').evaluate().isNotEmpty) {
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
    }
  }

  testWidgets('note loading requires explicit consent and a native grant', (
    tester,
  ) async {
    setUpActions();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester, confirm: false);
    expect(profile.noteReads, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(native, isEmpty);
    grant = false;
    await open(tester);
    expect(profile.noteReads, isEmpty);
    expect(profile.noteWrites, isEmpty);
    expect(profile.boardCalls, isEmpty);
    expect(native.where((c) => c == 'authorizeProfileEditing'), hasLength(1));
  });

  testWidgets('a unified card edits only its literal scoped encrypted note', (
    tester,
  ) async {
    setUpActions();
    await tester.pumpWidget(app(accountId: null));
    await tester.pumpAndSettle();
    await open(tester);
    expect(profile.noteReads, [('work', 'archive', 'card')]);
    expect(find.text('Saved note'), findsOneWidget);
    const text = '  <script>literal</script>\n中文备注  ';
    await tester.enterText(find.byKey(const ValueKey('board-note-text')), text);
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('save-board-note')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('save-board-note')));
    await tester.pumpAndSettle();
    expect(profile.noteWrites, [('work', 'archive', 'card', text)]);
    expect(profile.boardCalls, isEmpty);
    expect(profile.calls, isEmpty);
    expect(find.text('Board updated.'), findsOneWidget);
    expect(find.byKey(const ValueKey('board-card-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('board-note-text')), findsNothing);
  });

  testWidgets(
    'unchanged and dirty cancellation do not save, empty text removes only the note',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('save-board-note')),
            )
            .onPressed,
        isNull,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('cancel-board-note')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cancel-board-note')));
      await tester.pumpAndSettle();
      expect(profile.noteWrites, isEmpty);
      await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('board-note-text')),
        'unsaved',
      );
      await tester.pump();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Discard note changes?'), findsOneWidget);
      await tester.tap(find.text('Keep editing'));
      await tester.pumpAndSettle();
      expect(find.text('unsaved'), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const ValueKey('cancel-board-note')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cancel-board-note')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(profile.noteWrites, isEmpty);
      await open(tester);
      await tester.enterText(find.byKey(const ValueKey('board-note-text')), '');
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('save-board-note')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('save-board-note')));
      await tester.pumpAndSettle();
      expect(profile.noteWrites.single.$4, '');
      expect(profile.boardCalls, isEmpty);
      expect(find.byKey(const ValueKey('board-card-card')), findsOneWidget);
    },
  );

  testWidgets(
    'failed loads expose no editor and failures preserve input for retry',
    (tester) async {
      setUpActions();
      profile.failNoteLoad = true;
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      expect(find.byKey(const ValueKey('board-note-text')), findsNothing);
      expect(find.textContaining('SECRET'), findsNothing);
      profile.failNoteLoad = false;
      await tester.tap(find.byKey(const ValueKey('retry-board-note')));
      await tester.pumpAndSettle();
      profile.failNoteSave = true;
      await tester.enterText(
        find.byKey(const ValueKey('board-note-text')),
        'keep this draft',
      );
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('save-board-note')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('save-board-note')));
      await tester.pumpAndSettle();
      expect(find.text('keep this draft'), findsOneWidget);
      expect(find.textContaining('SECRET'), findsNothing);
      expect(
        find.text('Could not save the note. Your text is kept; please retry.'),
        findsOneWidget,
      );
      profile.failNoteSave = false;
      await tester.ensureVisible(find.byKey(const ValueKey('save-board-note')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('save-board-note')));
      await tester.pumpAndSettle();
      expect(profile.noteWrites, hasLength(2));
      expect(profile.boardNote, 'keep this draft');
    },
  );

  testWidgets(
    'closed editor callbacks cannot reload or save discarded content',
    (tester) async {
      setUpActions();
      profile.failNoteLoad = true;
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      final retry = tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('retry-board-note')),
          )
          .onPressed!;
      await tester.ensureVisible(
        find.byKey(const ValueKey('cancel-board-note')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cancel-board-note')));
      await tester.pumpAndSettle();
      final reads = profile.noteReads.length;
      retry();
      await tester.pumpAndSettle();
      expect(profile.noteReads, hasLength(reads));
      profile.failNoteLoad = false;
      await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('board-note-text')),
        'discard this',
      );
      await tester.pump();
      final save = tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('save-board-note')),
          )
          .onPressed!;
      await tester.ensureVisible(
        find.byKey(const ValueKey('cancel-board-note')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cancel-board-note')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      save();
      await tester.pumpAndSettle();
      expect(profile.noteWrites, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('obsolete account scopes discard late loads and cannot save', (
    tester,
  ) async {
    setUpActions();
    profile.pendingNoteLoad = Completer<String?>();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester);
    await tester.pumpWidget(app(accountId: 'personal'));
    await tester.pumpAndSettle();
    profile.pendingNoteLoad!.complete('obsolete private note');
    await tester.pumpAndSettle();
    expect(find.text('obsolete private note'), findsNothing);
    expect(find.byKey(const ValueKey('board-note-text')), findsNothing);
    expect(profile.noteWrites, isEmpty);
    await tester.ensureVisible(find.byKey(const ValueKey('cancel-board-note')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cancel-board-note')));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'revoking editing clears the note and invalidates captured save callbacks',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('board-note-text')),
        'private draft',
      );
      await tester.pump();
      final save = tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('save-board-note')),
          )
          .onPressed!;
      actions.close();
      await tester.pumpAndSettle();
      save();
      await tester.pumpAndSettle();
      expect(profile.noteWrites, isEmpty);
      expect(find.text('private draft'), findsNothing);
      expect(find.text('Saved note'), findsNothing);
      expect(find.byKey(const ValueKey('save-board-note')), findsNothing);
      await tester.ensureVisible(
        find.byKey(const ValueKey('cancel-board-note')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cancel-board-note')));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'saving blocks duplicate actions and suppresses success after scope changes',
    (tester) async {
      setUpActions();
      profile.pendingNoteSave = Completer<void>();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('board-note-text')),
        'new note',
      );
      await tester.pump();
      final save = tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('save-board-note')),
          )
          .onPressed!;
      save();
      save();
      await tester.pumpAndSettle();
      expect(profile.noteWrites, hasLength(1));
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('cancel-board-note')),
            )
            .onPressed,
        isNull,
      );
      await tester.pumpWidget(app(accountId: 'personal'));
      await tester.pumpAndSettle();
      profile.pendingNoteSave!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Board updated.'), findsNothing);
      expect(find.byKey(const ValueKey('save-board-note')), findsNothing);
      await tester.ensureVisible(
        find.byKey(const ValueKey('cancel-board-note')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cancel-board-note')));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'controllers reject unauthorized scope and retain revoked readers and writers',
    (tester) async {
      setUpActions();
      Future<String?> read() => actions.getBoardNote(
        profileDirectory: '/fixture',
        accountId: 'work',
        folderId: 'archive',
        messageId: 'card',
      );
      Future<void> write() => actions.setBoardNote(
        profileDirectory: '/fixture',
        accountId: 'work',
        folderId: 'archive',
        messageId: 'card',
        note: 'literal',
      );
      await expectLater(read(), throwsStateError);
      await expectLater(write(), throwsStateError);
      expect(profile.noteReads, isEmpty);
      await actions.authorize(expectedDirectory: directory);
      await tester.pump();
      profile.pendingNoteLoad = Completer<String?>();
      final reading = expectLater(read(), throwsStateError);
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      profile.pendingNoteLoad!.complete('not returned');
      await reading;
      await tester.pump();
      expect(profile.disposals, 1);
      profile.pendingNoteLoad = null;
      await actions.authorize(expectedDirectory: directory);
      await tester.pump();
      profile.pendingNoteSave = Completer<void>();
      final writing = expectLater(write(), throwsStateError);
      await tester.pump();
      actions.close();
      expect(profile.disposals, 1);
      profile.pendingNoteSave!.complete();
      await writing;
      await tester.pump();
      expect(profile.disposals, 2);
      await actions.authorize(expectedDirectory: directory);
      directory = '/different';
      final reads = profile.noteReads.length;
      final writes = profile.noteWrites.length;
      await expectLater(read(), throwsStateError);
      await expectLater(write(), throwsStateError);
      expect(profile.noteReads, hasLength(reads));
      expect(profile.noteWrites, hasLength(writes));
    },
  );

  testWidgets(
    'Chinese dark large text keeps keyboard-scrolled note actions reachable',
    (tester) async {
      setUpActions();
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await actions.authorize(expectedDirectory: directory);
      await tester.pumpWidget(app(zh: true, scale: 3.2, keyboard: 250));
      await tester.pumpAndSettle();
      final cardAction = find.byKey(const ValueKey('board-actions-card'));
      await tester.ensureVisible(cardAction);
      await tester.pump();
      await tester.tap(cardAction, warnIfMissed: true);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('board-note')),
        warnIfMissed: true,
      );
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('board-note-text'));
      await tester.ensureVisible(input);
      await tester.pump();
      await tester.enterText(input, '备注\n第二行');
      await tester.pump();
      final save = find.byKey(const ValueKey('save-board-note'));
      await tester.ensureVisible(save);
      await tester.pump();
      await tester.tap(save, warnIfMissed: true);
      await tester.pumpAndSettle();
      expect(profile.noteWrites.single.$4, '备注\n第二行');
      expect(tester.takeException(), isNull);
    },
  );
}
