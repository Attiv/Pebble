/// Batch mail operations; port of
/// crates/pebble-mail/src/session/batch.rs. A thin composition
/// over the session's single-message mutations: every scope is
/// validated up front, then each message is applied independently
/// and lands in exactly one of completed / queued / failed.
library;

import 'flags.dart';
import 'gmail_provider.dart';
import 'imap_provider.dart';
import 'pending_remote.dart';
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
          BatchAction.read => (await session.updateFlags(
            scope,
            isRead: true,
          )).queued,
          BatchAction.unread => (await session.updateFlags(
            scope,
            isRead: false,
          )).queued,
          BatchAction.star => (await session.updateFlags(
            scope,
            isStarred: true,
          )).queued,
          BatchAction.unstar => (await session.updateFlags(
            scope,
            isStarred: false,
          )).queued,
          BatchAction.archive => await _archive(scope),
          BatchAction.delete => (await session.deleteMessage(scope)).queued,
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

  /// Bulk read uses a frozen snapshot, scoped to one account and, for IMAP,
  /// one folder per remote write. Never guess the target of an unfiled row.
  Future<BatchResult> markAllRead({String? accountId}) async {
    final ids = _store.listAccountIds();
    if (accountId != null && !ids.contains(accountId)) {
      throw MailValidationError('The selected mailbox is unavailable');
    }
    final completed = <String>[], queued = <String>[], failed = <String>[];
    final snapshot = {
      for (final id in ids)
        if (accountId == null || accountId == id)
          id: _store.listUnreadMessageRefs(id),
    };
    for (final entry in snapshot.entries) {
      final id = entry.key;
      final provider = _store.getAccountRecord(id)?.provider;
      final groups = <String, List<UnreadMessageRef>>{};
      for (final ref in entry.value) {
        final folder = ref.folderRemoteId;
        if (ref.folderId == null ||
            provider == null ||
            (provider == 'gmail' && ref.remoteId.trim().isEmpty) ||
            (provider == 'imap' &&
                (folder == null ||
                    folder.isEmpty ||
                    folder.startsWith('__local_') ||
                    (int.tryParse(ref.remoteId) ?? 0) <= 0 ||
                    (int.tryParse(ref.remoteId) ?? 0) > 0xffffffff))) {
          failed.add(ref.messageId);
          continue;
        }
        groups
            .putIfAbsent(provider == 'imap' ? folder! : '', () => [])
            .add(ref);
      }

      MessageWriteScope scope(UnreadMessageRef ref) => MessageWriteScope(
        accountId: id,
        folderId: ref.folderId,
        messageId: ref.messageId,
      );
      // Re-resolve after async boundaries; never apply/queue for a replacement UID.
      bool current(UnreadMessageRef ref) =>
          provider != null && _store.isCurrentBulkReadTarget(id, provider, ref);

      ImapWriteProvider? imap;
      GmailProvider? gmail;
      bool attemptedConnect = false;
      try {
        for (final group in groups.entries) {
          for (var offset = 0; offset < group.value.length; offset += 200) {
            await Future<void>.delayed(Duration.zero);
            final refs = <UnreadMessageRef>[];
            for (final ref in group.value.skip(offset).take(200)) {
              if (current(ref)) {
                refs.add(ref);
              } else {
                failed.add(ref.messageId);
              }
            }
            if (refs.isEmpty) continue;
            if (provider != 'imap' && provider != 'gmail') {
              for (final ref in refs) {
                try {
                  final r = await session.updateFlags(scope(ref), isRead: true);
                  (r.queued ? queued : completed).add(ref.messageId);
                } catch (_) {
                  failed.add(ref.messageId);
                }
              }
              continue;
            }
            bool accepted = false;
            try {
              if (!attemptedConnect) {
                attemptedConnect = true;
                if (provider == 'imap') {
                  imap = await session.connector.connectImap(id);
                } else {
                  gmail = await session.connector.connectGmail(id);
                }
              }
              refs.removeWhere((ref) {
                if (current(ref)) return false;
                failed.add(ref.messageId);
                return true;
              });
              if (refs.isEmpty) continue;
              if (imap != null) {
                await imap.setFlagsBulk(group.key, [
                  for (final ref in refs) int.parse(ref.remoteId),
                ], true);
                accepted = true;
              } else if (gmail != null) {
                await gmail.markMessagesRead([
                  for (final ref in refs) ref.remoteId,
                ]);
                accepted = true;
              }
            } catch (_) {
              // Persist one idempotent retry per verified message. No success
              // is shown and no read flag is changed without remote acknowledgement.
            }
            for (final ref in refs) {
              try {
                if (!current(ref)) {
                  failed.add(ref.messageId);
                } else if (accepted) {
                  _store.updateMessageFlags(ref.messageId, isRead: true);
                  completed.add(ref.messageId);
                } else {
                  final message = _store.getMessage(ref.messageId)!;
                  queuePendingRemoteOp(_store, message, 'update_flags', {
                    'is_read': true,
                    'expected_remote_id': ref.remoteId,
                    if (provider == 'imap') 'folder_remote_id': group.key,
                    if (provider == 'gmail') 'remove_labels': ['UNREAD'],
                  }, 'Mark read not acknowledged by mail provider');
                  queued.add(ref.messageId);
                }
              } catch (_) {
                failed.add(ref.messageId);
              }
            }
          }
        }
      } finally {
        if (imap != null) await session.connector.releaseImap(imap);
      }
    }
    return BatchResult(
      completed: completed,
      queued: queued,
      failed: failed,
      unreadCount: session.unreadCount(),
    );
  }
}
