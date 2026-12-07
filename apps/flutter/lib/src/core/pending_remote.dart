/// Remote replay for queued mutations; port of
/// crates/pebble-mail/src/pending/remote.rs, the shared mutation
/// rules in mutation.rs, and the payload/folder helpers in
/// connections.rs. The OAuth-backed connector lives with the
/// session layer; this module depends on the [MailConnector]
/// interface so dispatch is testable with provider fakes.
library;

import 'gmail_provider.dart';
import 'imap_provider.dart';
import 'models.dart';
import 'outlook_provider.dart';
import 'pending.dart';
import 'store_write.dart';

/// PebbleError::Internal.
class MailInternalError implements Exception {
  MailInternalError(this.message);
  final String message;
  @override
  String toString() => message;
}

// --- mutation.rs ---

enum RemoteMutationOutcome {
  applied,
  queued,
  queuedLocalCommit,
  localOnly,
  failed,
}

bool remoteMutationAllowsLocalCommit(RemoteMutationOutcome outcome) =>
    outcome == RemoteMutationOutcome.applied ||
    outcome == RemoteMutationOutcome.queuedLocalCommit ||
    outcome == RemoteMutationOutcome.localOnly;

/// queue_pending_remote_op: queue the op and immediately mark it
/// failed with the attempt's error, so it becomes visible and
/// backoff-scheduled.
RemoteMutationOutcome queuePendingRemoteOp(
  PebbleStoreWriter store,
  MailMessage message,
  String opType,
  Object? payload,
  String error,
) {
  final opId = queuePendingMailOp(store, message, opType, payload);
  store.markPendingMailOpFailed(opId, error);
  return RemoteMutationOutcome.queued;
}

RemoteMutationOutcome queuePendingRemoteOpForLocalCommit(
  PebbleStoreWriter store,
  MailMessage message,
  String opType,
  Object? payload,
  String error,
) {
  queuePendingRemoteOp(store, message, opType, payload, error);
  return RemoteMutationOutcome.queuedLocalCommit;
}

String queuedRemoteError(String opType, String error) =>
    'Remote $opType failed and was queued for retry: $error';

bool remoteDeleteIsAlreadyAbsent(Object error) {
  final message = error.toString().toLowerCase();
  return message.contains('status 404') ||
      message.contains('404 not found') ||
      message.contains('message not found') ||
      message.contains('no such message');
}

/// classify_remote_delete_result: a permanent delete of an already
/// absent message counts as success.
Future<void> classifyRemoteDeleteResult(
  Future<void> result,
  bool permanent,
) async {
  try {
    await result;
  } catch (e) {
    if (permanent && remoteDeleteIsAlreadyAbsent(e)) return;
    rethrow;
  }
}

// --- connections.rs helpers ---

String? stringField(Map<String, dynamic> payload, String key) {
  final value = payload[key];
  return value is String ? value : null;
}

List<String>? stringArray(Map<String, dynamic> payload, String key) {
  final value = payload[key];
  if (value is List) {
    return [for (final item in value) if (item is String) item];
  }
  return null;
}

FolderRecord findFolderByRole(
  PebbleStoreWriter store,
  String accountId,
  String role,
) {
  for (final folder in store.listFoldersFull(accountId)) {
    if (folder.role == role) return folder;
  }
  final label = role.isEmpty ? role : '${role[0].toUpperCase()}${role.substring(1)}';
  throw MailInternalError('No $label folder found');
}

/// find_message_folder (connections.rs free function): the first of
/// the message's junction folder ids that resolves to a folder.
FolderRecord findMessageFolder(
  PebbleStoreWriter store,
  String messageId,
  String accountId,
) {
  final folderIds = store.getMessageFolderIds(messageId);
  if (folderIds.isEmpty) {
    throw MailInternalError('Message not found in any folder');
  }
  final folders = store.listFoldersFull(accountId);
  for (final folderId in folderIds) {
    for (final folder in folders) {
      if (folder.id == folderId) return folder;
    }
  }
  throw MailInternalError('Message folder not found');
}

