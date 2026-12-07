import 'test_lifecycle.dart';

import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_threads_page.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';

import 'mail_threads_test.dart' as fixture;
import 'support/reader_fixture.dart';

typedef _Loaders = ({
  LoadThreads threads,
  LoadThreadMessages messages,
  Future<String> Function() directory,
});

MailThread _thread(int index) => MailThread(
  threadId: 'conversation-$index',
  accountId: 'work',
  subject: 'Conversation $index',
  snippet: 'Stored conversation preview $index',
  lastDateSeconds: 1795680000 - index,
  messageCount: 3,
  unreadCount: 1,
  isStarred: false,
  participants: const ['sender@example.invalid'],
  hasAttachments: false,
);

MessagePreview _message(int index, {String? folder = 'sent'}) => MessagePreview(
  id: 'message-$index',
  accountId: 'work',
  readerFolderId: folder,
  subject: 'Conversation message $index',
  snippet: 'Stored body preview $index',
  fromAddress: 'sender@example.invalid',
  fromName: 'Sender',
  dateSeconds: 1795680000 - index,
  isRead: true,
  isStarred: false,
  hasAttachments: false,
);

void main() {
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);
  final navigator = GlobalKey<NavigatorState>();
  late ValueNotifier<bool> current;

  Future<ValueNotifier<_Loaders>> show(
    WidgetTester tester, {
    bool messagesOnly = false,
    LoadThreads? threads,
    LoadThreadMessages? messages,
    Future<String> Function()? directory,
    ValueChanged<MessagePreview>? open,
    void Function(MessagePreview, AdjacentMailboxMessage)? openInList,
    double scale = 1,
  }) async {
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    current = ValueNotifier(true);
    addTearDown(current.dispose);
    final loaders = ValueNotifier<_Loaders>((
      threads:
          threads ??
          ({
            required profileDir,
            required accountId,
            required folderId,
            required limit,
            required offset,
          }) async => MailThreadPage(
            accountId: accountId,
            folderId: folderId,
            threads: List.generate(3, _thread),
            hasMore: false,
          ),
      messages:
          messages ??
          ({
            required profileDir,
            required accountId,
            required folderId,
            required threadId,
            required limit,
            required offset,
          }) async => MessagePage(
            messages: [
              _message(0),
              _message(1, folder: 'inbox'),
              _message(2),
            ],
            hasMore: false,
          ),
      directory: directory ?? () async => '/fixture/profile',
    ));
    addTearDown(loaders.dispose);
    await tester.pumpWidget(
      CupertinoApp(
        navigatorKey: navigator,
        theme: const CupertinoThemeData(brightness: Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: CupertinoPageScaffold(
          child: CupertinoButton(
            onPressed: () => navigator.currentState!.push<void>(
              CupertinoPageRoute(
                builder: (_) => ValueListenableBuilder<_Loaders>(
                  valueListenable: loaders,
                  builder: (_, value, _) => MailThreadsPage(
                    directory: '/fixture/profile',
                    accountId: 'work',
                    folderId: 'inbox',
                    current: current,
                    isCurrent: () => true,
                    thread: messagesOnly ? fixture.thread : null,
                    loadThreads: value.threads,
                    loadMessages: value.messages,
                    loadDirectory: value.directory,
                    onOpenMessage: open ?? (_) {},
                    onOpenMessageInList: openInList,
                  ),
                ),
              ),
            ),
            child: const Text('Open conversations'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open conversations'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tester.pump();
    return loaders;
  }

  Future<void> key(WidgetTester tester, LogicalKeyboardKey value) async {
    await tester.sendKeyEvent(value);
    await tester.pumpAndSettle();
  }

  List<MailboxMessageRow> selected(WidgetTester tester) => tester
      .widgetList<MailboxMessageRow>(find.byType(MailboxMessageRow))
      .where((row) => row.keyboardSelected)
      .toList();

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('$platform opens the current conversation and scoped message', (
      tester,
    ) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      debugDefaultTargetPlatformOverride = platform;
      final requests = <String>[];
      final opened = <MessagePreview>[];
      await show(
        tester,
        open: opened.add,
        messages:
            ({
              required profileDir,
              required accountId,
              required folderId,
              required threadId,
              required limit,
              required offset,
            }) async {
              requests.add(threadId);
              return MessagePage(
                messages: [
                  _message(0),
                  _message(1, folder: 'archive'),
                ],
                hasMore: false,
              );
            },
      );
      await key(tester, LogicalKeyboardKey.keyK);
      await key(tester, LogicalKeyboardKey.keyK);
      expect(
        tester
                .getSemantics(
                  find.byKey(const ValueKey('thread-conversation-0')),
                )
                .getSemanticsData()
                .flagsCollection
                .isSelected ==
            Tristate.isTrue,
        isTrue,
      );
      await key(tester, LogicalKeyboardKey.keyJ);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(requests, ['conversation-1']);
      expect(find.byType(MailThreadsPage), findsOneWidget);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(selected(tester).single.message.id, 'message-1');
      await key(tester, LogicalKeyboardKey.enter);
      expect(opened.single.readerFolderId, 'archive');
      await key(tester, LogicalKeyboardKey.escape);
      expect(
        find.byKey(const ValueKey('thread-conversation-1')),
        findsOneWidget,
      );
      await key(tester, LogicalKeyboardKey.escape);
      expect(find.byType(MailThreadsPage), findsNothing);
      expect(find.text('Open conversations'), findsOneWidget);
    });
  }

  testWidgets('message sequence preserves folders and is revoked on refresh', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    late AdjacentMailboxMessage adjacent;
    await show(
      tester,
      messagesOnly: true,
      openInList: (_, next) => adjacent = next,
    );
    await key(tester, LogicalKeyboardKey.enter);
    final first = _message(0);
    final target = adjacent(first, 1)!;
    expect(target.folderId, 'inbox');
    expect(adjacent(target.message, -1)!.folderId, 'sent');
    expect(adjacent(first, -1), isNull);
    expect(adjacent(first, 0), isNull);
    expect(adjacent(_message(99), 1), isNull);
    expect(adjacent(_message(2), 1), isNull);
    await tester.tap(find.byKey(const ValueKey('refresh-mail-threads')));
    await tester.pumpAndSettle();
    expect(adjacent(first, 1), isNull);
    expect(selected(tester), isEmpty);
    await tester.pumpWidget(const SizedBox());
    expect(adjacent(first, 1), isNull);
  });

  testWidgets('explicit pagination retains selection and deduplicates rows', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final offsets = <int>[];
    await show(
      tester,
      messagesOnly: true,
      messages:
          ({
            required profileDir,
            required accountId,
            required folderId,
            required threadId,
            required limit,
            required offset,
          }) async {
            offsets.add(offset);
            return MessagePage(
              messages: offset == 0
                  ? [_message(0), _message(1)]
                  : [_message(1), _message(2)],
              hasMore: offset == 0,
            );
          },
    );
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.keyJ);
    expect(offsets, [0]);
    expect(selected(tester).single.message.id, 'message-1');
    final more = find.byKey(const ValueKey('load-more-threads'));
    await tester.ensureVisible(more);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(offsets, [0, 2]);
    expect(selected(tester).single.message.id, 'message-1');
    expect(
      find.byKey(const ValueKey('thread-message-message-1')),
      findsOneWidget,
    );
    await key(tester, LogicalKeyboardKey.keyJ);
    expect(selected(tester).single.message.id, 'message-2');
  });

  testWidgets('loader replacement ignores a late mismatching profile result', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final oldProfile = Completer<String>();
    final loaders = await show(tester, directory: () => oldProfile.future);
    final original = loaders.value;
    loaders.value = (
      threads: original.threads,
      messages: original.messages,
      directory: () async => '/fixture/profile',
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('thread-conversation-0')), findsOneWidget);
    oldProfile.complete('/fixture/obsolete');
    await tester.pumpAndSettle();
    expect(find.textContaining('original mailbox scope changed'), findsNothing);
    expect(find.byKey(const ValueKey('thread-conversation-0')), findsOneWidget);
  });

  testWidgets('a revoked scope still permits Escape but cannot open mail', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <MessagePreview>[];
    await show(tester, messagesOnly: true, open: opened.add);
    current.value = false;
    await tester.pumpAndSettle();
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened, isEmpty);
    await key(tester, LogicalKeyboardKey.escape);
    expect(find.byType(MailThreadsPage), findsNothing);
  });

  testWidgets('loading pages cannot open mail and can still return', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final pending = Completer<MessagePage>();
    final opened = <MessagePreview>[];
    await show(
      tester,
      messagesOnly: true,
      open: opened.add,
      messages: ({
        required profileDir,
        required accountId,
        required folderId,
        required threadId,
        required limit,
        required offset,
      }) => pending.future,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(opened, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 400));
    pending.complete(MessagePage(messages: [_message(0)], hasMore: false));
    await tester.pumpAndSettle();
    expect(find.byType(MailThreadsPage), findsNothing);
    expect(opened, isEmpty);
  });

  testWidgets('missing-folder pages fail without exposing errors', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <MessagePreview>[];
    await show(
      tester,
      messagesOnly: true,
      open: opened.add,
      messages:
          ({
            required profileDir,
            required accountId,
            required folderId,
            required threadId,
            required limit,
            required offset,
          }) async => MessagePage(
            messages: [_message(0, folder: null)],
            hasMore: false,
          ),
    );
    await tester.pumpAndSettle();
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.enter);
    expect(find.byType(MailboxMessageRow), findsNothing);
    expect(find.textContaining('scope changed'), findsNothing);
    expect(find.textContaining('Could not read conversations'), findsOneWidget);
    expect(opened, isEmpty);
  });

  testWidgets('held, modified, inactive and covered keys cannot open mail', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <MessagePreview>[];
    await show(tester, messagesOnly: true, open: opened.add);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyJ);
    await tester.pumpAndSettle();
    expect(selected(tester).single.message.id, 'message-0');
    for (final modifier in [
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.metaLeft,
      LogicalKeyboardKey.altLeft,
      LogicalKeyboardKey.shiftLeft,
    ]) {
      await tester.sendKeyDownEvent(modifier);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(modifier);
    }
    expect(selected(tester).single.message.id, 'message-0');
    tester.binding.setTestLifecycleState(AppLifecycleState.inactive);
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.enter);
    tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
    unawaited(
      navigator.currentState!.push<void>(
        CupertinoPageRoute(
          builder: (_) => const CupertinoPageScaffold(
            child: CupertinoTextField(autofocus: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened, isEmpty);
    expect(find.byType(CupertinoTextField), findsOneWidget);
  });

  testWidgets('native row focus and toolbar Enter keep their own actions', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    var loads = 0;
    final opened = <MessagePreview>[];
    await show(
      tester,
      messagesOnly: true,
      open: opened.add,
      messages:
          ({
            required profileDir,
            required accountId,
            required folderId,
            required threadId,
            required limit,
            required offset,
          }) async {
            loads++;
            return MessagePage(
              messages: [_message(0), _message(1)],
              hasMore: false,
            );
          },
    );
    for (
      var attempt = 0;
      attempt < 20 &&
          !selected(tester).any((row) => row.message.id == 'message-1');
      attempt++
    ) {
      await key(tester, LogicalKeyboardKey.tab);
    }
    expect(selected(tester).single.message.id, 'message-1');
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened.single.id, 'message-1');
    final refresh = find.byKey(const ValueKey('refresh-mail-threads'));
    Focus.of(
      tester.element(find.descendant(of: refresh, matching: find.byType(Text))),
    ).requestFocus();
    await tester.pump();
    await key(tester, LogicalKeyboardKey.enter);
    expect(loads, 2);
    expect(opened.length, 1);
    expect(selected(tester), isEmpty);
  });

  testWidgets('lazy large-text conversation rows reveal without pagination', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    var loads = 0;
    await show(
      tester,
      scale: 2.8,
      threads:
          ({
            required profileDir,
            required accountId,
            required folderId,
            required limit,
            required offset,
          }) async {
            loads++;
            return MailThreadPage(
              accountId: accountId,
              folderId: folderId,
              threads: List.generate(100, _thread),
              hasMore: true,
            );
          },
    );
    await tester.pumpAndSettle();
    for (var index = 0; index < 45; index++) {
      await key(tester, LogicalKeyboardKey.keyJ);
    }
    final target = find.byKey(const ValueKey('thread-conversation-44'));
    expect(target, findsOneWidget);
    expect(tester.getRect(target).top, lessThan(900));
    for (var index = 0; index < 45; index++) {
      await key(tester, LogicalKeyboardKey.keyK);
    }
    expect(find.byKey(const ValueKey('thread-conversation-0')), findsOneWidget);
    expect(loads, 1);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('$platform keeps pointer-only thread opening', (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      debugDefaultTargetPlatformOverride = platform;
      final opened = <MessagePreview>[];
      await show(
        tester,
        messagesOnly: true,
        open: opened.add,
        openInList: (_, _) => fail('Mobile uses the original pointer callback'),
      );
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyK);
      expect(selected(tester), isEmpty);
      expect(opened, isEmpty);
      final first = find.byKey(const ValueKey('thread-message-message-0'));
      await tester.ensureVisible(first);
      await tester.tap(first);
      await tester.pumpAndSettle();
      expect(opened.single.id, 'message-0');
    });
  }

  testWidgets(
    'the shell reader callback retains the original conversation route',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final details = <(String, String?, String)>[];
      var loads = 0;
      await tester.pumpWidget(
        PebbleApp(
          loadSyncAccounts: () async =>
              (directory: '/fixture/profile', accounts: [readerAccount]),
          loadFolders: (_) async => [],
          loadMessages: ({accountId, folderId, required offset}) async =>
              const MessagePage(messages: [], hasMore: false),
          loadMessageDetail:
              ({
                required accountId,
                folderId,
                required messageId,
                required privacyMode,
              }) async {
                details.add((accountId, folderId, messageId));
                return readerDetail(
                  id: messageId,
                  accountId: accountId,
                  folderId: folderId,
                );
              },
        ),
      );
      await tester.pumpAndSettle();
      final mailbox = tester.widget<MailboxPage>(find.byType(MailboxPage));
      final scope = ValueNotifier(true);
      addTearDown(scope.dispose);
      unawaited(
        Navigator.of(
          tester.element(find.byType(MailboxPage)),
          rootNavigator: true,
        ).push<void>(
          CupertinoPageRoute(
            builder: (_) => MailThreadsPage(
              directory: '/fixture/profile',
              accountId: 'work',
              folderId: 'inbox',
              thread: fixture.thread,
              current: scope,
              isCurrent: () => true,
              loadDirectory: () async => '/fixture/profile',
              loadMessages:
                  ({
                    required profileDir,
                    required accountId,
                    required folderId,
                    required threadId,
                    required limit,
                    required offset,
                  }) async {
                    loads++;
                    return MessagePage(
                      messages: [
                        _message(0),
                        _message(1, folder: 'inbox'),
                      ],
                      hasMore: true,
                    );
                  },
              onOpenMessage: mailbox.onOpenThreadMessage!,
              onOpenMessageInList: mailbox.onOpenThreadMessageInList,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await key(tester, LogicalKeyboardKey.enter);
      expect(details, [('work', 'sent', 'message-0')]);
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(details.last, ('work', 'inbox', 'message-1'));
      expect(find.byType(MessageDetailPage), findsOneWidget);
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(details.length, 2);
      await key(tester, LogicalKeyboardKey.escape);
      expect(find.byType(MessageDetailPage), findsNothing);
      expect(selected(tester).single.message.id, 'message-1');
      expect(loads, 1);
      await key(tester, LogicalKeyboardKey.escape);
      expect(find.byType(MailThreadsPage), findsNothing);
    },
  );
}
