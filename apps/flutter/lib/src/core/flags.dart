/// Single-message flag writes and write-scope resolution; port of
/// crates/pebble-mail/src/flags.rs (the scoped path the Flutter
/// session uses) plus gmail_move_label_delta from gmail_labels.rs.
library;

import 'compose.dart';
import 'gmail_provider.dart';
import 'imap_provider.dart';
import 'models.dart';
import 'outlook_provider.dart';
import 'pending_remote.dart';
import 'raw_message.dart';
import 'store_write.dart';

/// MessageWriteScope (flags.rs): the message being written, in the
/// context of one of its folders (null folder = the Inbox member).
class MessageWriteScope {
  const MessageWriteScope({
    required this.accountId,
    this.folderId,
    required this.messageId,
  });
  final String accountId;
  final String? folderId;
  final String messageId;
}

(MailMessage, FolderRecord, String) _resolveMessageScope(
  PebbleStoreWriter store,
  MessageWriteScope scope,
  bool allowDeleted,
) {
  MailValidationError unavailable() =>
      MailValidationError('The selected mailbox message is unavailable');
  final account = store.getAccountRecord(scope.accountId);
  if (account == null) throw unavailable();
  final message = store.getMessage(scope.messageId);
  if (message == null) throw unavailable();
  if (message.accountId != account.id || (message.isDeleted && !allowDeleted)) {
    throw unavailable();
  }
  final memberships = store.getMessageFolderIds(message.id);
  FolderRecord? folder;
  for (final candidate in store.listFoldersFull(account.id)) {
    if (!memberships.contains(candidate.id)) continue;
    final matches = scope.folderId != null
        ? candidate.id == scope.folderId
        : candidate.role == 'inbox';
    if (matches) {
      folder = candidate;
      break;
    }
  }
  if (folder == null) throw unavailable();
  return (message, folder, account.provider);
}

/// resolve_message_write_scope: deleted messages are unavailable.
(MailMessage, FolderRecord, String) resolveMessageWriteScope(
  PebbleStoreWriter store,
  MessageWriteScope scope,
) => _resolveMessageScope(store, scope, false);

/// resolve_message_restore_scope: deleted messages are allowed,
/// but the resolved context must actually be restorable.
(MailMessage, FolderRecord, String) resolveMessageRestoreScope(
  PebbleStoreWriter store,
  MessageWriteScope scope,
) {
  final context = _resolveMessageScope(store, scope, true);
  final (message, folder, _) = context;
  if (!message.isDeleted && folder.role != 'trash' && folder.role != 'archive') {
    throw MailValidationError('The selected message is not restorable');
  }
  return context;
}

sealed class WritebackInfo {
  const WritebackInfo();
}

class WritebackGmail extends WritebackInfo {
  const WritebackGmail(this.message);
  final MailMessage message;
}

class WritebackOutlook extends WritebackInfo {
  const WritebackOutlook(this.message);
  final MailMessage message;
}

class WritebackImap extends WritebackInfo {
  const WritebackImap(this.message, this.folderRemoteId, this.config);
  final MailMessage message;
  final String folderRemoteId;
  final ImapConfig config;
}

class WritebackNone extends WritebackInfo {
  const WritebackNone();
}

/// prepare_scoped_flag_update: fail closed — scoped hosts never
/// fall back to a local-only IMAP write.
PreparedFlagUpdate prepareScopedFlagUpdate(
  PebbleStoreWriter store,
  MessageWriteScope scope, {
  bool? isRead,
  bool? isStarred,
  ImapConfig? imapConfig,
}) {
  if (isRead == null && isStarred == null) {
    throw MailValidationError('No mail flag change was requested');
  }
  final (msg, folder, provider) = resolveMessageWriteScope(store, scope);
  if ((provider == 'gmail' || provider == 'outlook') &&
      msg.remoteId.trim().isEmpty) {
    throw MailValidationError('This local message has no remote flag target');
  }
  final WritebackInfo info;
  switch (provider) {
    case 'gmail':
      info = WritebackGmail(msg);
    case 'outlook':
      info = WritebackOutlook(msg);
    case 'pop3':
      info = const WritebackNone();
    case 'imap':
      final uid = int.tryParse(msg.remoteId);
      if (folder.remoteId.isEmpty || uid == null || uid <= 0) {
        throw MailValidationError('The selected IMAP message is unavailable');
      }
      if (imapConfig == null) {
        throw MailValidationError('The selected IMAP message is unavailable');
      }
      info = WritebackImap(msg, folder.remoteId, imapConfig);
    default:
      info = const WritebackNone();
  }
  return PreparedFlagUpdate(
    store: store,
    messageId: scope.messageId,
    isRead: isRead,
    isStarred: isStarred,
    info: info,
  );
}

