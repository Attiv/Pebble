/// POP3 sync worker; port of crates/pebble-mail/src/pop3_sync.rs.
///
/// POP3 has no folders, flags or server-side state: the worker owns
/// a single Inbox (plus local Archive/Trash), downloads messages it
/// has not seen, and remembers downloaded UIDLs in the account sync
/// state (`pop3_seen_uidls`) so locally deleted messages are not
/// downloaded again. Deviations from the Rust worker, shared with the
/// other Dart workers: no mutation lock (single isolate), and the
/// realtime foreground/background policy is simplified to the base
/// poll interval plus trigger stream (P3 session layer).
library;

import 'dart:async';
import 'dart:typed_data';

import 'mime_parser.dart';
import 'models.dart';
import 'pop3_provider.dart';
import 'store_write.dart';
import 'sync_common.dart';
import 'thread.dart';

const pop3SeenUidlsKey = 'pop3_seen_uidls';
const pop3InboxRemoteId = 'INBOX';

int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// select_pop3_messages_to_fetch: unknown UIDLs only, newest [limit]
/// of them, returned in ascending message-number order.
List<Pop3MessageRef> selectPop3MessagesToFetch(
  List<Pop3MessageRef> messages,
  Set<String> knownUidls,
  int limit,
) {
  final selected = [
    for (final message in messages)
      if (!knownUidls.contains(message.uid)) message,
  ];
  selected.sort((a, b) => b.number.compareTo(a.number));
  final kept = selected.take(limit).toList();
  kept.sort((a, b) => a.number.compareTo(b.number));
  return kept;
}

/// merge_seen_uidls: sorted union of known and freshly fetched UIDLs.
/// Unfetched remote messages are never added.
List<String> mergeSeenUidls(Set<String> knownUidls, List<String> fetchedUidls) {
  return {...knownUidls, ...fetchedUidls}.toList()..sort();
}

/// collect_message_reference_ids: whitespace-split ids from the
/// In-Reply-To and References headers.
List<String> collectMessageReferenceIds(MailMessage message) {
  final refs = <String>{};
  for (final header in [message.inReplyTo, message.referencesHeader]) {
    if (header == null) continue;
    for (final id in header.split(RegExp(r'\s+'))) {
      final trimmed = id.trim();
      if (trimmed.isNotEmpty) refs.add(trimmed);
    }
  }
  return refs.toList();
}

class Pop3SyncWorker {
  Pop3SyncWorker({
    required this.accountId,
    required this.provider,
    required this.store,
    required this.attachmentsDir,
    this.onMessage,
    this.onError,
    this.notifyOnStartup = false,
  });

  final String accountId;
  final Pop3SyncProvider provider;
  final PebbleStoreWriter store;
  final String attachmentsDir;
  final void Function(StoredMessageEvent event)? onMessage;
  final void Function(SyncErrorEvent event)? onError;

  /// with_startup_notifications: whether the very first sync may raise
  /// new-mail events (off by default; a failed first connection must
  /// not turn the first successful download into alerts either).
  final bool notifyOnStartup;

  bool _stopped = false;
  void stop() => _stopped = true;

  void _emitError(String kind, String message) {
    onError?.call(SyncErrorEvent(kind: kind, message: message));
  }

  /// ensure_pop3_folders: Inbox / local Archive / local Trash, each
  /// created only when no folder carries its role yet.
  FolderRecord ensurePop3Folders() {
    final existing = store.listFoldersFull(accountId);
    FolderRecord? inbox;
    for (final folder in existing) {
      if (folder.role == 'inbox') {
        inbox = folder;
        break;
      }
    }
    const specs = <(String, String, String, int)>[
      (pop3InboxRemoteId, 'Inbox', 'inbox', 0),
      ('__local_archive__', 'Archive', 'archive', 3),
      ('__local_trash__', 'Trash', 'trash', 5),
    ];
    for (final (remoteId, name, role, sortOrder) in specs) {
      if (existing.any((folder) => folder.role == role)) continue;
      final folder = FolderRecord(
        id: newId(),
        accountId: accountId,
        remoteId: remoteId,
        name: name,
        role: role,
        isSystem: true,
        sortOrder: sortOrder,
      );
      final id = store.insertFolder(folder);
      if (role == 'inbox') {
        inbox = FolderRecord(
          id: id,
          accountId: accountId,
          remoteId: remoteId,
          name: name,
          role: role,
          isSystem: true,
          sortOrder: sortOrder,
        );
      }
    }
    if (inbox == null) throw StateError('Failed to create POP3 Inbox');
    return inbox;
  }

  /// known_uidls: stored-in-Inbox UIDLs plus the persisted seen list,
  /// minus messages whose attachment records are incomplete (those
  /// must be fetched again for repair).
  Set<String> knownUidls(
    FolderRecord inbox,
    List<Pop3MessageRef> remoteMessages,
  ) {
    final remoteIds = [for (final message in remoteMessages) message.uid];
    final known = store
        .getExistingRemoteIdsInFolder(accountId, inbox.id, remoteIds)
        .toSet();
    final incomplete = store.getIncompleteAttachmentMessageMapByRemoteIds(
      accountId,
      remoteIds,
      folderId: inbox.id,
    );
    known.addAll(store.getPop3SeenUidls(accountId));
    known.removeWhere((remoteId) => incomplete.containsKey(remoteId));
    return known;
  }

