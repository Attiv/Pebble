/// Batch mail operations; port of
/// crates/pebble-mail/src/session/batch.rs. A thin composition
/// over the session's single-message mutations: every scope is
/// validated up front, then each message is applied independently
/// and lands in exactly one of completed / queued / failed.
library;

import 'flags.dart';
import 'raw_message.dart';
import 'session.dart';
import 'store_write.dart';

enum BatchAction { read, unread, star, unstar, archive, delete }

class BatchResult {
  BatchResult({
    required this.completed,
    required this.queued,
    required this.failed,
    required this.unreadCount,
  });

  final List<String> completed;
  final List<String> queued;
  final List<String> failed;
  final int unreadCount;
}

class BatchService {
  BatchService(this.session);

  final MailSession session;

  PebbleStoreWriter get _store => session.store;

  Future<BatchResult> batchMail(
    List<MessageWriteScope> scopes,
    BatchAction action,
  ) async {
    final ids = <String>{};
    if (scopes.isEmpty ||
        scopes.length > 1000 ||
        scopes.any((scope) => !ids.add(scope.messageId))) {
      throw MailValidationError('Select between 1 and 1000 distinct messages');
    }
    for (final scope in scopes) {
      resolveMessageWriteScope(_store, scope);
    }
    final completed = <String>[];
    final queued = <String>[];
    final failed = <String>[];
    for (final scope in scopes) {
      final id = scope.messageId;
      try {
        final wasQueued = switch (action) {
          BatchAction.read =>
            (await session.updateFlags(scope, isRead: true)).queued,
          BatchAction.unread =>
            (await session.updateFlags(scope, isRead: false)).queued,
          BatchAction.star =>
            (await session.updateFlags(scope, isStarred: true)).queued,
          BatchAction.unstar =>
            (await session.updateFlags(scope, isStarred: false)).queued,
          BatchAction.archive => await _archive(scope),
          BatchAction.delete =>
            (await session.deleteMessage(scope)).queued,
        };
        (wasQueued ? queued : completed).add(id);
      } catch (_) {
        failed.add(id);
      }
    }
    return BatchResult(
      completed: completed,
      queued: queued,
      failed: failed,
      unreadCount: session.unreadCount(),
    );
  }

  Future<bool> _archive(MessageWriteScope scope) async {
    final (_, folder, _) = resolveMessageWriteScope(_store, scope);
    if (folder.role == 'archive') return false;
    return (await session.archiveOrRestore(scope)).queued;
  }

  /// mark_all_read: every unread message of one account (or all
  /// accounts), applied in chunks of 1000 through batchMail.
  Future<BatchResult> markAllRead({String? accountId}) async {
    final accountIds = _store.listAccountIds();
    if (accountId != null && !accountIds.contains(accountId)) {
      throw MailValidationError('The selected mailbox is unavailable');
    }
    final scopes = <MessageWriteScope>[];
    for (final id in accountIds) {
      if (accountId != null && id != accountId) continue;
      for (final ref in _store.listUnreadMessageRefs(id)) {
        scopes.add(MessageWriteScope(
          accountId: id,
          folderId: ref.folderId,
          messageId: ref.messageId,
        ));
      }
    }
    final completed = <String>[];
    final queued = <String>[];
    final failed = <String>[];
    for (var start = 0; start < scopes.length; start += 1000) {
      final end = start + 1000 > scopes.length ? scopes.length : start + 1000;
      final change = await batchMail(scopes.sublist(start, end), BatchAction.read);
      completed.addAll(change.completed);
      queued.addAll(change.queued);
      failed.addAll(change.failed);
    }
    return BatchResult(
      completed: completed,
      queued: queued,
      failed: failed,
      unreadCount: session.unreadCount(),
    );
  }
}
