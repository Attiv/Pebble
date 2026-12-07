import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'imap_provider.dart';
import 'imap_reconcile.dart';
import 'mime_parser.dart';
import 'models.dart';
import 'store_write.dart';
import 'sync_common.dart';
import 'thread.dart';

/// IMAP sync worker, ported from pebble-mail/src/sync.rs.
///
/// Per-folder cursors ({uidvalidity, last_uid, highest_modseq}) live in
/// folder_sync_state as JSON and only advance while the folder has no
/// unresolved sync failures (recorded per message in sync_failures).
/// A UIDVALIDITY change swaps the whole mailbox generation atomically
/// through the store. Reconciliation is CONDSTORE-aware and always
/// runs the UID-set deletion diff. The realtime foreground/background
/// policy and IDLE baseline seeding of the Rust run loop are wired by
/// the session layer in P3; this loop polls on the configured cadence,
/// reconciles on its interval, and wakes early on triggers or IDLE
/// pushes from an optional second provider connection.
class ImapFolderCursor {
  ImapFolderCursor({this.uidvalidity, this.lastUid, this.highestModseq});

  int? uidvalidity;
  int? lastUid;
  int? highestModseq;
}

ImapFolderCursor parseImapFolderCursor(String? state) {
  if (state == null) return ImapFolderCursor();
  try {
    final decoded = jsonDecode(state);
    if (decoded is Map<String, dynamic>) {
      return ImapFolderCursor(
        uidvalidity: (decoded['uidvalidity'] as num?)?.toInt(),
        lastUid: (decoded['last_uid'] as num?)?.toInt(),
        highestModseq: (decoded['highest_modseq'] as num?)?.toInt(),
      );
    }
  } catch (_) {}
  return ImapFolderCursor();
}

String serializeImapFolderCursor(ImapFolderCursor cursor) => jsonEncode({
  'uidvalidity': cursor.uidvalidity,
  'last_uid': cursor.lastUid,
  'highest_modseq': cursor.highestModseq,
});

bool imapUidvalidityChanged(int? stored, int? current) =>
    stored != null && current != null && stored != current;

ImapFolderCursor prepareImapFolderCursorForStatus(
  ImapFolderCursor cursor,
  int? uidvalidity,
  int? highestModseq,
) {
  final changed = imapUidvalidityChanged(cursor.uidvalidity, uidvalidity);
  if (changed) {
    cursor.lastUid = null;
    cursor.highestModseq = null;
  }
  if (uidvalidity != null) cursor.uidvalidity = uidvalidity;
  if (!changed && highestModseq != null) {
    cursor.highestModseq = highestModseq;
  }
  return cursor;
}

bool canAdvanceImapFolderCursor(bool hasUnresolvedFailures) =>
    !hasUnresolvedFailures;

bool shouldRunImapDeletionDiff(int serverExists, int localCount) =>
    localCount > 0;

/// Page size used when backfilling a folder's full history.
const historyPageSize = 200;

/// Inclusive sequence-number ranges covering a mailbox from newest to
/// oldest, each at most [pageSize] messages long. Zero yields none.
List<(int, int)> historyPageRanges(int exists, int pageSize) {
  final ranges = <(int, int)>[];
  var end = exists;
  while (end >= 1) {
    final start = end > pageSize ? end - pageSize + 1 : 1;
    ranges.add((start, end));
    if (start == 1) break;
    end = start - 1;
  }
  return ranges;
}

bool shouldIncludeDiscoveredImapFolder(
  FolderRecord folder,
  Set<String>? selectedRemoteIds,
) {
  if (selectedRemoteIds == null) return true;
  return folder.role == 'inbox' ||
      folder.remoteId.toUpperCase() == 'INBOX' ||
      selectedRemoteIds.contains(folder.remoteId);
}

bool shouldAttemptImapRemoteFolder(FolderRecord folder) =>
    !folder.remoteId.startsWith('__local_');

enum ImapPollScope { realtime, full }

bool shouldPollImapFolderForScope(FolderRecord folder, ImapPollScope scope) {
  if (!shouldAttemptImapRemoteFolder(folder)) return false;
  return switch (scope) {
    ImapPollScope.realtime => folder.role == 'inbox',
    ImapPollScope.full => true,
  };
}

