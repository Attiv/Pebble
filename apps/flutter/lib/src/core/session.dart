/// The writer session's mutation core; port of the MailSession
/// write paths in crates/pebble-mail/src/session.rs together with
/// session/moving.rs and session/lifecycle.rs. Account/settings/
/// sync/push surfaces live in their own modules; this file owns
/// flag writes, archive/restore, move, delete/restore and the
/// pending-op retry pass. Credential preparation is injected
/// (MailConnector from pending_remote.dart, an ImapConfig loader,
/// and an optional XOAUTH2 freshness hook) — the OAuth layer wires
/// the real implementations.
library;

import 'dart:convert';

import 'attachments.dart';
import 'compose.dart';
import 'flags.dart';
import 'imap_provider.dart';
import 'models.dart';
import 'pending.dart';
import 'pending_remote.dart';
import 'raw_message.dart';
import 'store_write.dart';

class MailFlagState {
  const MailFlagState({
    required this.isRead,
    required this.isStarred,
    required this.queued,
    required this.unreadCount,
  });
  final bool isRead;
  final bool isStarred;
  final bool queued;
  final int unreadCount;
}

class MailArchiveState {
  const MailArchiveState({
    required this.archived,
    required this.queued,
    required this.unreadCount,
  });
  final bool archived;
  final bool queued;
  final int unreadCount;
}

class MailLifecycleState {
  const MailLifecycleState({required this.queued, required this.unreadCount});
  final bool queued;
  final int unreadCount;
}

/// validate_remote_target (lifecycle.rs): whether the operation is
/// local-only; remote targets must be valid before credentials are
/// touched, so an unusable remote target is a validation error.
bool validateRemoteTarget(
  MailMessage message,
  FolderRecord source,
  FolderRecord? target,
  String provider,
) {
  if (provider == 'pop3' ||
      source.remoteId.startsWith('__local_') ||
      (target != null && target.remoteId.startsWith('__local_'))) {
    return true;
  }
  final uid = int.tryParse(message.remoteId);
  if (message.remoteId.trim().isEmpty ||
      (provider == 'imap' &&
          (uid == null ||
              uid <= 0 ||
              source.remoteId.trim().isEmpty ||
              (target != null && target.remoteId.trim().isEmpty)))) {
    throw MailValidationError('The remote mail action target is unavailable');
  }
  return false;
}

/// prepare_move (moving.rs): decide local-only and build the move
/// payload (with the Gmail label delta for Gmail accounts).
(bool, Map<String, dynamic>) prepareMove(
  MailMessage message,
  FolderRecord source,
  FolderRecord target,
  String provider,
) {
  final gmailSpam = provider == 'gmail' && target.role == 'spam';
  final bool localOnly;
  if (gmailSpam) {
    if (message.remoteId.trim().isEmpty) {
      throw MailValidationError('The remote move target is unavailable');
    }
    localOnly = false;
  } else {
    localOnly = validateRemoteTarget(message, source, target, provider);
  }
  if (!localOnly &&
      target.remoteId.trim().isEmpty &&
      !(provider == 'gmail' &&
          (target.role == 'spam' || target.role == 'archive'))) {
    throw MailValidationError('The remote move target is unavailable');
  }
  final payload = <String, dynamic>{
    'source_folder_id': source.id,
    'source_folder_remote_id': source.remoteId,
    'target_folder_id': target.id,
    'target_folder_remote_id': target.remoteId,
  };
  if (provider == 'gmail') {
    final delta = gmailMoveLabelDelta(source.remoteId, target.remoteId, target.role);
    payload['add_labels'] = delta.addLabels;
    payload['remove_labels'] = delta.removeLabels;
  }
  return (localOnly, payload);
}

/// Loads an IMAP account's config with fresh credentials (the
/// connector's implementation refreshes XOAUTH2 first, mirroring
/// session.rs running ensure_fresh_xoauth2 ahead of flag writes).
typedef ImapConfigLoader = Future<ImapConfig> Function(String accountId);

class MailSession {
  MailSession({
    required this.store,
    required this.connector,
    required this.loadImapConfig,
  });

  /// The writable store. Replaced by SuspendableMailSession
  /// across a suspend/resume cycle (the old handle is closed
  /// while the writer lease is lent to another client).
  PebbleStoreWriter store;
  final MailConnector connector;
  final ImapConfigLoader loadImapConfig;

