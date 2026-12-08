import 'dart:async';
import 'dart:convert';

import 'pebble_log.dart';

import 'gmail_provider.dart';
import 'models.dart';
import 'store_write.dart';
import 'sync_common.dart';
import 'thread.dart';

/// Gmail sync worker, ported from pebble-mail/src/gmail_sync.rs.
///
/// The Rust worker is driven by the session layer through channels; here
/// the session layer registers callbacks instead. The sync algorithms
/// (initial label sync, History-API delta sync, cursor discipline) follow
/// the original exactly: the history cursor only advances when a pass
/// completes with zero failures, and a 404 from the history endpoint
/// means the cursor expired and a full resync must run.
typedef TokenRefresher = Future<(String, int?)> Function();

class GmailLabelSyncOutcome {
  int storedCount = 0;
  int failureCount = 0;
}

enum GmailHistoryLabelAction { add, remove }

class GmailHistoryLabelMutation {
  const GmailHistoryLabelMutation(this.remoteId, this.labelId, this.action);
  final String remoteId;
  final String labelId;
  final GmailHistoryLabelAction action;
}

class GmailHistoryFlagChange {
  const GmailHistoryFlagChange(this.remoteId, this.isRead, this.isStarred);
  final String remoteId;
  final bool? isRead;
  final bool? isStarred;
}

class _HistoryBatch {
  const _HistoryBatch(this.entries, this.historyId, this.cursorExpired);
  final List<Map<String, dynamic>> entries;
  final String? historyId;
  final bool cursorExpired;
}

int _folderSyncPriority(FolderRecord folder) => switch (folder.role) {
  'inbox' => 0,
  'sent' => 1,
  'drafts' => 2,
  'trash' => 3,
  'spam' => 4,
  'archive' => 5,
  _ => 10,
};

List<String> buildSyncLabelIds(List<FolderRecord> folders) {
  final visible = folders
      .where(
        (f) =>
            !f.remoteId.startsWith('__local_') &&
            visibleLabelIds([f.remoteId]).isNotEmpty,
      )
      .toList();
  visible.sort((a, b) {
    var c = _folderSyncPriority(a).compareTo(_folderSyncPriority(b));
    if (c != 0) return c;
    c = a.sortOrder.compareTo(b.sortOrder);
    if (c != 0) return c;
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  });
  return [for (final f in visible) f.remoteId];
}

List<String> _resolveFolderIds(
  Map<String, String> foldersByRemote,
  List<String> labelIds,
  String fallbackFolderId,
) {
  final folderIds = <String>[];
  for (final labelId in labelIds) {
    final folderId = foldersByRemote[labelId];
    if (folderId != null && !folderIds.contains(folderId)) {
      folderIds.add(folderId);
    }
  }
  if (folderIds.isEmpty) folderIds.add(fallbackFolderId);
  return folderIds;
}

List<String> _collectRefIds(List<GmailFetchedMessage> messages) {
  final refs = <String>{};
  for (final fetched in messages) {
    for (final header in [
      fetched.message.inReplyTo,
      fetched.message.referencesHeader,
    ]) {
      if (header != null) {
        for (final id in header.split(RegExp(r'\s+'))) {
          final trimmed = id.trim();
          if (trimmed.isNotEmpty) refs.add(trimmed);
        }
      }
    }
  }
  return refs.toList();
}

/// Last event wins per (message, label), ordered by event sequence.
List<GmailHistoryLabelMutation> gmailHistoryLabelMutations(
  List<Map<String, dynamic>> entries,
) {
  var sequence = 0;
  final lastEvents = <(String, String), (int, GmailHistoryLabelAction)>{};
  for (final entry in entries) {
    for (final (key, action) in [
      ('labelsAdded', GmailHistoryLabelAction.add),
      ('labelsRemoved', GmailHistoryLabelAction.remove),
    ]) {
      final changes = entry[key] as List? ?? const [];
      for (final change in changes) {
        if (change is! Map<String, dynamic>) continue;
        final message = change['message'] as Map<String, dynamic>?;
        final id = message?['id'] as String?;
        if (id == null) continue;
        for (final labelId in (change['labelIds'] as List? ?? const [])) {
          lastEvents[(id, labelId as String)] = (sequence, action);
          sequence++;
        }
      }
    }
  }
  final events = lastEvents.entries.toList()
    ..sort((a, b) => a.value.$1.compareTo(b.value.$1));
  return [
    for (final e in events)
      GmailHistoryLabelMutation(e.key.$1, e.key.$2, e.value.$2),
  ];
}