bool shouldSkipMissingImapMailboxDuringInitialSync(String? folderRole) =>
    folderRole != 'inbox';

bool shouldFailInitialSyncForFolderError(String? folderRole, bool isRetryable) =>
    folderRole == 'inbox' || isRetryable;

bool shouldNotifyImapStartupFetch(int? sinceUid) => sinceUid != null;

/// Recommended maximum time to remain in one IMAP IDLE command.
int recommendedIdleWaitSecs(int configuredSecs) =>
    configuredSecs.clamp(60, 1740);

class ImapSyncConfig {
  const ImapSyncConfig({
    this.pollIntervalSecs = 15,
    this.reconcileIntervalSecs = 900,
    this.initialFetchLimit = 50,
  });

  final int pollIntervalSecs;
  final int reconcileIntervalSecs;
  final int initialFetchLimit;

  bool get manualOnly => pollIntervalSecs == 0;
  Duration get pollInterval => Duration(seconds: pollIntervalSecs);
  Duration get reconcileInterval => Duration(seconds: reconcileIntervalSecs);
}

class ImapSyncWorker {
  ImapSyncWorker({
    required this.accountId,
    required this.provider,
    required this.store,
    required this.attachmentsDir,
    this.config = const ImapSyncConfig(),
    this.onMessage,
    this.onError,
  });

  final String accountId;
  final ImapSyncProvider provider;
  final PebbleStoreWriter store;
  final String attachmentsDir;
  final ImapSyncConfig config;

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

  ImapFolderCursor storedImapFolderCursor(FolderRecord folder) {
    final state = store.getFolderSyncState(accountId, folder.id);
    final cursor = parseImapFolderCursor(state);
    final hasFailures = store.hasSyncFailuresForFolder(accountId, folder.id);
    if (cursor.lastUid == null && canAdvanceImapFolderCursor(hasFailures)) {
      final maxRemote = store.getMaxRemoteId(accountId, folder.id);
      if (maxRemote != null) cursor.lastUid = int.tryParse(maxRemote);
    }
    return cursor;
  }

  Future<(ImapFolderCursor, bool)> tryImapFolderCursorForSync(
    FolderRecord folder,
  ) async {
    final cursor = storedImapFolderCursor(folder);
    if (!shouldAttemptImapRemoteFolder(folder)) return (cursor, false);
    final status = await provider.getMailboxStatus(folder.remoteId);
    final changed = imapUidvalidityChanged(
      cursor.uidvalidity,
      status.uidValidity,
    );
    return (
      prepareImapFolderCursorForStatus(
        cursor,
        status.uidValidity,
        status.highestModseq,
      ),
      changed,
    );
  }

  void persistImapFolderCursorAfterSync(
    FolderRecord folder,
    ImapFolderCursor cursor,
  ) {
    if (!canAdvanceImapFolderCursor(
      store.hasSyncFailuresForFolder(accountId, folder.id),
    )) {
      return;
    }
    final maxRemote = store.getMaxRemoteId(accountId, folder.id);
    if (maxRemote != null) {
      final parsed = int.tryParse(maxRemote);
      if (parsed != null) cursor.lastUid = parsed;
    }
    store.setFolderSyncState(
      accountId,
      folder.id,
      serializeImapFolderCursor(cursor),
    );
  }

  Future<void> reconnectImap() async {
    try {
      await provider.disconnect();
    } catch (_) {}
    await provider.connectRefreshingExpiredToken();
  }