  int unreadCount() {
    var total = 0;
    for (final count in store.getUnreadCountsByAccount().values) {
      total += count;
    }
    return total;
  }

  PendingMailOpsSummary pendingSummary() => store.pendingMailOpsSummary();

  MailFlagState _flagState(MessageWriteScope scope, bool queued) {
    final (message, _, _) = resolveMessageWriteScope(store, scope);
    return MailFlagState(
      isRead: message.isRead,
      isStarred: message.isStarred,
      queued: queued,
      unreadCount: unreadCount(),
    );
  }

  /// update_flags (session.rs): the remote writeback runs first;
  /// when it queued, the queued state is reported instead of the
  /// error; otherwise the local commit lands after acknowledgement.
  Future<MailFlagState> updateFlags(
    MessageWriteScope scope, {
    bool? isRead,
    bool? isStarred,
  }) async {
    if (isRead == null && isStarred == null) {
      throw MailValidationError('No mail flag change was requested');
    }
    final (_, _, provider) = resolveMessageWriteScope(store, scope);
    final update = prepareScopedFlagUpdate(
      store,
      scope,
      isRead: isRead,
      isStarred: isStarred,
      imapConfig:
          provider == 'imap' ? await loadImapConfig(scope.accountId) : null,
    );
    Object? writebackError;
    try {
      await update.writeback(
        connectGmail: connector.connectGmail,
        connectOutlook: connector.connectOutlook,
      );
    } catch (e) {
      writebackError = e;
    }
    if (update.wasQueued) {
      return _flagState(scope, true);
    }
    if (writebackError != null) throw writebackError;
    resolveMessageWriteScope(store, scope);
    update.commitLocal();
    return _flagState(scope, false);
  }

  /// archive_or_restore (session.rs): archive a message, or restore
  /// it when the selected folder is Archive. Network failures are
  /// queued, but local state changes only after provider
  /// acknowledgement.
  Future<MailArchiveState> archiveOrRestore(MessageWriteScope scope) async {
    final (message, source, provider) = resolveMessageWriteScope(store, scope);
    final restoring = source.role == 'archive';
    final targetRole = restoring ? 'inbox' : 'archive';
    FolderRecord? target;
    try {
      target = findFolderByRole(store, scope.accountId, targetRole);
    } on MailInternalError {
      if (restoring) rethrow;
      target = null;
    }
    final operation = restoring ? 'unarchive' : 'archive';
    final payload = <String, dynamic>{
      'source_folder_id': source.id,
      'source_folder_remote_id': source.remoteId,
      'add_labels': restoring ? ['INBOX'] : <String>[],
      'remove_labels': restoring ? <String>[] : ['INBOX'],
    };
    if (target != null) {
      payload['target_folder_id'] = target.id;
      payload['target_folder_remote_id'] = target.remoteId;
    }
    final localOnly = provider == 'pop3' ||
        source.remoteId.startsWith('__local_') ||
        (target != null && target.remoteId.startsWith('__local_')) ||
        (target == null && provider != 'gmail');
    String? remoteId;
    if (!localOnly) {
      if ((provider == 'gmail' || provider == 'outlook') &&
          message.remoteId.trim().isEmpty) {
        throw MailValidationError(
          'This local message has no remote archive target',
        );
      }
      if (provider == 'imap') {
        final uid = int.tryParse(message.remoteId);
        if (uid == null ||
            uid <= 0 ||
            source.remoteId.isEmpty ||
            target == null ||
            target.remoteId.isEmpty) {
          throw MailValidationError('The selected IMAP message is unavailable');
        }
      }
      try {
        remoteId = await replayRemoteMutation(
          connections: connector,
          store: store,
          providerType: provider,
          message: message,
          opType: operation,
          payload: payload,
        );
      } catch (e) {
        queuePendingRemoteOp(store, message, operation, payload, e.toString());
        return MailArchiveState(
          archived: restoring,
          queued: true,
          unreadCount: unreadCount(),
        );
      }
    }
    resolveMessageWriteScope(store, scope);
    if (target != null) {
      store.moveMessageToFolderWithRemoteId(message.id, target.id, remoteId: remoteId);
    } else {
      store.softDeleteMessage(message.id);
    }
    return MailArchiveState(
      archived: !restoring,
      queued: false,
      unreadCount: unreadCount(),
    );
  }