/// The MailConnections::find_message_folder method variant: the
/// first folder in list order linked to the message.
FolderRecord findMessageFolderInListOrder(
  PebbleStoreWriter store,
  String messageId,
  String accountId,
) {
  final ids = store.getMessageFolderIds(messageId);
  for (final folder in store.listFoldersFull(accountId)) {
    if (ids.contains(folder.id)) return folder;
  }
  throw MailInternalError('Message folder not found');
}

/// Authenticated provider connections (connections.rs
/// MailConnections). The OAuth implementation arrives with the
/// session layer; tests substitute fakes.
abstract class MailConnector {
  Future<GmailProvider> connectGmail(String accountId);
  Future<OutlookProvider> connectOutlook(String accountId);
  Future<ImapWriteProvider> connectImap(String accountId);

  /// Disconnect after an IMAP replay (only meaningful for IMAP).
  Future<void> releaseImap(ImapWriteProvider provider) async {}
}

int _parseUid(MailMessage message) {
  final uid = int.tryParse(message.remoteId);
  if (uid == null) {
    throw MailInternalError(
      'Invalid IMAP UID: ${message.remoteId.isEmpty ? 'cannot parse integer from empty string' : 'invalid digit found in string'}',
    );
  }
  return uid;
}

String _sourceFolderRemoteId(
  PebbleStoreWriter store,
  MailMessage message,
  Map<String, dynamic> payload,
) {
  final fromPayload = stringField(payload, 'source_folder_remote_id');
  if (fromPayload != null) return fromPayload;
  try {
    return findMessageFolder(store, message.id, message.accountId).remoteId;
  } catch (_) {
    throw MailInternalError('No source folder for pending op');
  }
}

String _targetFolderRemoteId(
  PebbleStoreWriter store,
  MailMessage message,
  Map<String, dynamic> payload,
  String fallbackRole,
) {
  final direct = stringField(payload, 'target_folder_remote_id') ??
      stringField(payload, 'archive_folder_remote_id') ??
      stringField(payload, 'trash_folder_remote_id');
  if (direct != null) return direct;
  final folderId = stringField(payload, 'target_folder_id') ??
      stringField(payload, 'archive_folder_id');
  if (folderId != null) {
    for (final folder in store.listFoldersFull(message.accountId)) {
      if (folder.id == folderId) return folder.remoteId;
    }
  }
  try {
    return findFolderByRole(store, message.accountId, fallbackRole).remoteId;
  } catch (_) {
    throw MailInternalError('No target folder for pending op');
  }
}

FolderRecord? _restoreSourceFolder(
  PebbleStoreWriter store,
  MailMessage message,
  Map<String, dynamic> payload,
) {
  // Legacy queued restores may have already moved the local message
  // to Inbox.
  final id = stringField(payload, 'source_folder_id');
  if (id != null) {
    for (final folder in store.listFoldersFull(message.accountId)) {
      if (folder.id == id) return folder;
    }
  }
  try {
    return findMessageFolder(store, message.id, message.accountId);
  } catch (_) {
    return null;
  }
}

/// replay_remote_update_flags (connections.rs).
Future<void> replayRemoteUpdateFlags({
  required MailConnector connections,
  required PebbleStoreWriter store,
  required String providerType,
  required MailMessage message,
  required Map<String, dynamic> payload,
  required bool? isRead,
  required bool? isStarred,
}) async {
  switch (providerType) {
    case 'gmail':
      final add = stringArray(payload, 'add_labels') ??
          [
            if (isRead == false) 'UNREAD',
            if (isStarred == true) 'STARRED',
          ];
      final remove = stringArray(payload, 'remove_labels') ??
          [
            if (isRead == true) 'UNREAD',
            if (isStarred == false) 'STARRED',
          ];
      if (add.isEmpty && remove.isEmpty) return;
      final provider = await connections.connectGmail(message.accountId);
      await provider.modifyLabels(message.remoteId, add, remove);
    case 'outlook':
      final provider = await connections.connectOutlook(message.accountId);
      if (isRead != null) {
        await provider.updateReadStatus(message.remoteId, isRead);
      }
      if (isStarred != null) {
        await provider.updateFlagStatus(message.remoteId, isStarred);
      }
    case 'imap':
      String? folderRemoteId = stringField(payload, 'folder_remote_id');
      if (folderRemoteId == null) {
        try {
          folderRemoteId = findMessageFolderInListOrder(
            store,
            message.id,
            message.accountId,
          ).remoteId;
        } catch (_) {
          throw MailInternalError('Pending update_flags has no IMAP folder');
        }
      }
      final uid = _parseUid(message);
      final imap = await connections.connectImap(message.accountId);
      try {
        await imap.setFlags(
          folderRemoteId,
          uid,
          isRead: isRead,
          isStarred: isStarred,
        );
      } finally {
        await connections.releaseImap(imap);
      }
    case 'pop3':
      return;
    default:
      throw UnsupportedProviderError('Unknown provider: $providerType');
  }
}

