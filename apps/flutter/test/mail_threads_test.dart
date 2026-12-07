import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_threads_page.dart';
import 'package:pebble/rust_api.dart';

const thread = MailThread(
  threadId: 'conversation',
  accountId: 'work',
  subject: 'Thread subject',
  snippet: 'Thread snippet',
  lastDateSeconds: 1,
  messageCount: 2,
  unreadCount: 1,
  isStarred: true,
  participants: ['sender@example.invalid'],
  hasAttachments: true,
);
const message = MessagePreview(
  id: 'message',
  accountId: 'work',
  readerFolderId: 'sent',
  subject: 'Reply in Sent',
  snippet: 'Reply preview',
  fromAddress: 'sender@example.invalid',
  fromName: 'Sender',
  dateSeconds: 1,
  isRead: true,
  isStarred: false,
  hasAttachments: false,
);
const latestMessage = MessagePreview(
  id: 'message-2',
  accountId: 'work',
  readerFolderId: 'inbox',
  subject: 'Latest reply',
  snippet: 'Latest preview',
  fromAddress: 'sender@example.invalid',
  fromName: 'Sender',
  dateSeconds: 2,
  isRead: false,
  isStarred: false,
  hasAttachments: false,
);

MessageDetail inlineDetail(String id) => MessageDetail(
  id: id,
  accountId: 'work',
  folderId: 'inbox',
  isArchived: false,
  isTrashed: false,
  threadId: 'conversation',
  subject: 'Thread subject',
  fromAddress: 'sender@example.invalid',
  fromName: 'Sender',
  toList: const [],
  ccList: const [],
  bccList: const [],
  bodyHtml: '<p>Inline body</p>',
  dateSeconds: 2,
  isRead: true,
  isStarred: false,
  hasAttachments: false,
  attachments: const [],
  trackersBlocked: const [],
  imagesBlocked: 0,
);

void main() {
  testWidgets(
    'opens a paginated conversation and forwards the scoped reader context',
    (tester) async {
      final current = ValueNotifier(true);
      final opened = <MessagePreview>[];
      final calls = <(String, String, String?, String, int)>[];
      await tester.pumpWidget(
        CupertinoApp(
          home: MailThreadsPage(
            directory: '/fixture/profile',
            accountId: 'work',
            folderId: 'inbox',
            current: current,
            isCurrent: () => true,
            onOpenMessage: opened.add,
            loadDirectory: () async => '/fixture/profile',
            loadThreads:
                ({
                  required profileDir,
                  required accountId,
                  required folderId,
                  required limit,
                  required offset,
                }) async => const MailThreadPage(
                  accountId: 'work',
                  folderId: 'inbox',
                  threads: [thread],
                  hasMore: false,
                ),
            loadMessages:
                ({
                  required profileDir,
                  required accountId,
                  required folderId,
                  required threadId,
                  required limit,
                  required offset,
                }) async {
                  calls.add((
                    profileDir,
                    accountId,
                    folderId,
                    threadId,
                    offset,
                  ));
                  return const MessagePage(messages: [message], hasMore: false);
                },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('thread-conversation')));
      await tester.pumpAndSettle();
      expect(calls, [('/fixture/profile', 'work', 'inbox', 'conversation', 0)]);
      await tester.tap(find.text('Reply in Sent'));
      expect(opened.single.readerFolderId, 'sent');
      current.value = false;
      await tester.pump();
      expect(find.text('Reply in Sent'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      current.dispose();
    },
  );

  testWidgets(
    'profile changes prevent dispatch and keep raw errors out of the page',
    (tester) async {
      final current = ValueNotifier(true);
      var called = false;
      await tester.pumpWidget(
        CupertinoApp(
          home: MailThreadsPage(
            directory: '/fixture/profile',
            accountId: 'work',
            folderId: null,
            current: current,
            isCurrent: () => true,
            onOpenMessage: (_) {},
            loadDirectory: () async => '/fixture/other',
            loadThreads:
                ({
                  required profileDir,
                  required accountId,
                  required folderId,
                  required limit,
                  required offset,
                }) async {
                  called = true;
                  throw StateError('SECRET-RAW-FAILURE');
                },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(called, isFalse);
      expect(
        find.textContaining('original mailbox scope changed'),
        findsOneWidget,
      );
      expect(find.textContaining('SECRET'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      current.dispose();
    },
  );

  testWidgets(
    'unified list spans accounts and opens the whole thread of its own account',
    (tester) async {
      final current = ValueNotifier(true);
      final fullCalls = <(String, String, String, int)>[];
      var anchoredCalls = 0;
      await tester.pumpWidget(
        CupertinoApp(
          home: MailThreadsPage(
            directory: '/fixture/profile',
            accountId: null,
            folderId: null,
            current: current,
            isCurrent: () => true,
            onOpenMessage: (_) {},
            loadDirectory: () async => '/fixture/profile',
            loadThreads:
                ({
                  required profileDir,
                  required accountId,
                  required folderId,
                  required limit,
                  required offset,
                }) async {
                  expect(accountId, isNull);
                  return const MailThreadPage(
                    accountId: null,
                    folderId: null,
                    threads: [thread],
                    hasMore: false,
                  );
                },
            loadMessages:
                ({
                  required profileDir,
                  required accountId,
                  required folderId,
                  required threadId,
                  required limit,
                  required offset,
                }) async {
                  anchoredCalls++;
                  return const MessagePage(messages: [], hasMore: false);
                },
            loadFullMessages:
                ({
                  required profileDir,
                  required accountId,
                  required threadId,
                  required limit,
                  required offset,
                }) async {
                  fullCalls.add((profileDir, accountId, threadId, offset));
                  return const MessagePage(messages: [message], hasMore: false);
                },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('thread-conversation')));
      await tester.pumpAndSettle();
      expect(anchoredCalls, 0);
      expect(fullCalls, [('/fixture/profile', 'work', 'conversation', 0)]);
      expect(find.text('Reply in Sent'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      current.dispose();
    },
  );

  testWidgets(
    'inline expansion loads the latest message first and toggles per message',
    (tester) async {
      final current = ValueNotifier(true);
      final detailCalls = <(String, String?, String)>[];
      await tester.pumpWidget(
        CupertinoApp(
          home: MailThreadsPage(
            directory: '/fixture/profile',
            accountId: 'work',
            folderId: 'inbox',
            current: current,
            isCurrent: () => true,
            onOpenMessage: (_) {},
            thread: thread,
            loadDirectory: () async => '/fixture/profile',
            loadMessages:
                ({
                  required profileDir,
                  required accountId,
                  required folderId,
                  required threadId,
                  required limit,
                  required offset,
                }) async => const MessagePage(
                  messages: [message, latestMessage],
                  hasMore: false,
                ),
            loadInlineDetail:
                ({
                  required accountId,
                  folderId,
                  required messageId,
                  required privacyMode,
                }) async {
                  detailCalls.add((accountId, folderId, messageId));
                  return inlineDetail(messageId);
                },
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Only the latest message is expanded and loaded automatically.
      expect(detailCalls, [('work', 'inbox', 'message-2')]);
      expect(
        find.byKey(const ValueKey('thread-inline-body-message-2')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('thread-inline-body-message')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('thread-inline-message')));
      await tester.pumpAndSettle();
      expect(detailCalls, [
        ('work', 'inbox', 'message-2'),
        ('work', 'sent', 'message'),
      ]);
      expect(
        find.byKey(const ValueKey('thread-inline-body-message')),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      current.dispose();
    },
  );
}