  /// move_to_folder (moving.rs): move only within the selected
  /// account; the remote identity is persisted before the local
  /// membership changes. The op is queued up-front so a crash mid-
  /// move still leaves a resumable record.
  Future<MailLifecycleState> moveToFolder(
    MessageWriteScope scope,
    String targetFolderId,
  ) async {
    final (message, source, provider) = resolveMessageWriteScope(store, scope);
    FolderRecord? target;
    for (final folder in store.listFoldersFull(scope.accountId)) {
      if (folder.id == targetFolderId) {
        target = folder;
        break;
      }
    }
    if (target == null) {
      throw MailValidationError('The move target is unavailable');
    }
    if (source.id == target.id) {
      return MailLifecycleState(queued: false, unreadCount: unreadCount());
    }
    final (localOnly, payload) = prepareMove(message, source, target, provider);
    String? remoteId;
    String? queuedId;
    if (!localOnly) {
      final id = queuePendingMailOp(store, message, 'move_to_folder', payload);
      store.markPendingMailOpInProgress(id);
      try {
        remoteId = await replayRemoteMutation(
          connections: connector,
          store: store,
          providerType: provider,
          message: message,
          opType: 'move_to_folder',
          payload: payload,
        );
      } catch (e) {
        store.markPendingMailOpFailed(id, e.toString());
        return MailLifecycleState(queued: true, unreadCount: unreadCount());
      }
      if (remoteId != null) {
        store.markPendingMailOpMoved(id, remoteId);
      } else {
        store.markPendingMailOpRemoteSucceeded(id);
      }
      queuedId = id;
    }
    resolveMessageWriteScope(store, scope);
    store.moveMessageToFolderWithRemoteId(message.id, target.id, remoteId: remoteId);
    if (queuedId != null) store.markPendingMailOpDone(queuedId);
    return MailLifecycleState(queued: false, unreadCount: unreadCount());
  }

  /// delete_message (lifecycle.rs): move to Trash, or permanently
  /// delete only from the selected Trash folder.
  Future<MailLifecycleState> deleteMessage(MessageWriteScope scope) =>
      _changeDeletedState(scope, false);

  /// restore_message: restore scoped Trash, Archive, or soft-
  /// deleted mail to this account's Inbox.
  Future<MailLifecycleState> restoreMessage(MessageWriteScope scope) =>
      _changeDeletedState(scope, true);

  Future<MailLifecycleState> _changeDeletedState(
    MessageWriteScope scope,
    bool restoring,
  ) async {
    final (message, source, provider) = restoring
        ? resolveMessageRestoreScope(store, scope)
        : resolveMessageWriteScope(store, scope);
    final permanent = !restoring && source.role == 'trash';
    final FolderRecord? target;
    if (permanent) {
      target = null;
    } else {
      target = store.findFolderByRoleOrNull(
        scope.accountId,
        restoring ? 'inbox' : 'trash',
      );
    }
    if (restoring && target == null) {
      throw MailValidationError('No restore target folder');
    }
    final operation = restoring
        ? 'restore'
        : (permanent ? 'delete_permanent' : 'delete');
    final payload = <String, dynamic>{
      'source_folder_id': source.id,
      'source_folder_remote_id': source.remoteId,
    };
    if (restoring) {
      payload['target_folder_id'] = target!.id;
      payload['target_folder_remote_id'] = target.remoteId;
    } else {
      payload['permanent'] = permanent;
      payload['trash_folder_id'] = target?.id;
      payload['trash_folder_remote_id'] = target?.remoteId;
    }
    final localOnly =
        (restoring && provider == 'imap' && target != null && target.id == source.id) ||
            validateRemoteTarget(message, source, target, provider);
    String? remoteId;
    if (!localOnly) {
      try {
        remoteId = await replayRemoteMutation(
          connections: connector,
          store: store,
          providerType: provider,
          message: message,
          opType: operation,
          payload: payload,
        );
      } catch (e) {
        queuePendingRemoteOp(store, message, operation, payload, e.toString());
        return MailLifecycleState(queued: true, unreadCount: unreadCount());
      }
    }
    if (restoring) {
      resolveMessageRestoreScope(store, scope);
    } else {
      resolveMessageWriteScope(store, scope);
    }
    if (permanent) {
      store.hardDeleteMessages([message.id]);
    } else if (target != null) {
      store.moveMessageToFolderWithRemoteId(message.id, target.id, remoteId: remoteId);
    } else {
      store.softDeleteMessageWithRemoteId(message.id, remoteId: remoteId);
    }
    return MailLifecycleState(queued: false, unreadCount: unreadCount());
  }