/// replay_remote_mutation: replay a non-send remote operation
/// before the host commits local state. Returns the new remote id
/// for moves whose host-side commit needs it.
Future<String?> replayRemoteMutation({
  required MailConnector connections,
  required PebbleStoreWriter store,
  required String providerType,
  required MailMessage message,
  required String opType,
  required Map<String, dynamic> payload,
}) async {
  switch (opType) {
    case 'update_flags':
      await replayRemoteUpdateFlags(
        connections: connections,
        store: store,
        providerType: providerType,
        message: message,
        payload: payload,
        isRead: payload['is_read'] as bool?,
        isStarred: payload['is_starred'] as bool?,
      );
      return null;
    case 'archive':
      return _replayArchive(connections, store, providerType, message, payload);
    case 'unarchive':
    case 'restore':
      return _replayRestore(connections, store, providerType, message, payload);
    case 'delete':
      return _replayDelete(
        connections,
        store,
        providerType,
        message,
        payload,
        permanent: false,
      );
    case 'delete_permanent':
      return _replayDelete(
        connections,
        store,
        providerType,
        message,
        payload,
        permanent: true,
      );
    case 'move_to_folder':
      return _replayMoveToFolder(
        connections,
        store,
        providerType,
        message,
        payload,
      );
    default:
      throw MailInternalError('Unsupported pending mail op type: $opType');
  }
}

Future<String?> _replayArchive(
  MailConnector connections,
  PebbleStoreWriter store,
  String providerType,
  MailMessage message,
  Map<String, dynamic> payload,
) async {
  switch (providerType) {
    case 'gmail':
      final add = stringArray(payload, 'add_labels') ?? const <String>[];
      final remove = stringArray(payload, 'remove_labels') ?? const ['INBOX'];
      final provider = await connections.connectGmail(message.accountId);
      await provider.modifyLabels(message.remoteId, add, remove);
      return null;
    case 'outlook':
      final target = _targetFolderRemoteId(store, message, payload, 'archive');
      final provider = await connections.connectOutlook(message.accountId);
      final newRemoteId = await provider.moveMessage(message.remoteId, target);
      store.updateRemoteId(message.id, newRemoteId);
      return null;
    case 'imap':
      final source = _sourceFolderRemoteId(store, message, payload);
      final target = _targetFolderRemoteId(store, message, payload, 'archive');
      final uid = _parseUid(message);
      final imap = await connections.connectImap(message.accountId);
      try {
        final newUid = await imap.moveMessageWithDedup(
          source,
          uid,
          target,
          message.messageIdHeader,
        );
        return newUid.toString();
      } finally {
        await connections.releaseImap(imap);
      }
    case 'pop3':
      return null;
    default:
      throw UnsupportedProviderError('Unknown provider: $providerType');
  }
}

Future<String?> _replayRestore(
  MailConnector connections,
  PebbleStoreWriter store,
  String providerType,
  MailMessage message,
  Map<String, dynamic> payload,
) async {
  switch (providerType) {
    case 'gmail':
      final currentFolder = _restoreSourceFolder(store, message, payload);
      final provider = await connections.connectGmail(message.accountId);
      if (currentFolder != null && currentFolder.role == 'trash') {
        await provider.untrashMessage(message.remoteId);
      } else {
        await provider.modifyLabels(message.remoteId, const ['INBOX'], const []);
      }
      return null;
    case 'outlook':
      final provider = await connections.connectOutlook(message.accountId);
      final target = stringField(payload, 'target_folder_remote_id');
      final newRemoteId = target != null
          ? await provider.moveMessage(message.remoteId, target)
          : await provider.restoreMessage(message.remoteId);
      store.updateRemoteId(message.id, newRemoteId);
      return null;
    case 'imap':
      final source = _sourceFolderRemoteId(store, message, payload);
      final target = _targetFolderRemoteId(store, message, payload, 'inbox');
      final uid = _parseUid(message);
      final imap = await connections.connectImap(message.accountId);
      try {
        final newUid = await imap.moveMessageWithDedup(
          source,
          uid,
          target,
          message.messageIdHeader,
        );
        return newUid.toString();
      } finally {
        await connections.releaseImap(imap);
      }
    case 'pop3':
      return null;
    default:
      throw UnsupportedProviderError('Unknown provider: $providerType');
  }
}

