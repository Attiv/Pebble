import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'gmail_sync.dart' show TokenRefresher;
import 'models.dart';
import 'outlook_provider.dart';
import 'store_write.dart';
import 'sync_common.dart';
import 'thread.dart';

/// Outlook sync worker, ported from pebble-mail/src/outlook_sync.rs.
///
/// Sync is delta-based per folder: the Graph delta link is stored as
/// JSON in folder_sync_state under `outlook_delta:<folder_remote_id>`
/// and only advances when the folder's pass completes with zero
/// failures. A rejected cursor (410 / syncStateNotFound) restarts the
/// folder from scratch and reconciles the pre-recovery snapshot
/// against the fresh result. As in the Gmail worker, the session layer
/// drives the worker through callbacks; the fine-grained realtime poll
/// policy is wired in P3.
class OutlookDeltaBatch {
  const OutlookDeltaBatch({
    required this.messages,
    required this.deletedRemoteIds,
    required this.deltaLink,
  });

  final List<MailMessage> messages;
  final List<String> deletedRemoteIds;
  final String? deltaLink;
}

typedef OutlookDeltaPageFetcher =
    Future<OutlookDeltaPage> Function(String folderId, String? cursor);

Future<OutlookDeltaBatch> collectOutlookDeltaPages(
  String folderId,
  String? storedCursor,
  OutlookDeltaPageFetcher fetchPage,
) async {
  final messages = <MailMessage>[];
  final deletedRemoteIds = <String>[];
  var cursor = storedCursor;
  final visited = <String>{};
  var pageCount = 0;

  while (true) {
    if (pageCount == maxGraphContinuationPages) {
      throw OutlookException('Outlook delta pagination exceeded page limit');
    }
    final continuation = cursor;
    if (continuation != null) {
      validateGraphContinuationUrl(continuation);
      if (!visited.add(continuation)) {
        throw OutlookException(
          'Outlook delta pagination returned a repeated continuation URL',
        );
      }
    }
    pageCount++;
    final page = await fetchPage(folderId, cursor);
    cursor = null;
    messages.addAll(page.messages);
    deletedRemoteIds.addAll(page.deletedRemoteIds);

    final deltaLink = page.deltaLink;
    if (deltaLink != null) {
      validateGraphContinuationUrl(deltaLink);
      return OutlookDeltaBatch(
        messages: messages,
        deletedRemoteIds: deletedRemoteIds,
        deltaLink: deltaLink,
      );
    }
    final nextLink = page.nextLink;
    if (nextLink != null && nextLink.isNotEmpty) {
      cursor = nextLink;
    } else {
      return OutlookDeltaBatch(
        messages: messages,
        deletedRemoteIds: deletedRemoteIds,
        deltaLink: null,
      );
    }
  }
}

/// On cursor expiry with a stored cursor, restart the folder's delta
/// from the beginning and report the recovery so the caller can
/// reconcile the folder snapshot.
Future<(OutlookDeltaBatch, bool)> collectOutlookDeltaPagesWithExpiryRecovery(
  String folderId,
  String? storedCursor,
  OutlookDeltaPageFetcher fetchPage,
) async {
  try {
    final batch = await collectOutlookDeltaPages(
      folderId,
      storedCursor,
      fetchPage,
    );
    return (batch, false);
  } on SyncCursorExpiredException {
    if (storedCursor == null) rethrow;
    final batch = await collectOutlookDeltaPages(folderId, null, fetchPage);
    return (batch, true);
  }
}

String outlookDeltaCursorKey(String folderRemoteId) =>
    'outlook_delta:$folderRemoteId';

/// The stored state is either the bare delta URL or a JSON object
/// keyed by outlook_delta:<folder_remote_id>; both forms are read.
String? parseOutlookDeltaCursor(String folderRemoteId, String? state) {
  final trimmed = state?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (trimmed.startsWith('https://')) return trimmed;
  try {
    final value = jsonDecode(trimmed);
    if (value is Map<String, dynamic>) {
      final cursor = value[outlookDeltaCursorKey(folderRemoteId)];
      if (cursor is String) return cursor;
    }
  } catch (_) {}
  return null;
}

String serializeOutlookDeltaCursor(String folderRemoteId, String deltaLink) =>
    jsonEncode({outlookDeltaCursorKey(folderRemoteId): deltaLink});

bool canAdvanceOutlookDeltaCursor(int failureCount) => failureCount == 0;