  /// retry_mail_mutations (session.rs): retry only the operations
  /// this writer can safely finalize. Acknowledged sends are
  /// finalized locally; sends are never redispatched.
  Future<PendingMailOpsPass> retryMailMutations() async {
    final ops = <PendingMailOp>[];
    for (final opType in [
      'update_flags',
      'archive',
      'unarchive',
      'restore',
      'delete',
      'delete_permanent',
      'move_to_folder',
      'send',
    ]) {
      final candidates = store.listRetryablePendingMailOps(20, opType: opType);
      for (final op in candidates) {
        if (opType == 'send') {
          var succeeded = false;
          try {
            succeeded = pendingRemoteSucceeded(op);
          } catch (_) {}
          if (!succeeded) continue;
        }
        ops.add(op);
      }
    }
    ops.sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
    final bounded = ops.length > 20 ? ops.sublist(0, 20) : ops;
    return processPendingMailOpsBatch(store, bounded, _replayMailMutation);
  }

  /// retry_flags: compatibility name for retryMailMutations.
  Future<PendingMailOpsPass> retryFlags() => retryMailMutations();

  Map<String, dynamic> _opPayload(PendingMailOp op, String invalidMessage) {
    final Object? decoded;
    try {
      decoded = jsonDecode(op.payloadJson);
    } catch (_) {
      throw MailValidationError(invalidMessage);
    }
    if (decoded is Map<String, dynamic>) {
      final inner = decoded['payload'];
      if (inner is Map<String, dynamic>) return inner;
      return decoded;
    }
    throw MailValidationError(invalidMessage);
  }

  Future<void> _replayMailMutation(PendingMailOp op) async {
    final message = store.getMessage(op.messageId);
    if (message == null) return;
    if (message.accountId != op.accountId) {
      throw MailValidationError('Queued message account does not match');
    }
    if (op.opType == 'send') {
      _finalizeComposeSend(op, message);
      return;
    }
    if (message.isDeleted && op.opType != 'restore') return;
    if (op.opType == 'update_flags') {
      await _replayFlag(op);
      return;
    }
    if (op.opType == 'delete' || op.opType == 'delete_permanent') {
      await _replayDelete(op, message);
      return;
    }
    final payload = _opPayload(op, 'Queued mail action is invalid');
    final moving = op.opType == 'move_to_folder';
    final sourceId = payload['source_folder_id'] as String?;
    if (sourceId == null) {
      throw MailValidationError('Queued source folder is unavailable');
    }
    final folders = store.listFoldersFull(op.accountId);
    FolderRecord? source;
    for (final folder in folders) {
      if (folder.id == sourceId) {
        source = folder;
        break;
      }
    }
    if (source == null) return;
    if (!store.getMessageFolderIds(message.id).contains(source.id)) return;
    if (!moving &&
        op.opType != 'archive' &&
        source.role != 'archive' &&
        !(op.opType == 'restore' &&
            (message.isDeleted || source.role == 'trash'))) {
      throw MailValidationError('Queued restore source is not restorable');
    }
    final targetRole = op.opType == 'archive' ? 'archive' : 'inbox';
    String? targetId = payload['target_folder_id'] as String?;
    targetId ??= moving ? null : payload['archive_folder_id'] as String?;
    if (targetId == null && !moving) {
      for (final folder in folders) {
        if (folder.role == targetRole) {
          targetId = folder.id;
          break;
        }
      }
    }
    if (targetId != null &&
        !folders.any(
          (folder) =>
              folder.id == targetId && (moving || folder.role == targetRole),
        )) {
      throw MailValidationError('Queued target folder is unavailable');
    }
    if (targetId == null && op.opType != 'archive') {
      throw MailValidationError('Queued restore target is unavailable');
    }
    final enriched = Map<String, dynamic>.of(payload);
    enriched['source_folder_remote_id'] = source.remoteId;
    FolderRecord? target;
    if (targetId != null) {
      for (final folder in folders) {
        if (folder.id == targetId) {
          target = folder;
          break;
        }
      }
      if (target != null) {
        enriched['target_folder_remote_id'] = target.remoteId;
      }
    }
    final scope = MessageWriteScope(
      accountId: op.accountId,
      folderId: source.id,
      messageId: message.id,
    );
    final (_, _, provider) = op.opType == 'restore'
        ? resolveMessageRestoreScope(store, scope)
        : resolveMessageWriteScope(store, scope);
    final bool localOnly;
    var effectivePayload = enriched;
    if (moving) {
      final moveTarget = target;
      if (moveTarget == null) {
        throw MailValidationError('Queued move target is unavailable');
      }
      if (source.id == moveTarget.id) return;
      final (preparedLocalOnly, preparedPayload) =
          prepareMove(message, source, moveTarget, provider);
      effectivePayload = preparedPayload;
      localOnly = preparedLocalOnly;
    } else {
      localOnly =
          (op.opType == 'restore' &&
                  provider == 'imap' &&
                  target != null &&
                  target.id == source.id) ||
              validateRemoteTarget(message, source, target, provider);
    }
    final remoteSucceeded = pendingRemoteSucceeded(op);
    final receipt = pendingMoveRemoteId(op);
    String? remoteId;
    if (remoteSucceeded) {
      remoteId = receipt;
    } else if (!localOnly) {
      remoteId = await replayRemoteMutation(
        connections: connector,
        store: store,
        providerType: provider,
        message: message,
        opType: op.opType,
        payload: effectivePayload,
      );
      if (remoteId != null) {
        store.markPendingMailOpMoved(op.id, remoteId);
      } else {
        store.markPendingMailOpRemoteSucceeded(op.id);
      }
    }
    if (op.opType == 'restore') {
      resolveMessageRestoreScope(store, scope);
    } else {
      resolveMessageWriteScope(store, scope);
    }
    if (targetId != null) {
      store.moveMessageToFolderWithRemoteId(message.id, targetId, remoteId: remoteId);
    } else if (op.opType == 'archive') {
      store.softDeleteMessage(message.id);
    } else {
      throw MailValidationError('Queued restore target is unavailable');
    }
  }