List<GmailHistoryFlagChange> gmailHistoryFlagChanges(
  List<Map<String, dynamic>> entries,
) {
  final byMessage = <String, (int, bool?, bool?)>{};
  final mutations = gmailHistoryLabelMutations(entries);
  for (var sequence = 0; sequence < mutations.length; sequence++) {
    final mutation = mutations[sequence];
    final entry = byMessage[mutation.remoteId] ?? (sequence, null, null);
    var (seq, isRead, isStarred) = entry;
    seq = sequence;
    if (mutation.labelId == 'UNREAD') {
      isRead = mutation.action == GmailHistoryLabelAction.remove;
    } else if (mutation.labelId == 'STARRED') {
      isStarred = mutation.action == GmailHistoryLabelAction.add;
    }
    byMessage[mutation.remoteId] = (seq, isRead, isStarred);
  }
  final changes = byMessage.entries
      .where((e) => e.value.$2 != null || e.value.$3 != null)
      .toList()
    ..sort((a, b) => a.value.$1.compareTo(b.value.$1));
  return [
    for (final e in changes)
      GmailHistoryFlagChange(e.key, e.value.$2, e.value.$3),
  ];
}

class GmailSyncWorker {
  GmailSyncWorker({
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
  final GmailProvider provider;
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

  void _emitMessageRefresh(String messageId) {
    final message = store.getMessage(messageId);
    if (message == null) return;
    _emitMessage(
      StoredMessageEvent(
        message: message,
        folderIds: store.getMessageFolderIds(messageId),
        notify: false,
        reconciliation: false,
      ),
    );
  }

  Future<void> _ensureValidToken() async {
    final now = PebbleStoreWriter.nowSeconds();
    final expires = _tokenExpiresAt;
    final needsRefresh = expires != null && now >= expires - 300;
    if (!needsRefresh) return;
    final refresher = tokenRefresher;
    if (refresher == null) return;
    try {
      final (newToken, newExpiresAt) = await refresher();
      provider.setAccessToken(newToken);
      _tokenExpiresAt = newExpiresAt ?? now + 3600;
    } catch (e, stack) {
      _emitError('auth', 'Token refresh failed: $e');
      logPebbleError('gmail token refresh failed for account $accountId', e, stack);
      throw GmailException('Token refresh failed: $e');
    }
  }

  Future<void> refreshFolders() async {
    final folders = await provider.listFolders();
    for (final folder in folders) {
      store.insertFolder(
        FolderRecord(
          id: folder.id,
          accountId: accountId,
          remoteId: folder.remoteId,
          name: folder.name,
          folderType: folder.folderType,
          role: folder.role,
          parentId: folder.parentId,
          color: folder.color,
          isSystem: folder.isSystem,
          sortOrder: folder.sortOrder,
        ),
      );
    }
    for (final labelId in const [
      'CHAT',
      'IMPORTANT',
      'STARRED',
      'UNREAD',
      'CATEGORY_FORUMS',
      'CATEGORY_UPDATES',
      'CATEGORY_PERSONAL',
      'CATEGORY_PROMOTIONS',
      'CATEGORY_SOCIAL',
    ]) {
      store.deleteFolderByRemoteId(accountId, labelId);
    }
    final localFolders = store.listFoldersFull(accountId);
    final hasArchive = localFolders.any((f) => f.role == 'archive');
    if (!hasArchive) {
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
    }
  }

  bool _storeFetchedMessage(
    GmailFetchedMessage fetched,
    String fallbackFolderId,
    Map<String, String> threadMappings,
    Map<String, String> foldersByRemote,
    bool notify,
  ) {
    var message = fetched.message;
    final incomplete = store.getIncompleteAttachmentMessageMapByRemoteIds(
      accountId,
      [message.remoteId],
    );
    var repairingIncomplete = false;
    final localId = incomplete[message.remoteId];
    if (localId != null) {
      message = message.copyWith(id: localId);
      repairingIncomplete = true;
    }
    final threadId = computeThreadId(message, threadMappings);
    message = message.copyWith(threadId: threadId);
    final folderIds = _resolveFolderIds(
      foldersByRemote,
      fetched.visibleLabelIds,
      fallbackFolderId,
    );
    storeNewMessageWithAttachmentsAtomically(
      store,
      attachmentsDir,
      message,
      folderIds,
      fetched.attachments,
    );
    final mid = message.messageIdHeader;
    final tid = message.threadId;
    if (mid != null && tid != null) threadMappings[mid] = tid;
    _emitMessage(
      StoredMessageEvent(
        message: message,
        folderIds: folderIds,
        notify: notify && !repairingIncomplete,
        reconciliation: repairingIncomplete,
      ),
    );
    return true;
  }

  /// Run [tasks] with at most [limit] in flight, invoking [onResult] as
  /// each completes (mirrors buffer_unordered(10)).
  Future<void> _runPooled<T>(
    List<Future<T> Function()> tasks,
    int limit,
    void Function(T) onResult,
  ) async {
    var index = 0;
    Future<void> worker() async {
      while (index < tasks.length) {
        final task = tasks[index++];
        onResult(await task());
      }
    }

    await Future.wait([for (var i = 0; i < limit && i < tasks.length; i++) worker()]);
  }

  Future<GmailLabelSyncOutcome> syncLabel(
    String labelId,
    int limit,
    Map<String, String> foldersByRemote,
    Map<String, String> threadMappings,
    bool notifyNew,
  ) async {
    final outcome = GmailLabelSyncOutcome();
    final folderId = foldersByRemote[labelId];
    if (folderId == null) return outcome;

    final refs = <GmailMessageRef>[];
    String? pageToken;
    while (true) {
      final (page, next) = await provider.listMessageIds(labelId, limit, pageToken);
      refs.addAll(page);
      if (next != null && next.isNotEmpty) {
        pageToken = next;
      } else {
        break;
      }
    }
    if (refs.isEmpty) return outcome;

    final remoteIds = [for (final r in refs) r.id];
    final existing = store.getExistingMessageMapByRemoteIds(accountId, remoteIds);
    final incomplete = store.getIncompleteAttachmentMessageMapByRemoteIds(
      accountId,
      remoteIds,
    );

    final toFetch = <String>[];
    for (final ref in refs) {
      if (remoteMessageRequiresFetch(
        existing.containsKey(ref.id),
        incomplete.containsKey(ref.id),
      )) {
        toFetch.add(ref.id);
      } else if (existing.containsKey(ref.id)) {
        final localId = existing[ref.id]!;
        try {
          store.addMessageToFolder(localId, folderId);
          _emitMessageRefresh(localId);
        } catch (_) {
          outcome.failureCount++;
        }
      } else {
        toFetch.add(ref.id);
      }
    }

    await _runPooled<(String, GmailFetchedMessage?, Object?)>(
      [
        for (final gmailId in toFetch)
          () async {
            try {
              final fetched = await provider.fetchSyncMessage(gmailId, accountId);
              return (gmailId, fetched, null);
            } catch (e) {
              return (gmailId, null, e);
            }
          },
      ],
      10,
      (result) {
        final (gmailId, fetched, error) = result;
        if (error != null || fetched == null) {
          outcome.failureCount++;
          return;
        }
        try {
          _storeFetchedMessage(
            fetched,
            folderId,
            threadMappings,
            foldersByRemote,
            notifyNew,
          );
          outcome.storedCount++;
        } catch (_) {
          outcome.failureCount++;
        }
      },
    );
    return outcome;
  }

  Future<void> initialSync() async {
    await refreshFolders();
    final storedCursor = store.getSyncCursor(accountId);
    final notifyNew = storedCursor != null && storedCursor.trim().isNotEmpty;
    final (_, profileHistoryId) = await provider.getProfile();

    final allFolders = store.listFoldersFull(accountId);
    final labelsToSync = buildSyncLabelIds(allFolders);
    final foldersByRemote = {
      for (final f in allFolders) f.remoteId: f.id,
    };
    final limit = storedCursor != null ? 50 : 200;
    final threadMappings = store.getThreadMappings(accountId);
    var failureCount = 0;

    for (final labelId in labelsToSync) {
      try {
        final outcome = await syncLabel(
          labelId,
          limit,
          foldersByRemote,
          threadMappings,
          notifyNew,
        );
        failureCount += outcome.failureCount;
      } catch (_) {
        failureCount++;
      }
    }

    if (profileHistoryId.isNotEmpty && failureCount == 0) {
      store.setSyncCursor(accountId, profileHistoryId);
    }
  }

  Future<_HistoryBatch> _fetchHistory(String historyId) async {
    final entries = <Map<String, dynamic>>[];
    String? latestHistoryId;
    String? pageToken;
    while (true) {
      final url = StringBuffer(
        'https://www.googleapis.com/gmail/v1/users/me/history'
        '?startHistoryId=$historyId',
      );
      if (pageToken != null) url.write('&pageToken=$pageToken');
      final resp = await provider.get(url.toString());
      if (resp.statusCode == 404) {
        return const _HistoryBatch([], null, true);
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw GmailException(
          'Gmail history request failed with status ${resp.statusCode}: ${resp.body}',
        );
      }
      final Map<String, dynamic> page;
      try {
        page = jsonDecode(resp.body) as Map<String, dynamic>;
      } catch (e) {
        throw GmailException('Parse Gmail history response: $e');
      }
      for (final entry in (page['history'] as List? ?? const [])) {
        if (entry is Map<String, dynamic>) entries.add(entry);
      }
      final hid = page['historyId'];
      if (hid != null) latestHistoryId = hid.toString();
      final next = page['nextPageToken'] as String?;
      if (next != null && next.isNotEmpty) {
        pageToken = next;
      } else {
        break;
      }
    }
    return _HistoryBatch(entries, latestHistoryId, false);
  }

  Future<void> pollChanges() async {
    final cursor = store.getSyncCursor(accountId);
    if (cursor == null || cursor.isEmpty) {
      return initialSync();
    }
    final history = await _fetchHistory(cursor);
    if (history.cursorExpired) {
      store.updateSyncState(accountId, (s) => s['last_sync_cursor'] = null);
      return initialSync();
    }

    var failureCount = 0;
    final newIds = <String>[];
    final deletedIds = <String>[];
    for (final entry in history.entries) {
      for (final m in (entry['messagesAdded'] as List? ?? const [])) {
        final id = (m as Map<String, dynamic>)['message']?['id'] as String?;
        if (id != null) newIds.add(id);
      }
      for (final m in (entry['messagesDeleted'] as List? ?? const [])) {
        final id = (m as Map<String, dynamic>)['message']?['id'] as String?;
        if (id != null) deletedIds.add(id);
      }
    }

    final foldersByRemote = {
      for (final f in store.listFoldersFull(accountId)) f.remoteId: f.id,
    };

    for (final change in gmailHistoryFlagChanges(history.entries)) {
      try {
        final localId = store.findMessageIdByRemote(accountId, change.remoteId);
        if (localId == null) continue;
        store.updateMessageFlags(
          localId,
          isRead: change.isRead,
          isStarred: change.isStarred,
        );
        _emitMessageRefresh(localId);
      } catch (_) {
        failureCount++;
      }
    }

    for (final remoteId in deletedIds) {
      try {
        final localId = store.findMessageIdByRemote(accountId, remoteId);
        if (localId == null) continue;
        store.softDeleteMessage(localId);
        _emitMessageRefresh(localId);
      } catch (_) {
        failureCount++;
      }
    }

    for (final mutation in gmailHistoryLabelMutations(history.entries)) {
      if (visibleLabelIds([mutation.labelId]).isEmpty) continue;
      try {
        final localId = store.findMessageIdByRemote(accountId, mutation.remoteId);
        if (localId == null) continue;
        final folderId = foldersByRemote[mutation.labelId];
        if (folderId != null) {
          if (mutation.action == GmailHistoryLabelAction.add) {
            store.addMessageToFolder(localId, folderId);
          } else {
            store.removeMessageFromFolder(localId, folderId);
          }
        }
        _emitMessageRefresh(localId);
      } catch (_) {
        failureCount++;
      }
    }

    final deletedSet = deletedIds.toSet();
    final additions = newIds.where((id) => !deletedSet.contains(id)).toList();

    if (additions.isNotEmpty) {
      final existing = store.getExistingMessageMapByRemoteIds(accountId, additions);
      final incomplete = store.getIncompleteAttachmentMessageMapByRemoteIds(
        accountId,
        additions,
      );
      final toFetch = <String>[];
      for (final gid in additions) {
        if (remoteMessageRequiresFetch(
          existing.containsKey(gid),
          incomplete.containsKey(gid),
        )) {
          toFetch.add(gid);
        } else if (existing.containsKey(gid)) {
          _emitMessageRefresh(existing[gid]!);
        } else {
          toFetch.add(gid);
        }
      }

      if (toFetch.isNotEmpty) {
        final inboxFolderId = foldersByRemote['INBOX'] ?? '';
        final fetchedMessages = <GmailFetchedMessage>[];
        await _runPooled<(String, GmailFetchedMessage?, Object?)>(
          [
            for (final gmailId in toFetch)
              () async {
                try {
                  final fetched = await provider.fetchSyncMessage(gmailId, accountId);
                  return (gmailId, fetched, null);
                } catch (e) {
                  return (gmailId, null, e);
                }
              },
          ],
          10,
          (result) {
            final (_, fetched, error) = result;
            if (error != null) {
              // A 404 for a history-added message means it is already
              // gone again; the Rust worker does not count it.
              if (!error.toString().contains('status 404')) {
                failureCount++;
              }
              return;
            }
            if (fetched != null) fetchedMessages.add(fetched);
          },
        );

        final refIds = _collectRefIds(fetchedMessages);
        final threadMappings = store.getThreadMappingsForRefs(accountId, refIds);
        for (final fetched in fetchedMessages) {
          try {
            _storeFetchedMessage(
              fetched,
              inboxFolderId,
              threadMappings,
              foldersByRemote,
              true,
            );
          } catch (_) {
            failureCount++;
          }
        }
      }
    }

    final newHistoryId = history.historyId;
    if (newHistoryId != null) {
      if (failureCount == 0) {
        store.setSyncCursor(accountId, newHistoryId);
      }
    }
  }

  Future<void> _runPollCycle(SyncBackoff backoff, bool allowCircuitAttempt) async {
    if (backoff.isCircuitOpen && !allowCircuitAttempt) return;
    try {
      await _ensureValidToken();
    } catch (e) {
      backoff.recordFailure();
      return;
    }
    try {
      await pollChanges();
      backoff.recordSuccess();
    } catch (e) {
      _emitError('sync', 'Poll failed: $e');
      backoff.recordFailure();
    }
  }

  /// Startup pass + poll loop. Mirrors the Rust run(): existing accounts
  /// start from the History delta, new accounts from a full initial sync;
  /// a startup failure still enters the poll loop. The fine-grained
  /// realtime policy (foreground/background cadence) is applied by the
  /// session layer in P3; [pollInterval] is the base cadence here.
  Future<void> run({
    bool manualOnly = false,
    Duration pollInterval = const Duration(seconds: 60),
    Stream<void>? triggers,
  }) async {
    _stopped = false;
    try {
      await _ensureValidToken();
    } catch (e) {
      _emitError('auth', 'Token validation failed: $e');
      return;
    }
    final storedCursor = store.getSyncCursor(accountId);
    final useHistory = storedCursor != null && storedCursor.trim().isNotEmpty;
    try {
      if (useHistory) {
        await refreshFolders();
        await pollChanges();
      } else {
        await initialSync();
      }
    } catch (e) {
      _emitError('sync', 'Startup sync failed: $e');
    }
    if (manualOnly) return;

    final backoff = SyncBackoff();
    final triggerCompleter = StreamController<void>.broadcast();
    final subscription = triggers?.listen((_) {
      if (!triggerCompleter.isClosed) triggerCompleter.add(null);
    });
    try {
      while (!_stopped) {
        final delay = pollInterval;
        final raced = await Future.any<Object?>(
          [
            Future<Object?>.delayed(delay, () => 'tick'),
            if (triggers != null)
              triggerCompleter.stream.first.then<Object?>((_) => 'trigger'),
          ],
        );
        if (_stopped) break;
        await _runPollCycle(backoff, raced == 'tick');
      }
    } finally {
      await subscription?.cancel();
      await triggerCompleter.close();
    }
  }
}