bool shouldSyncOutlookFolder(FolderRecord folder) =>
    folder.role != null ||
    folder.remoteId.startsWith('__local_') ||
    !shouldHideOutlookFolder(folder.name, null);

class OutlookDeletionOutcome {
  const OutlookDeletionOutcome(this.deletedCount, this.failureCount);
  final int deletedCount;
  final int failureCount;
}

/// Apply Graph tombstones: soft-delete the stored messages they name.
/// Lookup failures propagate; per-message failures are counted.
OutlookDeletionOutcome applyOutlookDeletedRemoteIds(
  PebbleStoreWriter store,
  String accountId,
  List<String> deletedRemoteIds,
) {
  if (deletedRemoteIds.isEmpty) {
    return const OutlookDeletionOutcome(0, 0);
  }
  final existing = store.getExistingMessageMapByRemoteIds(
    accountId,
    deletedRemoteIds,
  );
  var deletedCount = 0;
  var failureCount = 0;
  for (final remoteId in deletedRemoteIds) {
    final messageId = existing[remoteId];
    if (messageId == null) continue;
    try {
      store.softDeleteMessage(messageId);
      deletedCount++;
    } catch (_) {
      failureCount++;
    }
  }
  return OutlookDeletionOutcome(deletedCount, failureCount);
}

List<MailMessage> loadOutlookFolderSnapshot(
  PebbleStoreWriter store,
  String folderId,
) {
  const pageSize = 500;
  final snapshot = <MailMessage>[];
  var offset = 0;
  while (true) {
    final page = store.listFullMessagesByFolder(folderId, pageSize, offset);
    snapshot.addAll(page);
    if (page.length < pageSize) return snapshot;
    offset += page.length;
  }
}

/// After an expired-cursor recovery, messages from the previous
/// snapshot that the fresh delta no longer reports are unlinked from
/// the folder (which soft-deletes them when it was their last folder).
OutlookDeletionOutcome reconcileOutlookFreshSnapshot(
  PebbleStoreWriter store,
  String folderId,
  List<MailMessage> previousSnapshot,
  Set<String> freshRemoteIds,
) {
  var deletedCount = 0;
  var failureCount = 0;
  for (final message in previousSnapshot) {
    if (freshRemoteIds.contains(message.remoteId)) continue;
    try {
      store.removeMessageFromFolder(message.id, folderId);
      deletedCount++;
    } catch (_) {
      failureCount++;
    }
  }
  return OutlookDeletionOutcome(deletedCount, failureCount);
}

void _cleanupStagedFiles(List<MailAttachmentRecord> staged) {
  for (final a in staged) {
    final path = a.localPath;
    if (path == null) continue;
    try {
      File(path).deleteSync();
    } catch (_) {}
  }
}

class OutlookSyncWorker {
  OutlookSyncWorker({
    required this.accountId,
    required this.provider,
    required this.store,
    required this.attachmentsDir,
    this.tokenRefresher,
    int? tokenExpiresAt,
    this.onMessage,
    this.onError,
  }) : _tokenExpiresAt = tokenExpiresAt;

  final String accountId;
  final OutlookProvider provider;
  final PebbleStoreWriter store;
  final String attachmentsDir;
  final TokenRefresher? tokenRefresher;
  int? _tokenExpiresAt;

  void Function(StoredMessageEvent)? onMessage;
  void Function(SyncErrorEvent)? onError;

  bool _stopped = false;
  void stop() => _stopped = true;

  void _emitError(String kind, String message) {
    onError?.call(SyncErrorEvent(kind: kind, message: message));
  }

  void _emitMessage(StoredMessageEvent event) {
    onMessage?.call(event);
  }

  /// Refresh the token when it expires within the next minute (the
  /// Outlook worker's buffer; Gmail uses five minutes).
  Future<void> ensureValidToken() async {
    final now = PebbleStoreWriter.nowSeconds();
    final expires = _tokenExpiresAt;
    final needsRefresh = expires != null && now >= expires - 60;
    if (!needsRefresh) return;
    final refresher = tokenRefresher;
    if (refresher == null) return;
    try {
      final (newToken, newExpiresAt) = await refresher();
      provider.setAccessToken(newToken);
      _tokenExpiresAt = newExpiresAt ?? now + 3600;
    } catch (e) {
      _emitError('token_refresh', 'Outlook token refresh failed: $e');
      throw OutlookException('Outlook token refresh failed: $e');
    }
  }