  Future<void> _replayDelete(PendingMailOp op, MailMessage message) async {
    final permanent = op.opType == 'delete_permanent';
    final payload = _opPayload(op, 'Queued delete is invalid');
    final payloadPermanent = payload['permanent'];
    if (payloadPermanent != null && payloadPermanent != permanent) {
      throw MailValidationError('Queued delete type does not match its payload');
    }
    final sourceId = payload['source_folder_id'] as String?;
    if (sourceId == null) {
      throw MailValidationError('Queued source folder is unavailable');
    }
    final folders = store.listFoldersFull(op.accountId);
    FolderRecord? source;
    for (final folder in folders) {
      if (folder.id == sourceId) {
        source = folder;
        break;
      }
    }
    if (source == null) return;
    if (!store.getMessageFolderIds(message.id).contains(source.id)) return;
    if (permanent) {
      if (source.role != 'trash') {
        throw MailValidationError('Queued permanent delete is not scoped to Trash');
      }
    } else if (source.role == 'trash') {
      return;
    }
    FolderRecord? target;
    if (!permanent) {
      final trashId = payload['trash_folder_id'] as String?;
      if (trashId != null) {
        for (final folder in folders) {
          if (folder.id == trashId) {
            target = folder;
            break;
          }
        }
        if (target == null) {
          throw MailValidationError('Queued Trash folder is unavailable');
        }
        if (target.role != 'trash') {
          throw MailValidationError('Queued delete target is not Trash');
        }
      } else {
        for (final folder in folders) {
          if (folder.role == 'trash') {
            target = folder;
            break;
          }
        }
      }
    }
    if (target != null && target.id == source.id) return;
    final scope = MessageWriteScope(
      accountId: op.accountId,
      folderId: source.id,
      messageId: message.id,
    );
    final (_, _, provider) = resolveMessageWriteScope(store, scope);
    final localOnly = validateRemoteTarget(message, source, target, provider);
    final enriched = Map<String, dynamic>.of(payload);
    enriched['source_folder_remote_id'] = source.remoteId;
    enriched['trash_folder_id'] = target?.id;
    enriched['trash_folder_remote_id'] = target?.remoteId;
    final remoteSucceeded = pendingRemoteSucceeded(op);
    final receipt = pendingMoveRemoteId(op);
    String? remoteId;
    if (remoteSucceeded) {
      remoteId = receipt;
    } else if (!localOnly) {
      remoteId = await replayRemoteMutation(
        connections: connector,
        store: store,
        providerType: provider,
        message: message,
        opType: op.opType,
        payload: enriched,
      );
      if (remoteId != null) {
        store.markPendingMailOpMoved(op.id, remoteId);
      } else {
        store.markPendingMailOpRemoteSucceeded(op.id);
      }
    }
    resolveMessageWriteScope(store, scope);
    if (permanent) {
      store.hardDeleteMessages([message.id]);
    } else if (target != null) {
      store.moveMessageToFolderWithRemoteId(message.id, target.id, remoteId: remoteId);
    } else {
      store.softDeleteMessageWithRemoteId(message.id, remoteId: remoteId);
    }
  }

