/// Shared rule application for persisted sync events; port of
/// crates/pebble-mail/src/ingest_rules.rs. Remote-capable actions
/// (mark read, archive, move) are queued as pending mail ops and
/// applied remotely by the retry pass; purely local accounts and
/// local folders fall back to the local mutation, exactly as in
/// Rust.
library;

import 'flags.dart';
import 'kanban.dart';
import 'models.dart';
import 'pending.dart';
import 'rules.dart';
import 'store_write.dart';

/// apply_ingest_rules: reconciliation events are exempt (they
/// describe state that already exists remotely); each action is
/// isolated — one failing action never blocks the rest.
void applyIngestRules(
  PebbleStoreWriter store,
  RuleEngine engine,
  MailMessage message, {
  required bool reconciliation,
}) {
  if (reconciliation) return;
  for (final action in engine.evaluate(message)) {
    try {
      applyRuleAction(store, message.accountId, message.id, action);
    } catch (_) {
      // Rust logs a warning and continues with the next action.
    }
  }
}

/// apply_rule_action for a single action.
void applyRuleAction(
  PebbleStoreWriter store,
  String accountId,
  String messageId,
  RuleAction action,
) {
  final message = store.getMessage(messageId);
  if (message == null || message.accountId != accountId) {
    throw StateError("Message is outside the rule's account");
  }
  switch (action) {
    case RuleMarkRead():
      if (_queueRemoteRuleAction(store, message, action)) return;
      store.updateMessageFlags(messageId, isRead: true);
    case RuleArchive():
      if (_queueRemoteRuleAction(store, message, action)) return;
      final archive = store.findFolderByRoleOrNull(accountId, 'archive');
      if (archive != null) {
        store.moveMessageToFolderWithRemoteId(messageId, archive.id);
      } else {
        store.softDeleteMessage(messageId);
      }
    case RuleAddLabel(:final label):
      store.addLabel(messageId, label);
    case RuleMoveToFolder(:final folderName):
      if (_queueRemoteRuleAction(store, message, action)) return;
      final target = store.findFolderByName(accountId, folderName);
      if (target != null) {
        store.moveMessageToFolderWithRemoteId(messageId, target.id);
      }
    case RuleSetKanbanColumn(:final column):
      moveToKanban(store, messageId, column);
  }
}

/// queue_remote_rule_action: true when the action was queued for
/// remote application (the caller then skips the local mutation).
bool _queueRemoteRuleAction(
  PebbleStoreWriter store,
  MailMessage message,
  RuleAction action,
) {
  final accountId = message.accountId;
  final account = store.getAccountRecord(accountId);
  if (account == null) return false;
  final provider = account.provider;
  if (provider == 'pop3') return false;
  final folderIds = store.getMessageFolderIds(message.id);
  FolderRecord? sourceFolder;
  if (folderIds.isNotEmpty) {
    final first = folderIds.first;
    for (final folder in store.listFoldersFull(accountId)) {
      if (folder.id == first) {
        sourceFolder = folder;
        break;
      }
    }
  }
  switch (action) {
    case RuleMarkRead():
      if (provider == 'imap' &&
          (sourceFolder?.remoteId.startsWith('__local_') ?? false)) {
        return false;
      }
      final payload = <String, Object?>{
        'is_read': true,
        'is_starred': null,
      };
      if (provider == 'gmail') {
        payload['add_labels'] = <String>[];
        payload['remove_labels'] = ['UNREAD'];
      }
      if (sourceFolder != null) {
        payload['folder_remote_id'] = sourceFolder.remoteId;
      }
      queuePendingMailOp(store, message, 'update_flags', payload);
      return true;
    case RuleArchive():
      final archive = store.findFolderByRoleOrNull(accountId, 'archive');
      if (archive != null) {
        if (archive.remoteId.startsWith('__local_')) return false;
      } else if (provider != 'gmail') {
        return false;
      }
      final payload = <String, Object?>{
        'source_folder_id': sourceFolder?.id,
        'source_folder_remote_id': sourceFolder?.remoteId,
        'target_folder_id': archive?.id,
        'target_folder_remote_id': archive?.remoteId,
      };
      if (provider == 'gmail') {
        payload['add_labels'] = <String>[];
        payload['remove_labels'] = ['INBOX'];
      }
      queuePendingMailOp(store, message, 'archive', payload);
      return true;
    case RuleMoveToFolder(:final folderName):
      final target = store.findFolderByName(accountId, folderName);
      if (target == null) return false;
      if (target.remoteId.startsWith('__local_')) return false;
      final payload = <String, Object?>{
        'source_folder_id': sourceFolder?.id,
        'source_folder_remote_id': sourceFolder?.remoteId,
        'target_folder_id': target.id,
        'target_folder_remote_id': target.remoteId,
      };
      if (provider == 'gmail') {
        final delta = gmailMoveLabelDelta(
          sourceFolder?.remoteId,
          target.remoteId,
          target.role,
        );
        payload['add_labels'] = delta.addLabels;
        payload['remove_labels'] = delta.removeLabels;
      }
      queuePendingMailOp(store, message, 'move_to_folder', payload);
      return true;
    case RuleAddLabel() || RuleSetKanbanColumn():
      return false;
  }
}