  /// Persist one folder's delta messages; returns the failure count.
  /// Existing messages are updated in place (attachments refetched and
  /// restaged, orphaned files removed); new messages are threaded and
  /// stored atomically.
  Future<int> persistFolderMessages(
    FolderRecord folder,
    List<MailMessage> messages,
    bool notifyNew, {
    Future<List<AttachmentData>> Function(String remoteId)? fetchAttachments,
  }) async {
    final fetch = fetchAttachments ?? provider.listMessageAttachments;
    final remoteIds = [for (final m in messages) m.remoteId];
    final Map<String, String> existing;
    try {
      existing = store.getExistingMessageMapByRemoteIds(accountId, remoteIds);
    } catch (_) {
      return messages.length;
    }

    final refs = <String>{};
    for (final msg in messages) {
      for (final header in [msg.inReplyTo, msg.referencesHeader]) {
        if (header == null) continue;
        for (final id in header.split(RegExp(r'\s+'))) {
          final trimmed = id.trim();
          if (trimmed.isNotEmpty) refs.add(trimmed);
        }
      }
    }
    Map<String, String> threadMappings;
    try {
      threadMappings = store.getThreadMappingsForRefs(
        accountId,
        refs.toList(),
      );
    } catch (_) {
      threadMappings = {};
    }

    var failureCount = 0;
    for (final msg in messages) {
      final localId = existing[msg.remoteId];
      if (localId != null) {
        final MailMessage current;
        try {
          final loaded = store.getMessage(localId);
          if (loaded == null) {
            failureCount++;
            continue;
          }
          current = loaded;
        } catch (_) {
          failureCount++;
          continue;
        }
        final List<MailAttachmentRecord> oldAttachments;
        try {
          oldAttachments = store.listAttachmentsByMessage(localId);
        } catch (_) {
          failureCount++;
          continue;
        }
        var updated = msg.copyWith(id: localId, createdAt: current.createdAt);
        if (updated.threadId == null) {
          updated = updated.copyWith(threadId: current.threadId);
        }
        final folderIds = [folder.id];
        final List<AttachmentData> remoteAttachments;
        if (updated.hasAttachments) {
          try {
            remoteAttachments = await fetch(msg.remoteId);
          } catch (_) {
            failureCount++;
            continue;
          }
        } else {
          remoteAttachments = const [];
        }
        final List<MailAttachmentRecord> staged;
        try {
          staged = stageMessageAttachments(
            attachmentsDir,
            localId,
            remoteAttachments,
          );
        } catch (_) {
          failureCount++;
          continue;
        }
        try {
          store.replaceSyncedMessage(updated, folderIds, staged);
        } catch (_) {
          _cleanupStagedFiles(staged);
          failureCount++;
          continue;
        }
        for (final attachment in oldAttachments) {
          final path = attachment.localPath;
          if (path == null) continue;
          try {
            if (!store.isAttachmentLocalPathReferenced(path)) {
              try {
                File(path).deleteSync();
              } on FileSystemException catch (e) {
                if (e.osError?.errorCode != 2) {
                  // Missing files are fine; other failures are logged
                  // by the session layer in the Rust original.
                }
              }
            }
          } catch (_) {}
        }
        final mid = updated.messageIdHeader;
        final tid = updated.threadId;
        if (mid != null && tid != null) threadMappings[mid] = tid;
        _emitMessage(
          StoredMessageEvent(
            message: updated,
            folderIds: folderIds,
            notify: false,
            reconciliation: false,
          ),
        );
        continue;
      }

      final threadId = computeThreadId(msg, threadMappings);
      final newMessage = msg.copyWith(threadId: threadId);
      final folderIds = [folder.id];
      final List<AttachmentData> attachments;
      if (newMessage.hasAttachments) {
        try {
          attachments = await fetch(msg.remoteId);
        } catch (_) {
          failureCount++;
          continue;
        }
      } else {
        attachments = const [];
      }
      try {
        storeNewMessageWithAttachmentsAtomically(
          store,
          attachmentsDir,
          newMessage,
          folderIds,
          attachments,
        );
      } catch (_) {
        failureCount++;
        continue;
      }
      final mid = newMessage.messageIdHeader;
      final tid = newMessage.threadId;
      if (mid != null && tid != null) threadMappings[mid] = tid;
      _emitMessage(
        StoredMessageEvent(
          message: newMessage,
          folderIds: folderIds,
          notify: notifyNew,
          reconciliation: false,
        ),
      );
    }
    return failureCount;
  }

