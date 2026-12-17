// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import 'dart:async';
import '../ios_profile_read.dart';

import '../platform_types.dart';
import '../../core/platform_services.dart';
import '../../core/profile_queries.dart';
import '../../core/store.dart';
import '../mapping.dart';
import '../profile_reads.dart';
import '../api.dart';

Future<MailThreadPage> listThreadsFromProfile({
  required String profileDir,
  String? accountId,
  String? folderId,
  required int limit,
  required int offset,
}) => runProfileRead(profileDir, () async {
  if (limit < 1 || limit > 100) {
    throw 'Thread page size must be between 1 and 100';
  }
  if (folderId != null && accountId == null) {
    throw 'A folder requires a mailbox account';
  }
  final store = openProfileStoreReadOnly(profileDir);
  final queries = openCompanionQueries(profileDir, store);
  try {
    final folderIds = <String>[];
    if (accountId != null) {
      folderIds.addAll(visibleFolderIds(store, accountId, folderId));
    } else {
      for (final account in store.listAccounts()) {
        folderIds.addAll(visibleFolderIds(store, account.id, null));
      }
    }
    final List<ThreadSummaryRow> rows;
    try {
      rows = queries.threadsByFolders(folderIds, limit + 1, offset);
    } catch (_) {
      throw 'Existing conversations could not be read';
    }
    if (accountId != null && rows.any((row) => row.accountId != accountId)) {
      throw 'Conversation scope changed';
    }
    final hasMore = rows.length > limit;
    final page = hasMore ? rows.sublist(0, limit) : rows;
    return MailThreadPage(
      accountId: accountId,
      folderId: folderId,
      hasMore: hasMore,
      threads: [
        for (final row in page)
          MailThread(
            threadId: row.threadId,
            accountId: row.accountId,
            subject: row.subject,
            snippet: row.snippet,
            lastDateSeconds: row.lastDate,
            messageCount: row.messageCount,
            unreadCount: row.unreadCount,
            isStarred: row.isStarred,
            participants: row.participants,
            hasAttachments: row.hasAttachments,
          ),
      ],
    );
  } finally {
    queries.close();
    store.close();
  }
});

Future<MessagePage> listThreadMessagesFromProfile({
  required String profileDir,
  required String accountId,
  String? folderId,
  required String threadId,
  required int limit,
  required int offset,
}) => runProfileRead(profileDir, () async {
  return _threadMessagePage(
    profileDir, accountId, threadId, limit, offset,
    (store) => visibleFolderIds(store, accountId, folderId),
  );
});

/// The legacy whole-thread scope used by the unified presentation: every
/// folder of the thread's own account, so replies filed outside the
/// inbox (for example in Sent) stay part of the conversation. The
/// account scope itself is unchanged.
Future<MessagePage> listFullThreadMessagesFromProfile({
  required String profileDir,
  required String accountId,
  required String threadId,
  required int limit,
  required int offset,
}) => runProfileRead(profileDir, () async {
  return _threadMessagePage(
    profileDir, accountId, threadId, limit, offset,
    (store) => [
      for (final folder in readFolderSummaries(store, accountId)) folder.id,
    ],
  );
});

class MailThread {
  final String threadId;
  final String accountId;
  final String subject;
  final String snippet;
  final PlatformInt64 lastDateSeconds;
  final int messageCount;
  final int unreadCount;
  final bool isStarred;
  final List<String> participants;
  final bool hasAttachments;

  const MailThread({
    required this.threadId,
    required this.accountId,
    required this.subject,
    required this.snippet,
    required this.lastDateSeconds,
    required this.messageCount,
    required this.unreadCount,
    required this.isStarred,
    required this.participants,
    required this.hasAttachments,
  });

  @override
  int get hashCode =>
      threadId.hashCode ^
      accountId.hashCode ^
      subject.hashCode ^
      snippet.hashCode ^
      lastDateSeconds.hashCode ^
      messageCount.hashCode ^
      unreadCount.hashCode ^
      isStarred.hashCode ^
      participants.hashCode ^
      hasAttachments.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailThread &&
          runtimeType == other.runtimeType &&
          threadId == other.threadId &&
          accountId == other.accountId &&
          subject == other.subject &&
          snippet == other.snippet &&
          lastDateSeconds == other.lastDateSeconds &&
          messageCount == other.messageCount &&
          unreadCount == other.unreadCount &&
          isStarred == other.isStarred &&
          participants == other.participants &&
          hasAttachments == other.hasAttachments;
}

class MailThreadPage {
  final String? accountId;
  final String? folderId;
  final List<MailThread> threads;
  final bool hasMore;

  const MailThreadPage({
    this.accountId,
    this.folderId,
    required this.threads,
    required this.hasMore,
  });

  @override
  int get hashCode =>
      accountId.hashCode ^
      folderId.hashCode ^
      threads.hashCode ^
      hasMore.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailThreadPage &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          folderId == other.folderId &&
          threads == other.threads &&
          hasMore == other.hasMore;
}

Future<MessagePage> _threadMessagePage(
  String profileDir,
  String accountId,
  String threadId,
  int limit,
  int offset,
  List<String> Function(PebbleStore) visible,
) async {
  if (limit < 1 || limit > 100 || threadId.isEmpty || threadId.length > 4096) {
    throw 'Invalid conversation page';
  }
  final store = openProfileStoreReadOnly(profileDir);
  final queries = openCompanionQueries(profileDir, store);
  try {
    final visibleIds = visible(store);
    final List<MessageSummaryRow> rows;
    try {
      rows = queries.threadSummariesScoped(
        accountId, threadId, visibleIds, limit + 1, offset,
      );
    } catch (_) {
      throw 'Existing conversation messages could not be read';
    }
    return savedMessagePage(queries, store, rows, limit);
  } finally {
    queries.close();
    store.close();
  }
}
