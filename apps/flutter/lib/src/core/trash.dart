/// Empty-trash snapshot and execution; port of
/// crates/pebble-mail/src/session/trash.rs. The snapshot pins
/// the account, trash folder and message identities so a
/// concurrent change cannot widen the deletion scope; remote
/// failures after the first are converted into durable
/// delete_permanent pending ops instead of being retried
/// inline.
library;

import 'dart:convert';
import 'dart:io';

import 'connector.dart';
import 'gmail_provider.dart';
import 'imap_provider.dart';
import 'models.dart';
import 'outlook_provider.dart';
import 'pending.dart';
import 'pending_remote.dart';
import 'raw_message.dart';
import 'store_write.dart';

class TrashSnapshot {
  const TrashSnapshot({
    required this.profileDir,
    required this.accountId,
    required this.expectedEmail,
    required this.provider,
    required this.folderId,
    required this.folderRemoteId,
    required this.messages,
    this.role = 'trash',
  });

  final String profileDir;
  final String accountId;
  final String expectedEmail;
  final String provider;
  final String folderId;
  final String folderRemoteId;

  /// Folder role this snapshot empties ('trash' or 'spam').
  final String role;

  /// (message id, remote id) pairs in snapshot order.
  final List<(String, String)> messages;
}

class TrashCleanupResult {
  const TrashCleanupResult({
    required this.deleted,
    required this.queued,
    required this.failed,
    required this.skipped,
    required this.unreadCount,
  });

  final int deleted;
  final int queued;
  final int failed;
  final int skipped;
  final int unreadCount;
}

class TrashService {
  TrashService({
    required this.store,
    required this.connector,
    required this.profileDir,
    required this.attachmentsDir,
    this.onSearchRefresh,
  });

  final PebbleStoreWriter store;
  final PebbleMailConnector connector;
  final String profileDir;
  final String attachmentsDir;
  final void Function()? onSearchRefresh;

  TrashSnapshot prepareEmptyTrash(
    String accountId,
    String expectedEmail, {
    String role = 'trash',
  }) {
    final account = store.getFullAccount(accountId);
    if (account == null || account.email != expectedEmail) {
      throw MailValidationError('The original mailbox changed');
    }
    final folders = store.listFoldersFull(accountId);
    FolderRecord? trash;
    for (final folder in folders) {
      if (folder.role == role) {
        trash = folder;
        break;
      }
    }
    if (trash == null) {
      throw MailValidationError('The original mailbox changed');
    }
    final messages = <(String, String)>[];
    final seen = <String>{};
    var offset = 0;
    while (true) {
      final page = store.listFullMessagesByFolder(trash.id, 500, offset);
      if (page.isEmpty) break;
      for (final message in page) {
        if (message.accountId != accountId || !seen.add(message.id)) {
          throw MailValidationError('Trash snapshot changed');
        }
        messages.add((message.id, message.remoteId));
      }
      offset += page.length;
    }
    return TrashSnapshot(
      profileDir: profileDir,
      accountId: accountId,
      expectedEmail: expectedEmail,
      provider: account.provider,
      folderId: trash.id,
      folderRemoteId: trash.remoteId,
      messages: messages,
      role: role,
    );
  }