/// A prepared flag change: the remote writeback runs first; the
/// local commit lands only after provider acknowledgement (or a
/// queue outcome that allows it).
class PreparedFlagUpdate {
  PreparedFlagUpdate({
    required this.store,
    required this.messageId,
    required this.isRead,
    required this.isStarred,
    required this.info,
  });

  final PebbleStoreWriter store;
  final String messageId;
  final bool? isRead;
  final bool? isStarred;
  final WritebackInfo info;
  bool _queued = false;

  bool get wasQueued => _queued;

  void commitLocal() {
    store.updateMessageFlags(messageId, isRead: isRead, isStarred: isStarred);
  }

  RemoteMutationOutcome _queue(
    MailMessage msg,
    Map<String, dynamic> payload,
    String error, {
    required bool forLocalCommit,
  }) {
    final outcome = forLocalCommit
        ? queuePendingRemoteOpForLocalCommit(store, msg, 'update_flags', payload, error)
        : queuePendingRemoteOp(store, msg, 'update_flags', payload, error);
    _queued = true;
    return outcome;
  }

  Future<void> writeback({
    required Future<GmailProvider> Function(String accountId) connectGmail,
    required Future<OutlookProvider> Function(String accountId) connectOutlook,
  }) async {
    final RemoteMutationOutcome outcome;
    switch (info) {
      case WritebackGmail(message: final msg):
        outcome = await _writebackGmail(msg, connectGmail);
      case WritebackOutlook(message: final msg):
        outcome = await _writebackOutlook(msg, connectOutlook);
      case WritebackImap(message: final msg, folderRemoteId: final folderRemoteId, config: final config):
        outcome = await _writebackImap(msg, folderRemoteId, config);
      case WritebackNone():
        outcome = RemoteMutationOutcome.localOnly;
    }
    if (!remoteMutationAllowsLocalCommit(outcome)) {
      throw SendNetworkError('Remote flag update was not applied');
    }
  }

  Future<RemoteMutationOutcome> _writebackGmail(
    MailMessage msg,
    Future<GmailProvider> Function(String accountId) connectGmail,
  ) async {
    final add = <String>[];
    final remove = <String>[];
    if (isRead != null) {
      (isRead! ? remove : add).add('UNREAD');
    }
    if (isStarred != null) {
      (isStarred! ? add : remove).add('STARRED');
    }
    if (add.isEmpty && remove.isEmpty) {
      return RemoteMutationOutcome.localOnly;
    }
    final payload = <String, dynamic>{
      'is_read': isRead,
      'is_starred': isStarred,
      'add_labels': add,
      'remove_labels': remove,
    };
    final GmailProvider provider;
    try {
      provider = await connectGmail(msg.accountId);
    } catch (e) {
      final outcome = _queue(msg, payload, e.toString(), forLocalCommit: true);
      if (!remoteMutationAllowsLocalCommit(outcome)) {
        throw queuedRemoteError('update_flags', e.toString());
      }
      return outcome;
    }
    try {
      await provider.modifyLabels(msg.remoteId, add, remove);
      return RemoteMutationOutcome.applied;
    } catch (e) {
      final outcome = _queue(msg, payload, e.toString(), forLocalCommit: false);
      if (!remoteMutationAllowsLocalCommit(outcome)) {
        throw queuedRemoteError('update_flags', e.toString());
      }
      return outcome;
    }
  }