  /// Initial full sync: discover folders, store them, then sync each
  /// (Inbox first). A folder error only fails the sync when it hits
  /// the Inbox or is a retryable connection error.
  Future<void> initialSync() async {
    final selected = store.getSelectedImapFolderRemoteIds(accountId);
    final selectedIds = selected?.toSet();
    final discovered = await provider.listFolders(accountId);
    final remoteFolders = [
      for (final folder in discovered)
        if (shouldIncludeDiscoveredImapFolder(folder, selectedIds)) folder,
    ];
    for (final folder in remoteFolders) {
      try {
        store.insertFolder(folder);
      } catch (_) {}
    }
    final hasArchive = remoteFolders.any((f) => f.role == 'archive');
    if (!hasArchive) {
      try {
        store.insertFolder(
          FolderRecord(
            id: newId(),
            accountId: accountId,
            remoteId: '__local_archive__',
            name: 'Archive',
            folderType: 'folder',
            role: 'archive',
            isSystem: true,
            sortOrder: 3,
          ),
        );
      } catch (_) {}
    }
    final folders = store.listFoldersFull(accountId);
    final ordered = <FolderRecord>[
      for (final f in folders)
        if (f.role == 'inbox') f,
      for (final f in folders)
        if (f.role != 'inbox') f,
    ];
    Object? firstError;
    for (final folder in ordered) {
      try {
        await initialSyncFolderWithReconnect(folder);
      } catch (e) {
        final retryable = isRetryableImapConnectionError(e);
        if (shouldFailInitialSyncForFolderError(folder.role, retryable) &&
            firstError == null) {
          firstError = e;
        }
      }
    }
    if (firstError != null) throw firstError;
  }

  Future<void> initialSyncFolderWithReconnect(FolderRecord folder) async {
    try {
      await initialSyncFolderOnce(folder);
    } catch (e) {
      if (isMissingImapMailboxError(e) &&
          shouldSkipMissingImapMailboxDuringInitialSync(folder.role)) {
        return;
      }
      if (isRetryableImapConnectionError(e)) {
        await reconnectImap();
        await initialSyncFolderOnce(folder);
        return;
      }
      rethrow;
    }
  }

  Future<void> initialSyncFolderOnce(FolderRecord folder) async {
    if (!shouldAttemptImapRemoteFolder(folder)) return;
    final (cursor, uidvalidityChanged) = await tryImapFolderCursorForSync(
      folder,
    );
    final sinceUid = cursor.lastUid;
    final notifyNew = shouldNotifyImapStartupFetch(sinceUid);
    if (uidvalidityChanged) {
      await reconcileFolderAfterUidvalidityChange(folder);
    } else if (sinceUid != null) {
      await syncFolder(folder, sinceUid, 50, notifyNew);
    } else {
      await syncFolderHistory(folder, notifyNew);
    }
    try {
      persistImapFolderCursorAfterSync(folder, cursor);
    } catch (_) {}
  }

  Future<void> pollFolderOnce(FolderRecord folder) async {
    if (!shouldAttemptImapRemoteFolder(folder)) return;
    final (cursor, uidvalidityChanged) = await tryImapFolderCursorForSync(
      folder,
    );
    final sinceUid = cursor.lastUid;
    if (uidvalidityChanged) {
      await reconcileFolderAfterUidvalidityChange(folder);
    } else if (sinceUid != null) {
      await syncFolder(folder, sinceUid, 50, true);
    } else {
      await syncFolderHistory(folder, true);
    }
    try {
      persistImapFolderCursorAfterSync(folder, cursor);
    } catch (_) {}
  }

  /// Returns the error to propagate, or null when the folder polled
  /// cleanly or its failure was already reported.
  Future<Object?> pollFolderWithReconnect(FolderRecord folder) async {
    try {
      await pollFolderOnce(folder);
      return null;
    } catch (e) {
      if (isMissingImapMailboxError(e)) return null;
      if (isRetryableImapConnectionError(e)) {
        try {
          await reconnectImap();
        } catch (reconnectError) {
          return reconnectError;
        }
        try {
          await pollFolderOnce(folder);
          return null;
        } catch (retryError) {
          _emitError(
            'poll',
            'Poll retry failed for folder ${folder.name}: $retryError',
          );
          return isRetryableImapConnectionError(retryError) ? retryError : null;
        }
      }
      _emitError('poll', 'Poll failed for folder ${folder.name}: $e');
      return null;
    }
  }

  Future<void> pollNewMessagesForScope(ImapPollScope scope) async {
    final folders = store.listFoldersFull(accountId);
    Object? firstError;
    for (final folder in folders) {
      if (!shouldPollImapFolderForScope(folder, scope)) continue;
      final error = await pollFolderWithReconnect(folder);
      if (error != null && firstError == null) firstError = error;
    }
    if (firstError != null) throw firstError;
  }