  Future<TrashCleanupResult> emptyTrash(TrashSnapshot snapshot) async {
    final account = store.getFullAccount(snapshot.accountId);
    if (account == null ||
        account.email != snapshot.expectedEmail ||
        account.provider != snapshot.provider) {
      throw MailValidationError('The original trash scope changed');
    }
    if (snapshot.profileDir != profileDir) {
      throw MailValidationError('The original trash scope changed');
    }
    final folders = store.listFoldersFull(snapshot.accountId);
    FolderRecord? trash;
    for (final folder in folders) {
      if (folder.id == snapshot.folderId) {
        trash = folder;
        break;
      }
    }
    if (trash == null ||
        trash.remoteId != snapshot.folderRemoteId ||
        trash.role != snapshot.role) {
      throw MailValidationError('The original trash scope changed');
    }
    final localOnly =
        snapshot.provider == 'pop3' ||
        snapshot.folderRemoteId.startsWith('__local_');
    var deleted = 0;
    var queued = 0;
    var failed = 0;
    var skipped = 0;
    var queueRest = false;
    final deletedIds = <String>[];
    GmailProvider? gmail;
    OutlookProvider? outlook;
    ImapProvider? imap;
    for (final (messageId, remoteId) in snapshot.messages) {
      final message = store.getMessage(messageId);
      var inTrash = false;
      if (message != null && message.accountId == snapshot.accountId) {
        for (final folderId in store.getMessageFolderIds(messageId)) {
          final folder = folders.where((f) => f.id == folderId).firstOrNull;
          if (folder != null && folder.role == snapshot.role) {
            inTrash = true;
          }
        }
      }
      if (message == null ||
          message.accountId != snapshot.accountId ||
          message.remoteId != remoteId ||
          !inTrash) {
        skipped++;
        continue;
      }
      if (!localOnly) {
        if (queueRest) {
          _queuePermanentDelete(message, snapshot);
          queued++;
          continue;
        }
        try {
          switch (snapshot.provider) {
            case 'gmail':
              gmail ??= await connector.connectGmail(snapshot.accountId);
              await gmail.deleteMessagePermanently(remoteId);
            case 'outlook':
              outlook ??= await connector.connectOutlook(snapshot.accountId);
              await outlook.deleteMessagePermanently(remoteId);
            case 'imap':
              imap ??= await connector.connectImap(
                snapshot.accountId,
              ) as ImapProvider;
              final uid = int.tryParse(remoteId);
              if (uid == null) {
                throw StateError('IMAP message has no numeric UID');
              }
              await imap.deleteMessage(snapshot.folderRemoteId, uid);
            default:
              throw StateError('Unsupported provider ${snapshot.provider}');
          }
        } catch (error) {
          if (remoteDeleteIsAlreadyAbsent(error)) {
            // Already gone remotely: counts as deleted.
          } else {
            queueRest = true;
            _queuePermanentDelete(message, snapshot);
            queued++;
            continue;
          }
        }
      }
      store.hardDeleteMessages([messageId]);
      deleted++;
      deletedIds.add(messageId);
    }
    if (imap != null) {
      await connector.releaseImap(imap);
    }
    try {
      onSearchRefresh?.call();
    } catch (_) {
      // The store retains search markers if the index cannot be
      // refreshed now.
    }
    for (final messageId in deletedIds) {
      final dir = Directory('$attachmentsDir/$messageId');
      try {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      } catch (_) {}
    }
    final unread = store.getUnreadCountsByAccount().values.fold(
      0,
      (sum, count) => sum + count,
    );
    return TrashCleanupResult(
      deleted: deleted,
      queued: queued,
      failed: failed,
      skipped: skipped,
      unreadCount: unread,
    );
  }

  void _queuePermanentDelete(MailMessage message, TrashSnapshot snapshot) {
    queuePendingMailOp(store, message, 'delete_permanent', {
      'source_folder_id': snapshot.folderId,
      'source_folder_remote_id': snapshot.folderRemoteId,
      'permanent': true,
    });
  }
}

/// Kept for callers that serialize snapshots across isolates.
String trashSnapshotToJson(TrashSnapshot snapshot) => jsonEncode({
  'profile': snapshot.profileDir,
  'account_id': snapshot.accountId,
  'expected_email': snapshot.expectedEmail,
  'provider': snapshot.provider,
  'folder_id': snapshot.folderId,
  'folder_remote_id': snapshot.folderRemoteId,
  'messages': [
    for (final (id, remoteId) in snapshot.messages) [id, remoteId],
  ],
});