  void persistSeenUidls(Set<String> knownUidls, List<String> fetchedUidls) {
    final merged = mergeSeenUidls(knownUidls, fetchedUidls);
    store.updateSyncState(accountId, (state) {
      state[pop3SeenUidlsKey] = merged;
    });
  }

  void storeMessage(
    FolderRecord inbox,
    Pop3MessageRef messageRef,
    Uint8List raw,
    bool notifyNew,
  ) {
    final parsed = parseRawEmail(raw);
    final incomplete = store.getIncompleteAttachmentMessageMapByRemoteIds(
      accountId,
      [messageRef.uid],
      folderId: inbox.id,
    );
    final repairedLocalId = incomplete[messageRef.uid];
    final repairing = repairedLocalId != null;
    final now = _nowSeconds();
    var msg = MailMessage(
      id: repairedLocalId ?? newId(),
      accountId: accountId,
      remoteId: messageRef.uid,
      messageIdHeader: parsed.messageIdHeader,
      inReplyTo: parsed.inReplyTo,
      referencesHeader: parsed.referencesHeader,
      threadId: null,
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
      remoteVersion: null,
      isDeleted: false,
      deletedAt: null,
      createdAt: now,
      updatedAt: now,
    );
    final refs = collectMessageReferenceIds(msg);
    final mappings = store.getThreadMappingsForRefs(accountId, refs);
    msg = msg.copyWith(threadId: computeThreadId(msg, mappings));
    var folderIds = [inbox.id];
    if (repairing) {
      // preserve_local_state_for_attachment_repair.
      final existing = store.getMessage(msg.id);
      if (existing != null) {
        msg = msg.copyWith(
          isRead: existing.isRead,
          isStarred: existing.isStarred,
          createdAt: existing.createdAt,
        );
      }
      folderIds = [
        inbox.id,
        for (final folderId in store.getMessageFolderIds(msg.id))
          if (folderId != inbox.id) folderId,
      ];
    }
    storeNewMessageWithAttachmentsAtomically(
      store,
      attachmentsDir,
      msg,
      folderIds,
      parsed.attachments,
    );
    onMessage?.call(
      StoredMessageEvent(
        message: msg,
        folderIds: folderIds,
        notify: notifyNew && !repairing,
        reconciliation: repairing,
      ),
    );
  }

  /// sync_once: one list+retrieve+store pass. Any failure aborts the
  /// pass before the seen list is persisted, so nothing is lost.
  Future<void> syncOnce({required int limit, required bool notifyNew}) async {
    final inbox = ensurePop3Folders();
    final (remoteMessages, fetchedMessages) =
        await provider.listAndRetrieveSelected(
          (refs) =>
              selectPop3MessagesToFetch(refs, knownUidls(inbox, refs), limit),
        );
    final fetchedUidls = <String>[];
    for (final (messageRef, raw) in fetchedMessages) {
      storeMessage(inbox, messageRef, raw, notifyNew);
      fetchedUidls.add(messageRef.uid);
    }
    final known = knownUidls(inbox, remoteMessages);
    persistSeenUidls(known, fetchedUidls);
  }

  Future<void> run({
    bool manualOnly = false,
    Duration pollInterval = const Duration(seconds: 15),
    Stream<void>? triggers,
    int initialFetchLimit = 50,
  }) async {
    _stopped = false;
    var baselineReady = false;
    try {
      await syncOnce(limit: initialFetchLimit, notifyNew: notifyOnStartup);
      baselineReady = true;
    } catch (e) {
      _emitError('sync', 'POP3 initial sync failed: $e');
    }
    if (manualOnly) return;

    final backoff = SyncBackoff();
    final triggerCompleter = StreamController<void>.broadcast();
    final subscription = triggers?.listen((_) {
      if (!triggerCompleter.isClosed) triggerCompleter.add(null);
    });
    try {
      while (!_stopped) {
        var delay = pollInterval;
        final backoffDelay = backoff.currentDelay;
        if (backoffDelay > delay) delay = backoffDelay;
        final raced = await Future.any<Object?>(
          [
            Future<Object?>.delayed(delay, () => 'tick'),
            if (triggers != null)
              triggerCompleter.stream.first.then<Object?>((_) => 'trigger'),
          ],
        );
        if (_stopped) break;
        final fromTrigger = raced == 'trigger';
        // Circuit-open cycles are skipped unless a trigger forces an
        // attempt (the Rust worker's bypass path).
        if (backoff.isCircuitOpen && !fromTrigger) continue;
        try {
          await syncOnce(limit: 50, notifyNew: baselineReady);
          backoff.recordSuccess();
          baselineReady = true;
        } catch (e) {
          _emitError('sync', 'POP3 poll failed: $e');
          backoff.recordFailure();
        }
      }
    } finally {
      await subscription?.cancel();
      await triggerCompleter.close();
    }
  }
}