  /// Sync a folder incrementally (or its latest page without a cursor).
  /// Returns the number of newly stored messages.
  Future<int> syncFolder(
    FolderRecord folder,
    int? sinceUid,
    int limit,
    bool notifyNew,
  ) async {
    if (!shouldAttemptImapRemoteFolder(folder)) return 0;
    final fetched = await provider.fetchMessagesRaw(
      folder.remoteId,
      sinceUid,
      limit,
    );
    return storeFetchedMessages(folder, fetched, notifyNew);
  }

  /// Backfill the full history of a folder that has no sync cursor
  /// yet, paging backwards by sequence number. Callers must not
  /// persist a cursor when this throws: a partially backfilled folder
  /// would otherwise advance last_uid past the gap.
  Future<int> syncFolderHistory(FolderRecord folder, bool notifyNew) async {
    if (!shouldAttemptImapRemoteFolder(folder)) return 0;
    final status = await provider.getMailboxStatus(folder.remoteId);
    final ranges = historyPageRanges(status.exists, historyPageSize);
    var total = 0;
    for (var i = 0; i < ranges.length; i++) {
      final (start, end) = ranges[i];
      final page = await provider.fetchMessagesPage(
        folder.remoteId,
        start,
        end,
      );
      total += await storeFetchedMessages(folder, page, notifyNew && i == 0);
    }
    return total;
  }

  MailMessage _messageFromParsed(String id, int uid, ParsedMessage parsed) {
    final now = PebbleStoreWriter.nowSeconds();
    return MailMessage(
      id: id,
      accountId: accountId,
      remoteId: uid.toString(),
      messageIdHeader: parsed.messageIdHeader,
      inReplyTo: parsed.inReplyTo,
      referencesHeader: parsed.referencesHeader,
      subject: parsed.subject,
      snippet: parsed.snippet,
      fromAddress: parsed.fromAddress,
      fromName: parsed.fromName,
      toList: parsed.toList,
      ccList: parsed.ccList,
      bccList: parsed.bccList,
      bodyText: parsed.bodyText,
      bodyHtmlRaw: parsed.bodyHtml,
      hasAttachments: parsed.hasAttachments,
      isRead: false,
      isStarred: false,
      isDraft: false,
      date: parsed.date,
      isDeleted: false,
      createdAt: now,
      updatedAt: now,
    );
  }

  List<String> _collectParsedRefIds(List<(int, ParsedMessage)> messages) {
    final refs = <String>{};
    for (final (_, parsed) in messages) {
      for (final header in [parsed.inReplyTo, parsed.referencesHeader]) {
        if (header == null) continue;
        for (final id in header.split(RegExp(r'\s+'))) {
          final trimmed = id.trim();
          if (trimmed.isNotEmpty) refs.add(trimmed);
        }
      }
    }
    return refs.toList();
  }

