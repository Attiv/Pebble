import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/message_html_view.dart';
import 'package:pebble/rust_api.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;
import 'mailbox_test.dart' as fixture;
import 'support/reader_fixture.dart';
import 'support/webview_fixture.dart';

void main() {
  const channel = MethodChannel('pebble/test-reader-board-note');
  late FakeWritableProfile profile;
  late ProfileMailActions actions;
  late FakeWebViewPlatform platform;
  late String directory;
  late List<String> native;
  var grant = true;
  var detailLoads = 0;

  void setUpActions() {
    profile = FakeWritableProfile();
    directory = '/fixture';
    native = [];
    grant = true;
    detailLoads = 0;
    platform = FakeWebViewPlatform();
    WebViewPlatform.instance = platform;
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

  Future<MessageDetail?> loadDetail({
    required String accountId,
    String? folderId,
    required String messageId,
    required MessagePrivacyMode privacyMode,
  }) async {
    detailLoads++;
    return readerDetail(
      accountId: accountId,
      folderId: folderId,
      id: messageId,
      attachments: const [],
    );
  }

  Widget app({
    String accountId = 'work',
    String? folderId = 'archive',
    String messageId = 'message',
    String? path = '/fixture',
    bool hasWriter = true,
    bool chinese = false,
    double scale = 1,
    double keyboard = 0,
  }) => CupertinoApp(
    locale: Locale(chinese ? 'zh' : 'en'),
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
    home: MessageDetailPage(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      loadMessageDetail: loadDetail,
      boardProfileDirectory: path,
      boardActions: hasWriter ? actions : null,
    ),
  );

  final entry = find.byKey(const ValueKey('message-edit-board-note'));
  final input = find.byKey(const ValueKey('board-note-text'));
  final save = find.byKey(const ValueKey('save-board-note'));
  final cancel = find.byKey(const ValueKey('cancel-board-note'));

  Future<void> open(WidgetTester tester, {bool confirm = true}) async {
    await tester.ensureVisible(entry);
    await tester.pump();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    if (confirm && find.text('Allow changes').evaluate().isNotEmpty) {
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
    }
  }

  testWidgets('reading a note requires consent and a native writer grant', (
    tester,
  ) async {
    setUpActions();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(profile.noteReads, isEmpty);
    await open(tester, confirm: false);
    expect(find.text('Allow editing board notes?'), findsOneWidget);
    expect(profile.noteReads, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(native, isEmpty);
    grant = false;
    await open(tester);
    expect(profile.noteReads, isEmpty);
    expect(profile.noteWrites, isEmpty);
    expect(input, findsNothing);
  });

  for (final missing in ['folder', 'profile', 'writer']) {
    testWidgets('a missing $missing hides the reader note entry', (
      tester,
    ) async {
      setUpActions();
      await tester.pumpWidget(
        app(
          folderId: missing == 'folder' ? null : 'archive',
          path: missing == 'profile' ? null : '/fixture',
          hasWriter: missing != 'writer',
        ),
      );
      await tester.pumpAndSettle();
      expect(entry, findsNothing);
      expect(profile.noteReads, isEmpty);
      expect(native, isEmpty);
    });
  }

  testWidgets(
    'literal notes leave card membership, native body and consent alone',
    (tester) async {
      setUpActions();
      profile.boardNote = null;
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      final privacy = find.byKey(const ValueKey('message-privacy'));
      await tester.ensureVisible(privacy);
      await tester.pump();
      await tester.tap(privacy);
      await tester.pumpAndSettle();
      final images = find.byKey(const ValueKey('toggle-message-images'));
      await tester.ensureVisible(images);
      await tester.pump();
      await tester.tap(images);
      await tester.pumpAndSettle();
      // The restored reader toolbar makes the header column taller, so
      // the lazily laid-out body sliver must be scrolled into view first.
      await tester.scrollUntilVisible(find.byType(MessageHtmlView), 100);
      final body = tester.state(find.byType(MessageHtmlView));
      final controllers = List.of(platform.controllers);
      final controller = controllers.last;
      final before = List.of(controller.calls);
      final loads = detailLoads;
      await open(tester);
      expect(profile.noteReads, [('work', 'archive', 'message')]);
      const note = '  <script>literal</script>\n中文备注  ';
      await tester.enterText(input, note);
      await tester.pump();
      await tester.ensureVisible(save);
      await tester.pump();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(profile.noteWrites, [('work', 'archive', 'message', note)]);
      expect(profile.boardCalls, isEmpty);
      expect(profile.calls, isEmpty);
      expect(profile.moveCalls, isEmpty);
      expect(tester.state(find.byType(MessageHtmlView)), same(body));
      expect(platform.controllers, controllers);
      expect(platform.controllers.last, same(controller));
      expect(controller.calls, before);
      expect(detailLoads, loads);
      expect(find.text('Images allowed for this reading'), findsOneWidget);
      expect(find.text('Board updated.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unchanged, discarded and empty notes preserve the message and card',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      expect(tester.widget<CupertinoButton>(save).onPressed, isNull);
      await tester.ensureVisible(cancel);
      await tester.pump();
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      await open(tester);
      await tester.enterText(input, 'unsaved');
      await tester.pump();
      await tester.ensureVisible(cancel);
      await tester.pump();
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep editing'));
      await tester.pumpAndSettle();
      expect(find.text('unsaved'), findsOneWidget);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(profile.noteWrites, isEmpty);
      await open(tester);
      await tester.enterText(input, '');
      await tester.pump();
      await tester.ensureVisible(save);
      await tester.pump();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(profile.noteWrites.single, ('work', 'archive', 'message', ''));
      expect(profile.boardCalls, isEmpty);
      expect(profile.calls, isEmpty);
    },
  );

  testWidgets('redacted read/save errors retry without losing note input', (
    tester,
  ) async {
    setUpActions();
    profile.failNoteLoad = true;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await open(tester);
    expect(input, findsNothing);
    expect(find.textContaining('SECRET'), findsNothing);
    profile.failNoteLoad = false;
    await tester.tap(find.byKey(const ValueKey('retry-board-note')));
    await tester.pumpAndSettle();
    await tester.enterText(input, 'retained draft');
    await tester.pump();
    profile.failNoteSave = true;
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.text('retained draft'), findsOneWidget);
    expect(find.textContaining('Your text is kept'), findsOneWidget);
    expect(find.textContaining('SECRET'), findsNothing);
    profile.failNoteSave = false;
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(profile.noteWrites, hasLength(2));
    expect(profile.noteWrites.last.$4, 'retained draft');
    expect(profile.boardCalls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final scope in ['account', 'folder', 'message', 'profile']) {
    testWidgets('changing $scope rejects late note reads and stale saves', (
      tester,
    ) async {
      setUpActions();
      profile.pendingNoteLoad = Completer<String?>();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      expect(profile.noteReads, hasLength(1));
      await tester.pumpWidget(
        app(
          accountId: scope == 'account' ? 'personal' : 'work',
          folderId: scope == 'folder' ? 'inbox' : 'archive',
          messageId: scope == 'message' ? 'other' : 'message',
          path: scope == 'profile' ? '/other-profile' : '/fixture',
        ),
      );
      await tester.pumpAndSettle();
      profile.pendingNoteLoad!.complete('STALE PRIVATE NOTE');
      await tester.pumpAndSettle();
      expect(input, findsNothing);
      expect(save, findsNothing);
      expect(find.text('STALE PRIVATE NOTE'), findsNothing);
      expect(profile.noteWrites, isEmpty);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'old reader entry callbacks cannot open a different message or disposed reader',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      final callback = tester.widget<CupertinoButton>(entry).onPressed!;
      await tester.pumpWidget(app(messageId: 'other'));
      await tester.pumpAndSettle();
      callback();
      await tester.pumpAndSettle();
      expect(profile.noteReads, isEmpty);
      expect(native, isEmpty);
      await tester.pumpWidget(const SizedBox());
      callback();
      await tester.pumpAndSettle();
      expect(profile.noteReads, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'changed profiles reject reads before dispatch to the saved writer',
    (tester) async {
      setUpActions();
      await actions.authorize(expectedDirectory: directory);
      directory = '/different';
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      expect(profile.noteReads, isEmpty);
      expect(input, findsNothing);
      expect(
        find.textContaining('editing session is unavailable'),
        findsOneWidget,
      );
      expect(find.textContaining('different'), findsNothing);
      expect(profile.boardCalls, isEmpty);
    },
  );

  testWidgets(
    'revocation retains an in-flight writer and rejects duplicate or closed saves',
    (tester) async {
      setUpActions();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await open(tester);
      await tester.enterText(input, 'pending note');
      await tester.pump();
      await tester.ensureVisible(save);
      await tester.pump();
      final callback = tester.widget<CupertinoButton>(save).onPressed!;
      profile.pendingNoteSave = Completer<void>();
      callback();
      callback();
      await tester.pumpAndSettle();
      expect(profile.noteWrites, hasLength(1));
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('message-toggle-read')),
            )
            .onPressed,
        isNull,
      );
      actions.close();
      await tester.pumpAndSettle();
      expect(profile.disposals, 0);
      expect(native, isNot(contains('releaseProfileEditing')));
      expect(input, findsNothing);
      profile.pendingNoteSave!.complete();
      await tester.pumpAndSettle();
      expect(profile.disposals, 1);
      expect(native, contains('releaseProfileEditing'));
      expect(find.text('Board updated.'), findsNothing);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      callback();
      await tester.pumpAndSettle();
      expect(profile.noteWrites, hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Chinese dark large text keeps the shared note editor reachable',
    (tester) async {
      setUpActions();
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await actions.authorize(expectedDirectory: directory);
      await tester.pumpWidget(app(chinese: true, scale: 3.2, keyboard: 250));
      await tester.pumpAndSettle();
      await open(tester);
      await tester.ensureVisible(input);
      await tester.pump();
      await tester.enterText(input, '中文看板备注');
      await tester.pump();
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      expect(save.hitTestable(), findsOneWidget);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(profile.noteWrites.single.$4, '中文看板备注');
      expect(profile.boardCalls, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the unified board reader reuses the shell writer and concrete folder',
    (tester) async {
      setUpActions();
      tester.view.physicalSize = const Size(390, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const message = MessagePreview(
        id: 'message',
        accountId: 'work',
        readerFolderId: 'archive',
        subject: 'Scoped board reader',
        snippet: '',
        fromAddress: 'sender@example.invalid',
        fromName: 'Sender',
        dateSeconds: 1795680000,
        isRead: false,
        isStarred: false,
        hasAttachments: false,
      );
      await tester.pumpWidget(
        PebbleApp(
          syncActions: actions,
          loadSyncAccounts: () async => (
            directory: directory,
            accounts: [fixture.work, fixture.personal],
          ),
          loadFolders: fixture.folders,
          loadMessages: fixture.messages,
          loadMessageDetail: loadDetail,
          loadBoard:
              ({required accountId, required column, required offset}) async =>
                  MessagePage(
                    messages: column == BoardColumn.todo ? [message] : [],
                    hasMore: false,
                  ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Board'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('board-card-message')));
      await tester.pumpAndSettle();
      await open(tester);
      expect(profile.noteReads, [('work', 'archive', 'message')]);
      expect(actions.authorized, isTrue);
      await tester.enterText(input, 'from unified reader');
      await tester.pump();
      await tester.ensureVisible(save);
      await tester.pump();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(profile.noteWrites.single, (
        'work',
        'archive',
        'message',
        'from unified reader',
      ));
      expect(profile.boardCalls, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
}