  Future<RemoteMutationOutcome> _writebackOutlook(
    MailMessage msg,
    Future<OutlookProvider> Function(String accountId) connectOutlook,
  ) async {
    final payload = <String, dynamic>{
      'is_read': isRead,
      'is_starred': isStarred,
    };
    final OutlookProvider provider;
    try {
      provider = await connectOutlook(msg.accountId);
    } catch (e) {
      final outcome = _queue(msg, payload, e.toString(), forLocalCommit: true);
      if (!remoteMutationAllowsLocalCommit(outcome)) {
        throw queuedRemoteError('update_flags', e.toString());
      }
      return outcome;
    }
    // A failed write queues the op but still errors: the caller
    // must not present the flag as applied (flags.rs asymmetry).
    if (isRead != null) {
      try {
        await provider.updateReadStatus(msg.remoteId, isRead!);
      } catch (e) {
        final outcome = _queue(msg, payload, e.toString(), forLocalCommit: false);
        if (!remoteMutationAllowsLocalCommit(outcome)) {
          throw queuedRemoteError('update_flags', e.toString());
        }
        throw SendNetworkError('Remote flag update was not applied');
      }
    }
    if (isStarred != null) {
      try {
        await provider.updateFlagStatus(msg.remoteId, isStarred!);
      } catch (e) {
        final outcome = _queue(msg, payload, e.toString(), forLocalCommit: false);
        if (!remoteMutationAllowsLocalCommit(outcome)) {
          throw queuedRemoteError('update_flags', e.toString());
        }
        throw SendNetworkError('Remote flag update was not applied');
      }
    }
    return RemoteMutationOutcome.applied;
  }

  Future<RemoteMutationOutcome> _writebackImap(
    MailMessage msg,
    String folderRemoteId,
    ImapConfig config,
  ) async {
    final payload = <String, dynamic>{
      'folder_remote_id': folderRemoteId,
      'is_read': isRead,
      'is_starred': isStarred,
    };
    final uid = int.tryParse(msg.remoteId);
    if (uid == null) {
      final error = 'Invalid IMAP UID: ${msg.remoteId}';
      final outcome = _queue(msg, payload, error, forLocalCommit: false);
      if (!remoteMutationAllowsLocalCommit(outcome)) {
        throw queuedRemoteError('update_flags', error);
      }
      return outcome;
    }
    final provider = ImapProvider(config);
    try {
      await provider.connect();
    } catch (e) {
      final outcome = _queue(msg, payload, e.toString(), forLocalCommit: true);
      if (!remoteMutationAllowsLocalCommit(outcome)) {
        throw queuedRemoteError('update_flags', e.toString());
      }
      return outcome;
    }
    try {
      await provider.setFlags(folderRemoteId, uid, isRead: isRead, isStarred: isStarred);
      return RemoteMutationOutcome.applied;
    } catch (e) {
      final outcome = _queue(msg, payload, e.toString(), forLocalCommit: false);
      if (!remoteMutationAllowsLocalCommit(outcome)) {
        throw queuedRemoteError('update_flags', e.toString());
      }
      return outcome;
    } finally {
      try {
        await provider.disconnect();
      } catch (_) {}
    }
  }
}

/// gmail_move_label_delta (gmail_labels.rs).
class GmailLabelDelta {
  const GmailLabelDelta(this.addLabels, this.removeLabels);
  final List<String> addLabels;
  final List<String> removeLabels;
}

String? _validGmailLabel(String label) {
  final trimmed = label.trim();
  if (trimmed.isEmpty || trimmed.startsWith('__local_')) return null;
  return trimmed;
}

GmailLabelDelta gmailMoveLabelDelta(
  String? sourceRemoteId,
  String targetRemoteId,
  String? targetRole,
) {
  if (targetRole == 'spam') {
    return const GmailLabelDelta(['SPAM'], ['INBOX']);
  }
  if (targetRole == 'archive') {
    return const GmailLabelDelta([], ['INBOX']);
  }
  final target = _validGmailLabel(targetRemoteId);
  final source = sourceRemoteId == null ? null : _validGmailLabel(sourceRemoteId);
  final add = <String>[];
  if (target != null && !add.contains(target)) add.add(target);
  final remove = <String>[];
  if (source != null) {
    if (source != target && !remove.contains(source)) remove.add(source);
  } else {
    remove.add('INBOX');
  }
  remove.removeWhere(add.contains);
  return GmailLabelDelta(add, remove);
}