  /// Store a batch of fetched messages, resolving threads and
  /// attachments. Already-stored UIDs are skipped (clearing any
  /// recorded failure); incomplete-attachment rows are repaired in
  /// place, preserving their flags, creation time and folder links.
  Future<int> storeFetchedMessages(
    FolderRecord folder,
    List<(int, ParsedMessage)> fetched,
    bool notifyNew,
  ) async {
    if (fetched.isEmpty) return 0;
    final allRemoteIds = [for (final (uid, _) in fetched) uid.toString()];
    Set<String> existingIds;
    try {
      existingIds = store.getExistingRemoteIdsInFolder(
        accountId,
        folder.id,
        allRemoteIds,
      );
    } catch (_) {
      existingIds = {};
    }
    Map<String, String> incomplete;
    try {
      incomplete = store.getIncompleteAttachmentMessageMapByRemoteIds(
        accountId,
        allRemoteIds,
        folderId: folder.id,
      );
    } catch (_) {
      incomplete = {};
    }

    final kept = <(int, ParsedMessage)>[];
    for (final entry in fetched) {
      final remoteId = entry.$1.toString();
      if (!remoteMessageRequiresFetch(
        existingIds.contains(remoteId),
        incomplete.containsKey(remoteId),
      )) {
        try {
          store.clearSyncFailure(accountId, folder.id, remoteId);
        } catch (_) {}
        continue;
      }
      kept.add(entry);
    }
    if (kept.isEmpty) return 0;

    final refIds = _collectParsedRefIds(kept);
    Map<String, String> threadMappings;
    try {
      threadMappings = store.getThreadMappingsForRefs(accountId, refIds);
    } catch (_) {
      threadMappings = {};
    }

    var storedCount = 0;
    for (final (uid, parsed) in kept) {
      final remoteId = uid.toString();
      final repairing = incomplete.containsKey(remoteId);
      var msg = _messageFromParsed(
        incomplete[remoteId] ?? newId(),
        uid,
        parsed,
      );
      final threadId = computeThreadId(msg, threadMappings);
      msg = msg.copyWith(threadId: threadId);
      var folderIds = [folder.id];
      if (repairing) {
        try {
          final existing = store.getMessage(msg.id);
          if (existing == null) {
            throw StateError(
              'Incomplete attachment message disappeared before repair: ${msg.id}',
            );
          }
          msg = msg.copyWith(
            isRead: existing.isRead,
            isStarred: existing.isStarred,
            createdAt: existing.createdAt,
          );
          folderIds = [
            folder.id,
            for (final existingFolderId in store.getMessageFolderIds(msg.id))
              if (existingFolderId != folder.id) existingFolderId,
          ];
        } catch (e) {
          try {
            store.upsertSyncFailure(
              accountId,
              folder.id,
              remoteId,
              'imap',
              e.toString(),
            );
          } catch (_) {}
          continue;
        }
      }
      try {
        storeNewMessageWithAttachmentsAtomically(
          store,
          attachmentsDir,
          msg,
          folderIds,
          parsed.attachments,
        );
      } catch (e) {
        try {
          store.upsertSyncFailure(
            accountId,
            folder.id,
            remoteId,
            'imap',
            e.toString(),
          );
        } catch (_) {}
        continue;
      }
      storedCount++;
      try {
        store.clearSyncFailure(accountId, folder.id, remoteId);
      } catch (_) {}
      final mid = msg.messageIdHeader;
      final tid = msg.threadId;
      if (mid != null && tid != null) threadMappings[mid] = tid;
      _emitMessage(
        StoredMessageEvent(
          message: msg,
          folderIds: folderIds,
          notify: notifyNew && !repairing,
          reconciliation: repairing,
        ),
      );
    }
    return storedCount;
  }

  void _cleanupSnapshotFiles(List<ImapFolderSnapshotMessage> snapshot) {
    for (final entry in snapshot) {
      for (final attachment in entry.attachments) {
        final path = attachment.localPath;
        if (path == null) continue;
        try {
          File(path).deleteSync();
        } catch (_) {}
      }
    }
  }

  /// UIDVALIDITY changes invalidate every numeric UID in the mailbox.
  /// The complete replacement is fetched and staged first, then the
  /// store swaps generations in one transaction, so a failure leaves
  /// the old mailbox untouched.
  Future<int> reconcileFolderAfterUidvalidityChange(
    FolderRecord folder,
  ) async {
    final status = await provider.getMailboxStatus(folder.remoteId);
    final ranges = historyPageRanges(status.exists, historyPageSize);
    final snapshot = <ImapFolderSnapshotMessage>[];
    final threadMappings = <String, String>{};
    for (final (start, end) in ranges) {
      final List<(int, ParsedMessage)> page;
      try {
        page = await provider.fetchMessagesPage(folder.remoteId, start, end);
      } catch (e) {
        _cleanupSnapshotFiles(snapshot);
        rethrow;
      }
      for (final (uid, parsed) in page) {
        final refIds = _collectParsedRefIds([(uid, parsed)]);
        try {
          threadMappings.addAll(
            store.getThreadMappingsForRefs(accountId, refIds),
          );
        } catch (e) {
          _cleanupSnapshotFiles(snapshot);
          rethrow;
        }
        var msg = _messageFromParsed(newId(), uid, parsed);
        final threadId = computeThreadId(msg, threadMappings);
        msg = msg.copyWith(threadId: threadId);
        final mid = msg.messageIdHeader;
        final tid = msg.threadId;
        if (mid != null && tid != null) threadMappings[mid] = tid;
        final List<MailAttachmentRecord> staged;
        try {
          staged = stageMessageAttachments(
            attachmentsDir,
            msg.id,
            parsed.attachments,
          );
        } catch (e) {
          _cleanupSnapshotFiles(snapshot);
          rethrow;
        }
        snapshot.add(
          ImapFolderSnapshotMessage(message: msg, attachments: staged),
        );
      }
    }

    final freshCount = snapshot.length;
    final ImapFolderReconcileResult result;
    try {
      result = store.reconcileImapFolderUidvalidity(
        accountId,
        folder.id,
        snapshot,
      );
    } catch (e) {
      _cleanupSnapshotFiles(snapshot);
      rethrow;
    }
    for (final path in result.unreferencedAttachmentPaths) {
      try {
        File(path).deleteSync();
      } catch (_) {}
    }
    for (final messageId in result.indexedMessageIds) {
      final message = store.getMessage(messageId);
      if (message == null) continue;
      _emitMessage(
        StoredMessageEvent(
          message: message,
          folderIds: store.getMessageFolderIds(messageId),
          notify: false,
          reconciliation: true,
        ),
      );
    }
    for (final message in result.removedMessages) {
      _emitMessage(
        StoredMessageEvent(
          message: message,
          folderIds: const [],
          notify: false,
          reconciliation: true,
        ),
      );
    }
    return freshCount;
  }