  /// One full sync pass: token check, folder refresh, then a delta
  /// pass per syncable folder. Token and folder-list failures throw
  /// (after emitting an error event); per-folder failures are counted
  /// and returned.
  Future<int> syncPass() async {
    try {
      await ensureValidToken();
    } catch (e) {
      _emitError('auth', 'Token validation failed: $e');
      rethrow;
    }
    final List<FolderRecord> folders;
    try {
      folders = await provider.listFolders();
    } catch (e) {
      _emitError('sync', 'Outlook folder list failed: $e');
      rethrow;
    }
    for (final folder in folders) {
      try {
        store.insertFolder(folder);
      } catch (_) {}
    }
    final dbFolders = store
        .listFoldersFull(accountId)
        .where(shouldSyncOutlookFolder)
        .toList();
    var syncFailureCount = 0;

    for (final folder in dbFolders) {
      final state = store.getFolderSyncState(accountId, folder.id);
      final cursor = parseOutlookDeltaCursor(folder.remoteId, state);
      try {
        final (batch, recovered) =
            await collectOutlookDeltaPagesWithExpiryRecovery(
              folder.remoteId,
              cursor,
              (folderId, cur) => provider.fetchDeltaPage(folderId, cur),
            );
        List<MailMessage>? previousSnapshot;
        if (recovered) {
          try {
            previousSnapshot = loadOutlookFolderSnapshot(store, folder.id);
          } catch (_) {
            syncFailureCount++;
            continue;
          }
        }
        final notifyNew = cursor != null && !recovered;
        var failureCount = await persistFolderMessages(
          folder,
          batch.messages,
          notifyNew,
        );
        try {
          final outcome = applyOutlookDeletedRemoteIds(
            store,
            accountId,
            batch.deletedRemoteIds,
          );
          failureCount += outcome.failureCount;
        } catch (_) {
          failureCount++;
        }
        if (failureCount == 0 && previousSnapshot != null) {
          final freshRemoteIds = {
            for (final m in batch.messages) m.remoteId,
          };
          failureCount += reconcileOutlookFreshSnapshot(
            store,
            folder.id,
            previousSnapshot,
            freshRemoteIds,
          ).failureCount;
        }
        syncFailureCount += failureCount;

        final deltaLink = batch.deltaLink;
        if (deltaLink != null && canAdvanceOutlookDeltaCursor(failureCount)) {
          try {
            store.setFolderSyncState(
              accountId,
              folder.id,
              serializeOutlookDeltaCursor(folder.remoteId, deltaLink),
            );
          } catch (_) {}
        }
      } catch (_) {
        syncFailureCount++;
      }
      if (_stopped) break;
    }
    return syncFailureCount;
  }

  /// Poll loop with backoff. The Rust worker interleaves a realtime
  /// policy (foreground/background cadence, trigger channels); here
  /// [pollInterval] is the base cadence and [triggers] wake the loop
  /// early — the policy wiring lands with the session layer in P3.
  Future<void> run({
    bool manualOnly = false,
    Duration pollInterval = const Duration(seconds: 60),
    Stream<void>? triggers,
  }) async {
    _stopped = false;
    final backoff = SyncBackoff();
    while (!_stopped) {
      if (backoff.isCircuitOpen) {
        final proceed = await _wait(backoff.currentDelay, triggers);
        if (!proceed) break;
      }
      int? failureCount;
      try {
        failureCount = await syncPass();
      } catch (_) {
        failureCount = null;
      }
      if (failureCount == null) {
        backoff.recordFailure();
        if (manualOnly) break;
      } else {
        if (failureCount == 0) {
          backoff.recordSuccess();
        } else {
          backoff.recordFailure();
        }
        if (manualOnly) break;
      }
      final proceed = await _wait(pollInterval, triggers);
      if (!proceed) break;
    }
  }

  Future<bool> _wait(Duration delay, Stream<void>? triggers) async {
    if (_stopped) return false;
    if (delay <= Duration.zero) return true;
    await Future.any<Object?>([
      Future<Object?>.delayed(delay, () => 'tick'),
      if (triggers != null) triggers.first.then<Object?>((_) => 'trigger'),
    ]);
    return !_stopped;
  }
}