Future<String?> _replayDelete(
  MailConnector connections,
  PebbleStoreWriter store,
  String providerType,
  MailMessage message,
  Map<String, dynamic> payload, {
  required bool permanent,
}) async {
  switch (providerType) {
    case 'gmail':
      final provider = await connections.connectGmail(message.accountId);
      await classifyRemoteDeleteResult(
        permanent
            ? provider.deleteMessagePermanently(message.remoteId)
            : provider.trashMessage(message.remoteId),
        permanent,
      );
      return null;
    case 'outlook':
      final provider = await connections.connectOutlook(message.accountId);
      if (permanent) {
        await classifyRemoteDeleteResult(
          provider.deleteMessagePermanently(message.remoteId),
          true,
        );
        return null;
      }
      return provider.trashMessage(message.remoteId);
    case 'imap':
      final source = _sourceFolderRemoteId(store, message, payload);
      final uid = _parseUid(message);
      final imap = await connections.connectImap(message.accountId);
      try {
        if (permanent) {
          await classifyRemoteDeleteResult(
            imap.deleteMessage(source, uid),
            true,
          );
          return null;
        }
        String? trashRemoteId = stringField(payload, 'trash_folder_remote_id');
        if (trashRemoteId == null) {
          try {
            trashRemoteId = findFolderByRole(
              store,
              message.accountId,
              'trash',
            ).remoteId;
          } catch (_) {}
        }
        if (trashRemoteId == null || trashRemoteId == source) {
          await classifyRemoteDeleteResult(
            imap.deleteMessage(source, uid),
            false,
          );
          return null;
        }
        try {
          final newUid = await imap.moveMessageWithDedup(
            source,
            uid,
            trashRemoteId,
            message.messageIdHeader,
          );
          return newUid.toString();
        } catch (e) {
          await classifyRemoteDeleteResult(
            Future<void>.error(e),
            false,
          );
          return null;
        }
      } finally {
        await connections.releaseImap(imap);
      }
    case 'pop3':
      return null;
    default:
      throw UnsupportedProviderError('Unknown provider: $providerType');
  }
}

Future<String?> _replayMoveToFolder(
  MailConnector connections,
  PebbleStoreWriter store,
  String providerType,
  MailMessage message,
  Map<String, dynamic> payload,
) async {
  switch (providerType) {
    case 'gmail':
      final add = stringArray(payload, 'add_labels') ??
          [
            if (stringField(payload, 'target_folder_remote_id') != null)
              stringField(payload, 'target_folder_remote_id')!,
          ];
      final remove = stringArray(payload, 'remove_labels') ?? const ['INBOX'];
      final provider = await connections.connectGmail(message.accountId);
      await provider.modifyLabels(message.remoteId, add, remove);
      return null;
    case 'outlook':
      final target = _targetFolderRemoteId(store, message, payload, 'inbox');
      final provider = await connections.connectOutlook(message.accountId);
      final newRemoteId = await provider.moveMessage(message.remoteId, target);
      return newRemoteId;
    case 'imap':
      final source = _sourceFolderRemoteId(store, message, payload);
      final target = _targetFolderRemoteId(store, message, payload, 'inbox');
      final uid = _parseUid(message);
      final imap = await connections.connectImap(message.accountId);
      try {
        final newUid = await imap.moveMessageWithDedup(
          source,
          uid,
          target,
          message.messageIdHeader,
        );
        return newUid.toString();
      } finally {
        await connections.releaseImap(imap);
      }
    case 'pop3':
      return null;
    default:
      throw UnsupportedProviderError('Unknown provider: $providerType');
  }
}