  /// Reconcile a folder: flag changes (CONDSTORE-aware) and
  /// server-side deletions.
  Future<void> reconcileFolder(FolderRecord folder) async {
    try {
      await reconcileFolderOnce(folder);
    } catch (e) {
      if (isMissingImapMailboxError(e)) return;
      if (isRetryableImapConnectionError(e)) {
        await reconnectImap();
        await reconcileFolderOnce(folder);
        return;
      }
      rethrow;
    }
  }

  Future<void> reconcileFolderOnce(FolderRecord folder) async {
    if (!shouldAttemptImapRemoteFolder(folder)) return;
    final localState = store.listRemoteIdsByFolder(accountId, folder.id);
    if (localState.isEmpty) return;
    final storedModseq =
        storedImapFolderCursor(folder).highestModseq ?? 0;

    var condstoreSkip = false;
    try {
      final serverModseq = await provider.getHighestModseq(folder.remoteId);
      if (serverModseq != null) {
        condstoreSkip = canSkipReconcile(storedModseq, serverModseq);
      }
    } catch (_) {
      condstoreSkip = false;
    }

    if (!condstoreSkip) {
      final uids = [
        for (final entry in localState)
          if (int.tryParse(entry.remoteId) != null)
            int.parse(entry.remoteId),
      ];
      List<(int, bool, bool)> remoteFlags;
      var newModseq = 0;
      try {
        final result = await provider.fetchFlagsWithModseq(
          folder.remoteId,
          uids,
        );
        remoteFlags = result.$1;
        newModseq = result.$2;
      } catch (_) {
        remoteFlags = await provider.fetchFlags(folder.remoteId, uids);
        newModseq = 0;
      }
      final changes = computeFlagDiff(
        localState,
        remoteFlags,
        now: PebbleStoreWriter.nowSeconds(),
      );
      if (changes.isNotEmpty) store.bulkUpdateFlags(changes);
      if (newModseq > 0) updateFolderCursorModseq(folder, newModseq);
    }

    final serverExists = await provider.selectExists(folder.remoteId);
    if (shouldRunImapDeletionDiff(serverExists, localState.length)) {
      final serverUids = await provider.fetchAllUids(folder.remoteId);
      final deleted = detectDeletions(localState, serverUids);
      if (deleted.isNotEmpty) store.bulkSoftDelete(deleted);
    }
  }

  void updateFolderCursorModseq(FolderRecord folder, int newModseq) {
    final cursor = storedImapFolderCursor(folder);
    cursor.highestModseq = newModseq;
    try {
      store.setFolderSyncState(
        accountId,
        folder.id,
        serializeImapFolderCursor(cursor),
      );
    } catch (_) {}
  }