  Future<void> _replayFlag(PendingMailOp op) async {
    final message = store.getMessage(op.messageId);
    if (message == null) return;
    if (message.isDeleted) return;
    if (message.accountId != op.accountId) {
      throw MailValidationError('Queued message account does not match');
    }
    if (store.getAccountRecord(op.accountId) == null) return;
    final payload = _opPayload(op, 'Queued flag payload is invalid');
    final expected = payload['expected_remote_id'];
    if (expected != null && expected != message.remoteId) {
      throw MailValidationError('Queued message identity changed');
    }
    final isRead = payload['is_read'] as bool?;
    final isStarred = payload['is_starred'] as bool?;
    if (isRead == null && isStarred == null) {
      throw MailValidationError('Queued flag payload has no change');
    }
    final wantedRemoteId = payload['folder_remote_id'] as String?;
    final memberships = store.getMessageFolderIds(message.id);
    FolderRecord? folder;
    for (final candidate in store.listFoldersFull(op.accountId)) {
      if (!memberships.contains(candidate.id)) continue;
      if (wantedRemoteId != null && candidate.remoteId != wantedRemoteId) continue;
      folder = candidate;
      break;
    }
    if (folder == null) {
      throw MailValidationError('Queued message folder is unavailable');
    }
    final scope = MessageWriteScope(
      accountId: op.accountId,
      folderId: folder.id,
      messageId: message.id,
    );
    final (_, _, provider) = resolveMessageWriteScope(store, scope);
    await replayRemoteUpdateFlags(
      connections: connector,
      store: store,
      providerType: provider,
      message: message,
      payload: payload,
      isRead: isRead,
      isStarred: isStarred,
    );
    final (stillCurrent, _, _) = resolveMessageWriteScope(store, scope);
    if (expected != null && expected != stillCurrent.remoteId) {
      throw MailValidationError('Queued message identity changed');
    }
    store.updateMessageFlags(message.id, isRead: isRead, isStarred: isStarred);
  }

  /// finalize_compose_send (session/compose.rs): local
  /// finalization of an acknowledged send.
  void _finalizeComposeSend(PendingMailOp op, MailMessage message) {
    MailValidationError invalid() =>
        MailValidationError('The compose request is unavailable or invalid');
    bool succeeded;
    try {
      succeeded = pendingRemoteSucceeded(op);
    } catch (_) {
      succeeded = false;
    }
    if (!succeeded) throw invalid();
    final Map<String, dynamic> payload;
    try {
      payload = _opPayload(op, 'unused');
    } catch (_) {
      throw invalid();
    }
    final deletePlaceholder = sendFinalizeDeletesPlaceholder(payload);
    final attachments = deletePlaceholder
        ? store.listAttachmentsByMessage(message.id)
        : const <MailAttachmentRecord>[];
    String? sentFolderId;
    if (!deletePlaceholder) {
      sentFolderId = payload['sent_folder_id'] as String? ??
          ensureLocalOutgoingFolder(store, op.accountId, LocalOutgoingState.sent).id;
      final exists = store
          .listFoldersFull(op.accountId)
          .any((folder) => folder.id == sentFolderId);
      if (!exists) throw invalid();
    }
    store.completeOutgoingSend(message.id, op.id, sentFolderId);
    cleanupStagedAttachmentRecords(attachments);
    store.addSearchPending(
      [message.id],
      deletePlaceholder ? 'delete' : 'upsert',
    );
  }
}
