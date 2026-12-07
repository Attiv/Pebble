/// IMAP folder selection and XOAUTH2 account controls; port
/// of crates/pebble-mail/src/folders.rs and
/// session/account_controls.rs. The push-watch invalidation
/// and reconciliation steps are injected hooks (the push
/// subsystem lands in its own block); the search refresh after
/// a folder change is likewise a hook until P4.
library;

import 'dart:io';

import 'connector.dart';
import 'imap_provider.dart';
import 'models.dart';
import 'pending.dart';
import 'raw_message.dart';
import 'store_write.dart';
import 'sync_runtime.dart';
import 'xoauth2.dart';

class ImapSyncFolderSettings {
  const ImapSyncFolderSettings({
    required this.folders,
    required this.selectedRemoteIds,
  });

  final List<FolderRecord> folders;
  final List<String> selectedRemoteIds;
}

bool _isInbox(FolderRecord folder) =>
    folder.role == 'inbox' || folder.remoteId.toUpperCase() == 'INBOX';

/// selected_remote_ids_for_settings: the Inbox is always
/// selected; a null configuration selects everything.
List<String> selectedRemoteIdsForSettings(
  List<FolderRecord> folders,
  List<String>? configured,
) {
  final configuredSet = configured?.toSet();
  return [
    for (final folder in folders)
      if (_isInbox(folder) ||
          configuredSet == null ||
          configuredSet.contains(folder.remoteId))
        folder.remoteId,
  ];
}

/// apply_imap_sync_folders (folders.rs).
(ImapSyncFolderSettings, ImapFolderSelectionChange) applyImapSyncFolders(
  PebbleStoreWriter store,
  String accountId,
  List<FolderRecord> folders,
  List<String> selectedRemoteIds,
) {
  final available = {for (final folder in folders) folder.remoteId};
  final unknown = [
    for (final remoteId in selectedRemoteIds)
      if (!available.contains(remoteId)) remoteId,
  ];
  if (unknown.isNotEmpty) {
    throw MailValidationError('Unknown IMAP folders: ${unknown.join(', ')}');
  }
  final requested = selectedRemoteIds.toSet();
  final effective = [
    for (final folder in folders)
      if (_isInbox(folder) || requested.contains(folder.remoteId))
        folder.remoteId,
  ];
  if (!folders.any(_isInbox)) {
    throw MailValidationError('The IMAP server did not return an Inbox folder');
  }
  final change = store.applyImapFolderSelection(accountId, folders, effective);
  return (
    ImapSyncFolderSettings(folders: folders, selectedRemoteIds: effective),
    change,
  );
}

class AccountControlsService {
  AccountControlsService({
    required this.store,
    required this.connector,
    required this.runtime,
    required this.attachmentsDir,
    this.onSearchRefresh,
    this.onInvalidatePushWatches,
    this.onReconcilePushWatches,
  });

  final PebbleStoreWriter store;
  final PebbleMailConnector connector;
  final SyncRuntimeService runtime;
  final String attachmentsDir;
  final void Function()? onSearchRefresh;
  final void Function()? onInvalidatePushWatches;
  final Future<void> Function()? onReconcilePushWatches;

  void _requireManualImap(String accountId, String expectedEmail) {
    final account = store.getFullAccount(accountId);
    if (account == null) {
      throw MailValidationError('The mailbox is unavailable');
    }
    if (account.provider != 'imap' || account.email != expectedEmail) {
      throw MailValidationError('The original IMAP mailbox changed');
    }
  }

  Future<List<FolderRecord>> _discoverImapFolders(String accountId) async {
    final account = store.getFullAccount(accountId);
    if (account == null) throw StateError('Account not found: $accountId');
    if (account.provider != 'imap') {
      throw UnsupportedProviderError(
        'Folder selection is currently available for IMAP accounts',
      );
    }
    final provider = await connector.connectImap(accountId) as ImapProvider;
    try {
      return await provider.listFolders(accountId);
    } finally {
      await connector.releaseImap(provider);
    }
  }

  Future<ImapSyncFolderSettings> getImapSyncFolders(
    String accountId,
    String expectedEmail,
  ) async {
    _requireManualImap(accountId, expectedEmail);
    final folders = await _discoverImapFolders(accountId);
    final configured = store.getSelectedImapFolderRemoteIds(accountId);
    return ImapSyncFolderSettings(
      folders: folders,
      selectedRemoteIds: selectedRemoteIdsForSettings(folders, configured),
    );
  }

  Future<ImapSyncFolderSettings> updateImapSyncFolders(
    String accountId,
    String expectedEmail,
    List<String> selectedRemoteIds,
  ) async {
    await runtime.stopAccountSync(accountId);
    _requireManualImap(accountId, expectedEmail);
    final folders = await _discoverImapFolders(accountId);
    final (settings, change) =
        applyImapSyncFolders(store, accountId, folders, selectedRemoteIds);
    try {
      onSearchRefresh?.call();
    } catch (_) {
      // The transaction retains search markers if the index
      // cannot be refreshed now.
    }
    _cleanupMessageAttachments(change.deletedMessageIds);
    return settings;
  }

  /// cleanup_message_attachments: drop each deleted message's
  /// staged attachment directory.
  void _cleanupMessageAttachments(List<String> messageIds) {
    for (final messageId in messageIds) {
      final dir = Directory('$attachmentsDir/$messageId');
      try {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  Future<XOAuth2Status> getXoauth2Status(
    String accountId,
    String expectedEmail,
  ) async {
    _requireManualImap(accountId, expectedEmail);
    return connector.xoauth2.status(accountId);
  }

  Future<XOAuth2Status> setXoauth2Refresh(
    String accountId,
    String expectedEmail, {
    required String tenant,
    required String clientId,
    String? clientSecret,
    String? refreshToken,
  }) async {
    await runtime.stopAccountSync(accountId);
    _requireManualImap(accountId, expectedEmail);
    final tenantOk = tenant.length <= 253 &&
        tenant.codeUnits.every(
          (c) =>
              (c >= 0x30 && c <= 0x39) ||
              (c >= 0x41 && c <= 0x5a) ||
              (c >= 0x61 && c <= 0x7a) ||
              c == 0x2d ||
              c == 0x2e,
        );
    bool bounded(String? value) =>
        value == null ||
        (value.length <= 65536 && !value.runes.any((r) => r < 0x20 || r == 0x7f));
    if (!tenantOk ||
        clientId.length > 512 ||
        clientId.runes.any((r) => r < 0x20 || r == 0x7f) ||
        !bounded(clientSecret) ||
        !bounded(refreshToken)) {
      throw MailValidationError('Invalid XOAUTH2 settings');
    }
    onInvalidatePushWatches?.call();
    await connector.xoauth2.setRefresh(
      accountId,
      tenant: tenant,
      clientId: clientId,
      clientSecret: clientSecret,
      refreshToken: refreshToken,
    );
    final status = await connector.xoauth2.status(accountId);
    await onReconcilePushWatches?.call();
    return status;
  }
}