  Future<void> _idleLoop(
    ImapSyncProvider idleProvider,
    String inboxRemoteId,
    void Function() onPush,
  ) async {
    final backoff = SyncBackoff();
    var connected = false;
    while (!_stopped) {
      if (backoff.isCircuitOpen) {
        await Future.delayed(backoff.currentDelay);
        continue;
      }
      if (!connected) {
        try {
          await idleProvider.connectRefreshingExpiredToken();
          connected = true;
          backoff.recordSuccess();
          onPush();
        } catch (_) {
          final delay = backoff.recordFailure();
          await Future.delayed(delay);
          continue;
        }
      }
      final event = await idleProvider.idleWait(
        inboxRemoteId,
        Duration(seconds: recommendedIdleWaitSecs(config.pollIntervalSecs)),
      );
      switch (event.kind) {
        case ImapIdleEventKind.newMail:
          onPush();
          backoff.recordSuccess();
        case ImapIdleEventKind.timeout:
          backoff.recordSuccess();
        case ImapIdleEventKind.error:
          try {
            await idleProvider.disconnect();
          } catch (_) {}
          connected = false;
          final delay = backoff.recordFailure();
          await Future.delayed(delay);
      }
    }
    try {
      await idleProvider.disconnect();
    } catch (_) {}
  }

  /// Connect, run the initial sync, then poll until stopped. When an
  /// [idleProvider] (a second connection) is supplied and the server
  /// supports IDLE, its pushes wake the poll loop early.
  Future<void> run({
    bool manualOnly = false,
    Stream<void>? triggers,
    ImapSyncProvider? idleProvider,
  }) async {
    _stopped = false;
    try {
      await provider.connectRefreshingExpiredToken();
    } catch (e) {
      _emitError('connection', 'Failed to connect: $e');
      return;
    }
    try {
      await initialSync();
    } catch (e) {
      _emitError('sync', 'Initial sync failed: $e');
    }
    if (manualOnly || config.manualOnly) {
      try {
        await provider.disconnect();
      } catch (_) {}
      return;
    }

    final wake = StreamController<void>.broadcast();
    final subscriptions = <StreamSubscription<void>>[];
    if (triggers != null) {
      subscriptions.add(triggers.listen((_) {
        if (!wake.isClosed) wake.add(null);
      }));
    }
    Future<void>? idleLoop;
    if (idleProvider != null) {
      var supportsIdle = false;
      try {
        supportsIdle = await provider.supportsIdle();
      } catch (_) {}
      if (supportsIdle) {
        final folders = store.listFoldersFull(accountId);
        FolderRecord? inbox;
        for (final folder in folders) {
          if (folder.role == 'inbox') {
            inbox = folder;
            break;
          }
        }
        if (inbox != null) {
          idleLoop = _idleLoop(idleProvider, inbox.remoteId, () {
            if (!wake.isClosed) wake.add(null);
          });
        }
      }
    }

    final backoff = SyncBackoff();
    var lastReconcile = DateTime.now();
    try {
      while (!_stopped) {
        final proceed = await _wait(config.pollInterval, wake.stream);
        if (!proceed) break;
        try {
          await pollNewMessagesForScope(ImapPollScope.realtime);
          backoff.recordSuccess();
        } catch (e) {
          _emitError('poll', 'Poll failed: $e');
          final delay = backoff.recordFailure();
          if (backoff.isCircuitOpen) {
            final p = await _wait(delay, wake.stream);
            if (!p) break;
          }
        }
        if (DateTime.now().difference(lastReconcile) >=
            config.reconcileInterval) {
          lastReconcile = DateTime.now();
          try {
            await pollNewMessagesForScope(ImapPollScope.full);
          } catch (_) {}
          for (final folder in store.listFoldersFull(accountId)) {
            try {
              await reconcileFolder(folder);
            } catch (_) {}
          }
        }
      }
    } finally {
      _stopped = true;
      for (final sub in subscriptions) {
        await sub.cancel();
      }
      await wake.close();
      if (idleLoop != null) {
        try {
          await idleLoop.timeout(const Duration(seconds: 2));
        } catch (_) {}
      }
      try {
        await provider.disconnect();
      } catch (_) {}
    }
  }

  Future<bool> _wait(Duration delay, Stream<void> wake) async {
    if (_stopped) return false;
    if (delay <= Duration.zero) return true;
    await Future.any<Object?>([
      Future<Object?>.delayed(delay, () => 'tick'),
      wake.first.then<Object?>((_) => 'wake'),
    ]);
    return !_stopped;
  }
}
