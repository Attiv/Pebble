// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import 'dart:async';
import 'ios_profile_read.dart';
import 'dart:typed_data';

import 'platform_types.dart';

import 'dart:convert';
import 'dart:io';

import '../core/attachments.dart';
import '../core/models.dart' as core_models;
import '../core/platform_services.dart';
import '../core/privacy.dart';
import '../core/profile.dart';
import '../core/profile_queries.dart';
import '../core/search.dart';
import '../core/store_write.dart';
import 'mapping.dart';
import 'profile_reads.dart';
import 'writable_profile.dart';

import 'api/account_controls.dart';
import 'api/backup.dart';
import 'api/batch.dart';
import 'api/calendar.dart';
import 'api/compose.dart';
import 'api/contacts.dart';
import 'api/intelligence.dart';
import 'api/oauth_sign_in.dart';
import 'api/organizing.dart';
import 'api/push.dart';
import 'api/settings.dart';
import 'api/sync_runtime.dart';
import 'api/trash.dart';

/// Explicit editing bootstrap only; read-only profile APIs never call this.
Future<WritableMailProfile> openWritableMailProfile({
  required String profileDir,
}) => openDartWritableMailProfile(profileDir);

/// Isolated bootstrap smoke test only; the Dart core needs no setup.
Future<void> initialize() async {}

/// Lists display fields only; credentials are never exposed.
Future<List<AccountSummary>> listAccounts() async {
  final directory = await resolveProfileDirectory();
  return listAccountsFromProfile(profileDir: directory);
}

/// Resolves paths only; never creates a profile, profile id, or database.
Future<String> resolveProfileDirectory({String? platformDir}) async {
  final String fallback;
  if (Platform.isIOS || Platform.isAndroid || Platform.isMacOS) {
    if (platformDir == null) {
      throw 'Platform profile directory is unavailable';
    }
    fallback = platformDir;
  } else if (platformDir != null) {
    fallback = platformDir;
  } else if (Platform.isWindows) {
    final appData = Platform.environment['APPDATA'];
    if (appData == null || appData.isEmpty) {
      throw 'Platform profile directory is unavailable';
    }
    fallback = '$appData\\com.qingj01.pebble';
  } else {
    final xdg = Platform.environment['XDG_DATA_HOME'];
    final home = Platform.environment['HOME'];
    if (xdg != null && xdg.isNotEmpty) {
      fallback = '$xdg/com.qingj01.pebble';
    } else if (home != null && home.isNotEmpty) {
      fallback = '$home/.local/share/com.qingj01.pebble';
    } else {
      throw 'Platform profile directory is unavailable';
    }
  }
  if (!File(fallback).isAbsolute) {
    throw 'Platform profile directory must be absolute';
  }
  if (Platform.isIOS || Platform.isAndroid) return fallback;
  final exeDir = File(Platform.resolvedExecutable).parent.path;
  try {
    return resolveProfileDataDir(
      exeDir: exeDir,
      fallbackAppData: fallback,
      envProfileDir: Platform.environment[profileEnvVar],
    );
  } catch (_) {
    throw 'Profile directory could not be resolved';
  }
}

/// Reads the existing profile id and returns the stable storage namespace.
/// This bootstrap helper never creates a profile id or database.
Future<String> getProfileStorageNamespace({required String profileDir}) async {
  final trimmed = cleanProfileDir(profileDir);
  final directory = Directory(trimmed);
  if (trimmed.isEmpty || !directory.isAbsolute || !directory.existsSync()) {
    throw 'Existing absolute profile directory is unavailable';
  }
  final String id;
  try {
    id = File('$trimmed${Platform.pathSeparator}profile-id')
        .readAsStringSync()
        .trim();
  } catch (_) {
    throw 'Profile identity is unavailable';
  }
  final cleaned = cleanProfileDir(id);
  if (cleaned.isEmpty || cleaned.runes.any((r) => r < 0x20 || r == 0x7F)) {
    throw 'Profile identity is unavailable';
  }
  return profileStorageNamespace(cleaned);
}

/// Reads display-only account fields from an existing profile database.
Future<List<AccountSummary>> listAccountsFromProfile({
  required String profileDir,
}) => runProfileRead(profileDir, () async {
  final store = openProfileStoreReadOnly(profileDir);
  try {
    return [for (final account in store.listAccounts()) account.toFacade()];
  } catch (_) {
    throw 'Existing profile accounts could not be read';
  } finally {
    store.close();
  }
});

/// Reads the legacy badge scope without opening a writer or changing read flags.
Future<MailboxUnreadCounts> getMailboxUnreadCountsFromProfile({
  required String profileDir,
  String? accountId,
}) => runProfileRead(profileDir, () async {
  final store = openProfileStoreReadOnly(profileDir);
  try {
    var folders = <String, int>{};
    if (accountId != null) {
      final summaries = readFolderSummaries(store, accountId);
      try {
        final counts = store.folderUnreadCounts(accountId);
        folders = {
          for (final entry in counts.entries)
            if (summaries.any((folder) => folder.id == entry.key))
              entry.key: entry.value,
        };
      } catch (_) {
        throw 'Folder unread counts could not be loaded';
      }
    }
    final Map<String, int> accounts;
    try {
      accounts = store.unreadCountsByAccount();
    } catch (_) {
      throw 'Mailbox unread counts could not be loaded';
    }
    return MailboxUnreadCounts(
      accountId: accountId,
      accounts: accounts,
      folders: folders,
    );
  } finally {
    store.close();
  }
});

/// Lists stored folders only; unlike the legacy command, never seeds folders.
Future<List<FolderSummary>> listFoldersFromProfile({
  required String profileDir,
  required String accountId,
}) => runProfileRead(profileDir, () async {
  final store = openProfileStoreReadOnly(profileDir);
  try {
    return [
      for (final folder in readFolderSummaries(store, accountId))
        folder.toFacade(),
    ];
  } finally {
    store.close();
  }
});

void _validatePageSize(int limit) {
  if (limit < 1 || limit > 100) {
    throw 'Message page size must be between 1 and 100';
  }
}

/// Reads one account folder, or the selected accounts' inboxes when no folder is supplied.
Future<MessagePage> listMessagesFromProfile({
  required String profileDir,
  String? accountId,
  String? folderId,
  required int limit,
  required int offset,
}) => runProfileRead(profileDir, () async {
  _validatePageSize(limit);
  if (folderId != null && accountId == null) {
    throw 'A folder requires a mailbox account';
  }
  final store = openProfileStoreReadOnly(profileDir);
  final queries = openCompanionQueries(profileDir, store);
  try {
    final accountIds = accountId != null
        ? [accountId]
        : [for (final account in store.listAccounts()) account.id];
    final folderIds = <String>[];
    for (final id in accountIds) {
      final folders = readFolderSummaries(store, id);
      if (folderId != null) {
        if (!folders.any((folder) => folder.id == folderId)) {
          throw 'Mailbox folder is unavailable';
        }
        folderIds.add(folderId);
      } else {
        folderIds.addAll(
          folders.where((folder) => folder.role == 'inbox').map((f) => f.id),
        );
      }
    }
    final List<MessageSummaryRow> rows;
    try {
      rows = queries.summariesByFolders(folderIds, limit + 1, offset);
    } catch (_) {
      throw 'Existing profile messages could not be read';
    }
    return savedMessagePage(queries, store, rows, limit);
  } finally {
    queries.close();
    store.close();
  }
});

/// Reads existing stars, optionally limited to one account.
Future<MessagePage> listStarredMessagesFromProfile({
  required String profileDir,
  String? accountId,
  required int limit,
  required int offset,
}) => runProfileRead(profileDir, () async {
  _validatePageSize(limit);
  final store = openProfileStoreReadOnly(profileDir);
  final queries = openCompanionQueries(profileDir, store);
  try {
    final List<MessageSummaryRow> rows;
    try {
      rows = queries.starredSummaries(accountId, limit + 1, offset);
    } catch (_) {
      throw 'Existing profile messages could not be read';
    }
    return savedMessagePage(queries, store, rows, limit);
  } finally {
    queries.close();
    store.close();
  }
});

/// Reads the existing snooze queue without expiring entries or scheduling notifications.
Future<MessagePage> listSnoozedMessagesFromProfile({
  required String profileDir,
  String? accountId,
  required int limit,
  required int offset,
}) => runProfileRead(profileDir, () async {
  _validatePageSize(limit);
  final store = openProfileStoreReadOnly(profileDir);
  final queries = openCompanionQueries(profileDir, store);
  try {
    final List<MessageSummaryRow> rows;
    try {
      rows = queries.snoozedSummaries(accountId, limit + 1, offset);
    } catch (_) {
      throw 'Existing profile snoozed mail could not be read';
    }
    return savedMessagePage(queries, store, rows, limit);
  } finally {
    queries.close();
    store.close();
  }
});

/// Searches an existing local full-text index without rebuilding it or writing mail data.
Future<MessagePage> searchMessagesFromProfile({
  required String profileDir,
  String? accountId,
  required String query,
}) => runProfileRead(profileDir, () async {
  final trimmed = query.trim();
  if (trimmed.isEmpty || utf8.encode(trimmed).length > 512) {
    throw 'Enter a search query of at most 512 bytes';
  }
  final store = openProfileStoreReadOnly(profileDir);
  final queries = openCompanionQueries(profileDir, store);
  try {
    final index = openExistingSearchIndex(profileDir);
    try {
      final List<SearchHit> hits;
      try {
        hits = index.search(trimmed, 200, accountId: accountId);
      } catch (_) {
        throw 'Local search could not be completed';
      }
      final capped = hits.length == 200;
      final ids = [for (final hit in hits) hit.messageId];
      final List<MessageSummaryRow> rows;
      try {
        rows = queries
            .summariesBatch(ids)
            .where((row) => accountId == null || row.accountId == accountId)
            .toList();
      } catch (_) {
        throw 'Existing profile messages could not be read';
      }
      final page = savedMessagePage(queries, store, rows, 50);
      return MessagePage(
        messages: page.messages,
        hasMore: page.hasMore || capped,
      );
    } finally {
      index.close();
    }
  } finally {
    queries.close();
    store.close();
  }
});

Future<MessagePage> advancedSearchFromProfile({
  required String profileDir,
  String? accountId,
  required AdvancedMailSearch query,
}) => runProfileRead(profileDir, () async {
  for (final text in [query.text, query.from, query.to, query.subject]) {
    if (text != null &&
        (utf8.encode(text).length > 512 ||
            text.runes.any((r) => r < 0x20 || r == 0x7F))) {
      throw 'Search fields must be at most 512 bytes without control characters';
    }
  }
  if (query.dateFrom != null &&
      query.dateTo != null &&
      query.dateFrom! > query.dateTo!) {
    throw 'The date range is reversed';
  }
  final store = openProfileStoreReadOnly(profileDir);
  final queries = openCompanionQueries(profileDir, store);
  try {
    if (query.folderId != null) {
      var available = false;
      if (accountId != null) {
        final folders = readFolderSummaries(store, accountId);
        available = folders.any((folder) => folder.id == query.folderId);
      }
      if (!available) throw 'The selected search folder is unavailable';
    }
    final index = openExistingSearchIndex(
      profileDir,
      unavailableMessage:
          'The local index is unavailable. Rebuild it in Search.',
      failureMessage: 'Search could not be completed. Check the filters or rebuild the index.',
      profileUnavailableMessage: 'The profile is unavailable',
    );
    try {
      final List<SearchHit> hits;
      try {
        hits = index.advancedSearch(
          AdvancedSearchParams(
            text: query.text,
            from: query.from,
            to: query.to,
            subject: query.subject,
            dateFrom: query.dateFrom,
            dateTo: query.dateTo,
            hasAttachment: query.hasAttachment,
            folderId: query.folderId,
            accountId: accountId,
            limit: 200,
          ),
        );
      } catch (_) {
        throw 'Search could not be completed. Check the filters or rebuild the index.';
      }
      final capped = hits.length == 200;
      final ids = [for (final hit in hits) hit.messageId];
      final List<MessageSummaryRow> rows;
      try {
        rows = queries
            .summariesBatch(ids)
            .where((row) => accountId == null || row.accountId == accountId)
            .toList();
      } catch (_) {
        throw 'Mail previews could not be read';
      }
      final page = savedMessagePage(queries, store, rows, 50);
      return MessagePage(
        messages: page.messages,
        hasMore: page.hasMore || capped,
      );
    } finally {
      index.close();
    }
  } finally {
    queries.close();
    store.close();
  }
});

/// Reads existing board cards without loading encrypted notes or mutating the board.
Future<MessagePage> listBoardMessagesFromProfile({
  required String profileDir,
  String? accountId,
  required BoardColumn column,
  required int limit,
  required int offset,
}) => runProfileRead(profileDir, () async {
  _validatePageSize(limit);
  final store = openProfileStoreReadOnly(profileDir);
  final queries = openCompanionQueries(profileDir, store);
  try {
    final List<MessageSummaryRow> rows;
    try {
      rows = queries.boardSummaries(
        boardColumnName(column),
        accountId,
        limit + 1,
        offset,
      );
    } catch (_) {
      throw 'Existing profile board could not be read';
    }
    return savedMessagePage(queries, store, rows, limit);
  } finally {
    queries.close();
    store.close();
  }
});

/// Opens one message only in its visible mailbox context. Raw HTML and local file paths stay in the core.
Future<MessageDetail?> getMessageDetailFromProfile({
  required String profileDir,
  required String accountId,
  String? folderId,
  required String messageId,
  required MessagePrivacyMode privacyMode,
}) => runProfileRead(profileDir, () async {
  final writer = openWriterForRead(profileDir);
  try {
    final message = readVisibleMessage(writer, accountId, folderId, messageId);
    if (message == null) return null;
    final List<core_models.MailAttachmentRecord> attachments;
    try {
      attachments = writer.listAttachmentsByMessage(message.id);
    } catch (_) {
      throw 'Existing profile attachments could not be read';
    }
    final folders = writer.listFoldersFull(accountId);
    final selected = folderId == null
        ? null
        : folders.where((folder) => folder.id == folderId).firstOrNull;
    final isArchived = selected?.role == 'archive';
    final isTrashed = selected?.role == 'trash';
    final requested = switch (privacyMode) {
      MessagePrivacyMode.strict => PrivacyStrict(),
      MessagePrivacyMode.loadOnce => PrivacyLoadOnce(),
      MessagePrivacyMode.off => PrivacyOff(),
    };
    final PrivacyMode effective;
    final RenderedHtml rendered;
    try {
      effective = resolveMessagePrivacyMode(writer, message, requested);
      rendered = renderStoredMessage(writer, message, requested);
    } catch (_) {
      throw 'Existing profile message could not be rendered';
    }
    return MessageDetail(
      id: message.id,
      accountId: message.accountId,
      folderId: folderId,
      isArchived: isArchived,
      isTrashed: isTrashed,
      threadId: message.threadId,
      subject: message.subject,
      fromAddress: message.fromAddress,
      fromName: message.fromName,
      toList: [for (final entry in message.toList) entry.toFacade()],
      ccList: [for (final entry in message.ccList) entry.toFacade()],
      bccList: [for (final entry in message.bccList) entry.toFacade()],
      bodyHtml: rendered.html,
      dateSeconds: message.date,
      isRead: message.isRead,
      isStarred: message.isStarred,
      hasAttachments: message.hasAttachments,
      attachments: [
        for (final attachment in attachments)
          MessageAttachment(
            id: attachment.id,
            filename: attachment.filename,
            mimeType: attachment.mimeType,
            size: attachment.size,
            isInline: attachment.isInline,
          ),
      ],
      trackersBlocked: [
        for (final tracker in rendered.trackersBlocked)
          BlockedTracker(
            domain: tracker.domain,
            trackerType: tracker.trackerType,
          ),
      ],
      imagesBlocked: rendered.imagesBlocked,
      remoteImagesAllowed: effective is! PrivacyStrict,
    );
  } finally {
    writer.close();
  }
});

/// Reads saved contacts from the selected existing profile without changing it.
Future<SavedContactPage> listContactsFromProfile({
  required String profileDir,
  String? query,
  required bool favoriteOnly,
  required int limit,
  required int offset,
}) => runProfileRead(profileDir, () async {
  final writer = openWriterForRead(profileDir);
  try {
    final contacts = writer.listContacts(
      query: query,
      favoriteOnly: favoriteOnly,
      limit: limit + 1,
      offset: offset,
    );
    final hasMore = contacts.length > limit;
    final page = hasMore ? contacts.sublist(0, limit) : contacts;
    return SavedContactPage(
      hasMore: hasMore,
      contacts: [
        for (final contact in page)
          SavedContact(
            id: contact.id,
            displayName: contact.displayName,
            notes: contact.notes,
            isFavorite: contact.isFavorite,
            emails: [
              for (final email in contact.emails)
                SavedContactEmail(
                  address: email.address,
                  label: email.label,
                  isPrimary: email.isPrimary,
                ),
            ],
          ),
      ],
    );
  } finally {
    writer.close();
  }
});

/// Reads a saved contact only for an address on the visible message's envelope.
Future<SavedContact?> getMessageContactFromProfile({
  required String profileDir,
  required String accountId,
  String? folderId,
  required String messageId,
  required String address,
}) => runProfileRead(profileDir, () async {
  final writer = openWriterForRead(profileDir);
  try {
    final message = readVisibleMessage(writer, accountId, folderId, messageId);
    if (message == null) return null;
    final target = address.trim().toLowerCase();
    final envelope = <String>{
      message.fromAddress.toLowerCase(),
      for (final entry in message.toList) entry.address.toLowerCase(),
      for (final entry in message.ccList) entry.address.toLowerCase(),
      for (final entry in message.bccList) entry.address.toLowerCase(),
    };
    if (!envelope.contains(target)) return null;
    final matches = writer.listContacts(query: address, limit: 50, offset: 0);
    for (final contact in matches) {
      if (contact.emails.any(
        (email) => email.address.toLowerCase() == target,
      )) {
        return SavedContact(
          id: contact.id,
          displayName: contact.displayName,
          notes: contact.notes,
          isFavorite: contact.isFavorite,
          emails: [
            for (final email in contact.emails)
              SavedContactEmail(
                address: email.address,
                label: email.label,
                isPrimary: email.isPrimary,
              ),
          ],
        );
      }
    }
    return null;
  } finally {
    writer.close();
  }
});

/// Saves explicitly selected export bytes; no key access or profile mutation.
Future<void> saveDocumentFromProfile({
  required String profileDir,
  required String destination,
  required List<int> bytes,
}) async {
  openProfileStoreReadOnly(profileDir).close();
  try {
    exportDocument(profileDir, destination, bytes);
  } catch (_) {
    throw 'The document could not be saved. Choose a file outside the Pebble profile.';
  }
}

Future<AttachmentExport> readAttachmentFromProfile({
  required String profileDir,
  required String accountId,
  String? folderId,
  required String messageId,
  required String attachmentId,
}) => runProfileRead(profileDir, () async {
  final writer = openWriterForRead(profileDir);
  try {
    final message = readVisibleMessage(writer, accountId, folderId, messageId);
    if (message == null) throw 'Local attachment is unavailable';
    return readAttachmentBytes(profileDir, writer, message, attachmentId);
  } finally {
    writer.close();
  }
});

abstract class WritableMailProfile {
  /// Releases the profile session (writer lease and store handles).
  void dispose() {}

  Future<AccountSummary> addManualAccount({
    required ManualAccountRequest request,
  });

  Future<AccountSummary> applyOauthIdentity({
    required AccountIdentityPreview preview,
  });

  /// Archive the message, or restore it to the inbox when the selected folder is Archive.
  /// Remote failures remain durable in the existing pending-operation queue.
  Future<MailArchiveUpdate> archiveOrRestoreMessage({
    required String accountId,
    String? folderId,
    required String messageId,
  });

  Future<AssistantResult> assistCompose({
    required String accountId,
    required ComposeAssistantRequest request,
  });

  Future<BackupPreferences?> backupPreferences();

  Future<void> backupToWebdav({
    required WebDavRequest request,
    required bool includeCredentials,
    String? passphrase,
  });

  Future<MailBatchResult> batchMail({
    required List<MailSelection> selection,
    required MailBatchAction action,
  });

  Future<OAuthSignInLaunch> beginOauthSignIn({
    required OAuthProvider provider,
    required String displayName,
    String? accountLabel,
    required AccountProxyPolicy proxyPolicy,
    String? proxyHost,
    int? proxyPort,
  });

  Future<AttachmentExport> calendarInvitationFile({
    required String accountId,
    String? folderId,
    required String messageId,
  });

  Future<void> changeMessageLabel({
    required String accountId,
    String? folderId,
    required String messageId,
    required String name,
    required bool add,
  });

  Future<MeetingInvitationCheck> checkMeetingInvitation({
    required String accountId,
    String? folderId,
    required String messageId,
  });

  Future<void> cleanupComposeFile({
    required String accountId,
    required String attachmentId,
  });

  Future<ContactSnapshot> contactForEditing({required String contactId});

  Future<int?> deleteAccount({
    required String accountId,
    required String expectedEmail,
  });

  Future<void> deleteBackupPreferences();

  Future<void> deleteCompose({
    required String accountId,
    required String draftId,
  });

  Future<void> deleteContact({
    required ContactSnapshot expected,
    required bool suppressAddresses,
  });

  Future<void> deleteEmailTemplate({
    required String accountId,
    required String templateId,
  });

  Future<void> deleteIntelligenceSettings({required bool ai});

  Future<void> deleteMailRule({required MailRule expected});

  Future<MailLifecycleUpdate> deleteMessage({
    required String accountId,
    String? folderId,
    required String messageId,
  });

  Future<BigInt> dismissFailedOperations({String? accountId});

  Future<TrashCleanupResult> emptyTrash({
    required TrashCleanupSnapshot snapshot,
  });

  Future<String> exportContactsVcard();

  Future<void> exportDocument({
    required String destination,
    required List<int> bytes,
  });

  Future<AttachmentExport> exportSettingsBackup({
    required bool includeCredentials,
    String? passphrase,
  });

  Future<AccountSummary> finishOauthSignIn({
    String? reconnectAccountId,
    required OAuthSignInTicket ticket,
    String? callbackUrl,
  });

  Future<void> forgetQuarantinedPushWatches();

  Future<AccountProxyPreferences> getAccountProxySetting({
    required String accountId,
  });

  Future<SavedEmailSignature> getEmailSignature({required String accountId});

  Future<AccountSyncFolders> getImapSyncFolders({
    required String accountId,
    required String expectedEmail,
  });

  Future<BoardCardPosition?> getKanbanCardPosition({
    required String accountId,
    String? folderId,
    required String messageId,
  });

  /// Legacy note loading may upgrade ciphertext, so it belongs on the writer.
  Future<String?> getKanbanContextNote({
    required String accountId,
    String? folderId,
    required String messageId,
  });

  Future<AccountIncomingSettings> getManualIncomingSettings({
    required String accountId,
  });

  Future<AccountSmtpSettings> getManualSmtpSettings({
    required String accountId,
  });

  Future<AccountXOAuth2Status> getXoauth2Status({
    required String accountId,
    required String expectedEmail,
  });

  Future<ContactImportResult> importContactsVcard({required String data});

  Future<SavedEmailTemplate> importEmailTemplate({
    required String accountId,
    required String name,
    required String subject,
    required String bodyHtml,
  });

  Future<List<String>> intelligenceModels({
    required bool ai,
    required String config,
  });

  Future<IntelligenceSettings> intelligenceSettings();

  Future<BoardReorderSnapshot> kanbanReorderSnapshot({
    required BoardColumn column,
    String? accountId,
  });

  Future<List<ComposeDraft>> listCompose({required String accountId});

  Future<List<SavedEmailTemplate>> listEmailTemplates({
    required String accountId,
  });

  Future<RemoteComposePage> listRemoteCompose({
    required String accountId,
    String? cursor,
  });

  Future<MailBatchResult> markAllRead({String? accountId});

  Future<String> mergeKanbanContextNote({
    required String accountId,
    String? folderId,
    required String messageId,
    required String note,
  });

  Future<MessageOrganization> messageOrganization({
    required String accountId,
    String? folderId,
    required String messageId,
  });

  Future<String> migrateEmailSignatureIfAbsent({
    required String accountId,
    required String signature,
  });

  Future<void> moveExistingKanbanCard({
    required String accountId,
    String? folderId,
    required String messageId,
    required BoardCardPosition expected,
    required BoardColumn column,
  });

  Future<MailLifecycleUpdate> moveToFolder({
    required String accountId,
    String? folderId,
    required String messageId,
    required String targetFolderId,
  });

  Future<void> moveToKanban({
    required String accountId,
    String? folderId,
    required String messageId,
    required BoardColumn column,
    PlatformInt64? position,
  });

  Future<void> networkOnline({required MailSyncWorker worker});

  Future<TrashCleanupPreview> prepareEmptyTrash({
    required String accountId,
    required String expectedEmail,
  });

  Future<TrashCleanupPreview> prepareEmptyJunk({
    required String accountId,
    required String expectedEmail,
  });

  Future<ComposeDraft> prepareReply({
    required String accountId,
    String? folderId,
    required String messageId,
    required ReplyIntent intent,
  });

  Future<AccountIdentityPreview> previewOauthIdentity({
    required String accountId,
  });

  Future<BackupRestorePreview> previewSettingsBackup({required List<int> data});

  Future<BackupRestorePreview> previewWebdavBackup({
    required WebDavRequest request,
  });

  Future<ProfileSettings> profileSettings();

  Future<void> providerPush({required MailSyncWorker worker});

  Future<PushSettings> pushSettings();
  Future<Map<String,String>> gmailRelayConnection({required PushSettings expected,required String accountId,
      required String operation,String? flow,String? code});

  Future<int> quarantinedPushWatchCount();

  Future<AssistantResult> readerIntelligence({
    required String accountId,
    String? folderId,
    required String messageId,
    required bool summarize,
    required String targetLang,
  });

  Future<int> rebuildSearchIndex();

  Future<int> recoverMobileForeground();

  Future<ComposeDraft> recoverRemoteCompose({
    required String accountId,
    required String remoteId,
  });

  Future<PushSettings> registerPushDevice({
    required PushSettings expected,
    required String platform,
    required String pushToken,
    required String bundleId,
  });

  Future<void> removeFromKanban({
    required String accountId,
    String? folderId,
    required String messageId,
  });

  Future<void> removeSenderTrust({required String email});

  Future<void> reorderKanbanCards({
    required BoardReorderSnapshot expected,
    required List<String> orderedIds,
  });

  Future<void> replaceManualPassword({
    required String accountId,
    required ManualPasswordSlot slot,
    required String password,
  });

  Future<MailLifecycleUpdate> restoreMessage({
    required String accountId,
    String? folderId,
    required String messageId,
  });

  Future<BackupAccountReadiness> restoreSettingsBackup({
    required BackupRestoreSnapshot snapshot,
    String? passphrase,
  });

  Future<void> resumeProfileEditing();

  Future<MailRetryUpdate> retryMessageFlags();

  Future<bool> runDueAutoBackup();

  Stream<MailSyncEvent> runSync({required MailSyncWorker worker});

  Future<void> saveBackupPreferences({
    required WebDavRequest request,
    required bool includeCredentials,
    String? passphrase,
    required int intervalMinutes,
    required bool enabled,
  });

  Future<ComposeDraft> saveCompose({
    required String accountId,
    required ComposeRequest request,
  });

  Future<ContactSnapshot> saveContact({required ContactSaveRequest request});

  Future<SavedEmailTemplate> saveEmailTemplate({
    required String accountId,
    required String name,
    required String subject,
    required String bodyText,
    String? bodyHtml,
    required bool deduplicateByContent,
  });

  Future<void> saveIntelligenceSettings({
    required bool ai,
    required ServiceConfiguration config,
  });

  Future<MailRule> saveMailRule({
    MailRule? expected,
    required String name,
    required int priority,
    required String conditions,
    required String actions,
    required bool isEnabled,
  });

  Future<PushSettings> savePushSettings({
    required PushSettings expected,
    required bool enabled,
    required String serverUrl,
  });

  Future<List<RecipientSuggestion>> searchContactSuggestions({
    required String accountId,
    required String query,
  });

  Future<DeliveryStatus> sendCompose({
    required String accountId,
    required ComposeRequest request,
  });

  Future<ContactSnapshot> setContactFavorite({
    required ContactSnapshot expected,
    required bool isFavorite,
  });

  Future<void> setEmailSignature({
    required String accountId,
    required String signature,
    String? signatureHtml,
  });

  Future<void> setKanbanContextNote({
    required String accountId,
    String? folderId,
    required String messageId,
    required String note,
  });

  Future<void> setMessageSnooze({
    required String accountId,
    String? folderId,
    required String messageId,
    PlatformInt64? until,
  });

  Future<AccountXOAuth2Status> setXoauth2Refresh({
    required String accountId,
    required String expectedEmail,
    required String tenant,
    required String clientId,
    String? clientSecret,
    String? refreshToken,
  });

  Future<ComposeFile> stageComposeFile({
    required String accountId,
    required String filename,
    required List<int> bytes,
  });

  Future<MailSyncWorker> startSync({
    required String accountId,
    required int pollIntervalSecs,
  });

  Future<void> stopSync({required MailSyncWorker worker});

  Future<void> suppressContactSuggestion({
    required String accountId,
    required String address,
  });

  Future<void> suspendProfileEditing();

  Stream<MailboxSyncEvent> syncAccountOnce({required String accountId});

  Future<PushWatchSync> syncPushWatches({required PushSettings expected});

  Future<void> testAccountConnection({required String accountId});

  /// Check newly entered credentials without saving them or exposing server diagnostics.
  Future<void> testDraftIncomingConnection({
    required DraftIncomingProtocol protocol,
    required DraftConnectionSettings request,
  });

  /// Check the draft SMTP login without saving credentials or sending mail.
  Future<void> testDraftSmtpConnection({
    required DraftConnectionSettings request,
  });

  Future<void> testIntelligenceSettings({
    required bool ai,
    required String config,
  });

  Future<void> testManualIncomingSettings({
    required String accountId,
    required AccountIncomingSettings expected,
    required PlatformInt64 port,
    required DraftConnectionSecurity security,
    required String password,
  });

  Future<void> testManualSmtpSettings({
    required String accountId,
    required AccountSmtpSettings expected,
    required DraftConnectionSettings request,
  });

  Future<void> testWebdavConnection({required WebDavRequest request});

  Future<int> triggerSync({required MailSyncWorker worker});

  Future<void> trustMessageSender({
    required String accountId,
    String? folderId,
    required String messageId,
    SenderTrustLevel? level,
  });

  Future<List<SenderTrustEntry>> trustedSenders();

  Future<PushSettings> unregisterPushDevice({required PushSettings expected});

  Future<AccountSummary> updateAccountColor({
    required String accountId,
    required String expectedEmail,
    String? expectedColor,
    required String color,
  });

  Future<AccountSummary> updateAccountNames({
    required String accountId,
    required String displayName,
    required String accountLabel,
  });

  Future<void> updateAccountProxySetting({
    required String accountId,
    required AccountProxyPolicy policy,
    String? host,
    PlatformInt64? port,
  });

  Future<SavedEmailTemplate> updateEmailTemplate({
    required String accountId,
    required String templateId,
    required String name,
    required String subject,
    required String bodyText,
    String? bodyHtml,
  });

  Future<void> updateGlobalProxy({String? host, int? port});

  Future<AccountSyncFolders> updateImapSyncFolders({
    required String accountId,
    required String expectedEmail,
    required List<String> selectedRemoteIds,
  });

  Future<void> updateKanbanPosition({
    required String accountId,
    String? folderId,
    required String messageId,
    required BoardCardPosition expected,
    required PlatformInt64 position,
  });

  Future<void> updateManualIncomingSettings({
    required String accountId,
    required AccountIncomingSettings expected,
    required PlatformInt64 port,
    required DraftConnectionSecurity security,
    required String password,
  });

  Future<void> updateManualSmtpSettings({
    required String accountId,
    required AccountSmtpSettings expected,
    required DraftConnectionSettings request,
  });

  Future<MailFlagUpdate> updateMessageFlags({
    required String accountId,
    String? folderId,
    required String messageId,
    bool? isRead,
    bool? isStarred,
  });

  Future<int> wakeDueSnoozes();

  Future<void> windowFocus({required MailSyncWorker worker});
}

class AccountIdentityPreview {
  final String accountId;
  final String previousEmail;
  final String subject;
  final String email;
  final String? displayName;

  const AccountIdentityPreview({
    required this.accountId,
    required this.previousEmail,
    required this.subject,
    required this.email,
    this.displayName,
  });

  @override
  int get hashCode =>
      accountId.hashCode ^
      previousEmail.hashCode ^
      subject.hashCode ^
      email.hashCode ^
      displayName.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AccountIdentityPreview &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          previousEmail == other.previousEmail &&
          subject == other.subject &&
          email == other.email &&
          displayName == other.displayName;
}

class AccountIncomingSettings {
  final String accountId;
  final String host;
  final int port;
  final String username;
  final DraftConnectionSecurity security;

  const AccountIncomingSettings({
    required this.accountId,
    required this.host,
    required this.port,
    required this.username,
    required this.security,
  });

  @override
  int get hashCode =>
      accountId.hashCode ^
      host.hashCode ^
      port.hashCode ^
      username.hashCode ^
      security.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AccountIncomingSettings &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          host == other.host &&
          port == other.port &&
          username == other.username &&
          security == other.security;
}

enum AccountProxyPolicy { inherit, disabled, custom }

class AccountProxyPreferences {
  final String accountId;
  final AccountProxyPolicy policy;
  final String? host;
  final int? port;

  const AccountProxyPreferences({
    required this.accountId,
    required this.policy,
    this.host,
    this.port,
  });

  @override
  int get hashCode =>
      accountId.hashCode ^ policy.hashCode ^ host.hashCode ^ port.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AccountProxyPreferences &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          policy == other.policy &&
          host == other.host &&
          port == other.port;
}

class AccountSmtpSettings {
  final String accountId;
  final String host;
  final int port;
  final String username;
  final DraftConnectionSecurity security;

  const AccountSmtpSettings({
    required this.accountId,
    required this.host,
    required this.port,
    required this.username,
    required this.security,
  });

  @override
  int get hashCode =>
      accountId.hashCode ^
      host.hashCode ^
      port.hashCode ^
      username.hashCode ^
      security.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AccountSmtpSettings &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          host == other.host &&
          port == other.port &&
          username == other.username &&
          security == other.security;
}

class AccountSummary {
  final String id;
  final String email;
  final String displayName;
  final String provider;
  final String? accountLabel;
  final String? color;
  final bool needsReconnectAfterRestore;
  final bool needsFirstSyncAfterRestore;

  const AccountSummary({
    required this.id,
    required this.email,
    required this.displayName,
    required this.provider,
    this.accountLabel,
    this.color,
    this.needsReconnectAfterRestore = false,
    this.needsFirstSyncAfterRestore = false,
  });

  @override
  int get hashCode =>
      id.hashCode ^
      email.hashCode ^
      displayName.hashCode ^
      provider.hashCode ^
      accountLabel.hashCode ^
      color.hashCode ^ needsReconnectAfterRestore.hashCode ^ needsFirstSyncAfterRestore.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AccountSummary &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          email == other.email &&
          displayName == other.displayName &&
          provider == other.provider &&
          accountLabel == other.accountLabel &&
          color == other.color &&
          needsReconnectAfterRestore == other.needsReconnectAfterRestore &&
          needsFirstSyncAfterRestore == other.needsFirstSyncAfterRestore;
}

class AdvancedMailSearch {
  final String? text;
  final String? from;
  final String? to;
  final String? subject;
  final PlatformInt64? dateFrom;
  final PlatformInt64? dateTo;
  final bool? hasAttachment;
  final String? folderId;

  const AdvancedMailSearch({
    this.text,
    this.from,
    this.to,
    this.subject,
    this.dateFrom,
    this.dateTo,
    this.hasAttachment,
    this.folderId,
  });

  static Future<AdvancedMailSearch> default_() async =>
      const AdvancedMailSearch();

  @override
  int get hashCode =>
      text.hashCode ^
      from.hashCode ^
      to.hashCode ^
      subject.hashCode ^
      dateFrom.hashCode ^
      dateTo.hashCode ^
      hasAttachment.hashCode ^
      folderId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AdvancedMailSearch &&
          runtimeType == other.runtimeType &&
          text == other.text &&
          from == other.from &&
          to == other.to &&
          subject == other.subject &&
          dateFrom == other.dateFrom &&
          dateTo == other.dateTo &&
          hasAttachment == other.hasAttachment &&
          folderId == other.folderId;
}

/// File contents for an explicit system save; the stored path never crosses FFI.
class AttachmentExport {
  final String filename;
  final Uint8List bytes;

  const AttachmentExport({required this.filename, required this.bytes});

  @override
  int get hashCode => filename.hashCode ^ bytes.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AttachmentExport &&
          runtimeType == other.runtimeType &&
          filename == other.filename &&
          bytes == other.bytes;
}

class BlockedTracker {
  final String domain;
  final String trackerType;

  const BlockedTracker({required this.domain, required this.trackerType});

  @override
  int get hashCode => domain.hashCode ^ trackerType.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BlockedTracker &&
          runtimeType == other.runtimeType &&
          domain == other.domain &&
          trackerType == other.trackerType;
}

class BoardCardPosition {
  final BoardColumn column;
  final PlatformInt64 position;

  const BoardCardPosition({required this.column, required this.position});

  @override
  int get hashCode => column.hashCode ^ position.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BoardCardPosition &&
          runtimeType == other.runtimeType &&
          column == other.column &&
          position == other.position;
}

enum BoardColumn { todo, waiting, done }

class BoardReorderCard {
  final String messageId;
  final PlatformInt64 position;
  final PlatformInt64 createdAt;
  final PlatformInt64 updatedAt;

  const BoardReorderCard({
    required this.messageId,
    required this.position,
    required this.createdAt,
    required this.updatedAt,
  });

  @override
  int get hashCode =>
      messageId.hashCode ^
      position.hashCode ^
      createdAt.hashCode ^
      updatedAt.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BoardReorderCard &&
          runtimeType == other.runtimeType &&
          messageId == other.messageId &&
          position == other.position &&
          createdAt == other.createdAt &&
          updatedAt == other.updatedAt;
}

/// Complete column metadata, separate from the paginated message previews.
class BoardReorderSnapshot {
  final String? accountId;
  final BoardColumn column;
  final List<BoardReorderCard> cards;

  const BoardReorderSnapshot({
    this.accountId,
    required this.column,
    required this.cards,
  });

  @override
  int get hashCode => accountId.hashCode ^ column.hashCode ^ cards.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BoardReorderSnapshot &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          column == other.column &&
          cards == other.cards;
}

enum DraftConnectionSecurity { tls, startTls }

class DraftConnectionSettings {
  final String host;
  final PlatformInt64 port;
  final DraftConnectionSecurity security;
  final String username;
  final String password;

  const DraftConnectionSettings({
    required this.host,
    required this.port,
    required this.security,
    required this.username,
    required this.password,
  });

  @override
  int get hashCode =>
      host.hashCode ^
      port.hashCode ^
      security.hashCode ^
      username.hashCode ^
      password.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DraftConnectionSettings &&
          runtimeType == other.runtimeType &&
          host == other.host &&
          port == other.port &&
          security == other.security &&
          username == other.username &&
          password == other.password;
}

enum DraftIncomingProtocol { imap, pop3 }

class EmailRecipient {
  final String? name;
  final String address;

  const EmailRecipient({this.name, required this.address});

  @override
  int get hashCode => name.hashCode ^ address.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EmailRecipient &&
          runtimeType == other.runtimeType &&
          name == other.name &&
          address == other.address;
}

class FolderSummary {
  final String id;
  final String accountId;
  final String name;
  final String? role;

  const FolderSummary({
    required this.id,
    required this.accountId,
    required this.name,
    this.role,
  });

  @override
  int get hashCode => id.hashCode ^ accountId.hashCode ^ name.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FolderSummary &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          accountId == other.accountId &&
          name == other.name;
}

class MailArchiveUpdate {
  final bool queued;
  final int unreadCount;

  const MailArchiveUpdate({required this.queued, required this.unreadCount});

  @override
  int get hashCode => queued.hashCode ^ unreadCount.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailArchiveUpdate &&
          runtimeType == other.runtimeType &&
          queued == other.queued &&
          unreadCount == other.unreadCount;
}

class MailFlagUpdate {
  final bool isRead;
  final bool isStarred;
  final bool queued;
  final int unreadCount;

  const MailFlagUpdate({
    required this.isRead,
    required this.isStarred,
    required this.queued,
    required this.unreadCount,
  });

  @override
  int get hashCode =>
      isRead.hashCode ^
      isStarred.hashCode ^
      queued.hashCode ^
      unreadCount.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailFlagUpdate &&
          runtimeType == other.runtimeType &&
          isRead == other.isRead &&
          isStarred == other.isStarred &&
          queued == other.queued &&
          unreadCount == other.unreadCount;
}

class MailLifecycleUpdate {
  final bool queued;
  final int unreadCount;

  const MailLifecycleUpdate({required this.queued, required this.unreadCount});

  @override
  int get hashCode => queued.hashCode ^ unreadCount.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailLifecycleUpdate &&
          runtimeType == other.runtimeType &&
          queued == other.queued &&
          unreadCount == other.unreadCount;
}

class MailRetryUpdate {
  final bool changed;
  final int unreadCount;
  final PlatformInt64 pendingCount;
  final PlatformInt64 failedCount;

  const MailRetryUpdate({
    required this.changed,
    required this.unreadCount,
    required this.pendingCount,
    required this.failedCount,
  });

  @override
  int get hashCode =>
      changed.hashCode ^
      unreadCount.hashCode ^
      pendingCount.hashCode ^
      failedCount.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailRetryUpdate &&
          runtimeType == other.runtimeType &&
          changed == other.changed &&
          unreadCount == other.unreadCount &&
          pendingCount == other.pendingCount &&
          failedCount == other.failedCount;
}

class MailboxSyncEvent {
  final MailboxSyncPhase phase;
  final int? processed;
  final int? unreadCount;
  final int? newMailCount;

  const MailboxSyncEvent({
    required this.phase,
    this.processed,
    this.unreadCount,
    this.newMailCount,
  });

  @override
  int get hashCode =>
      phase.hashCode ^
      processed.hashCode ^
      unreadCount.hashCode ^
      newMailCount.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailboxSyncEvent &&
          runtimeType == other.runtimeType &&
          phase == other.phase &&
          processed == other.processed &&
          unreadCount == other.unreadCount &&
          newMailCount == other.newMailCount;
}

enum MailboxSyncPhase { preparing, fetching, processing, completed, failed }

class MailboxUnreadCounts {
  final String? accountId;
  final Map<String, int> accounts;
  final Map<String, int> folders;

  const MailboxUnreadCounts({
    this.accountId,
    required this.accounts,
    required this.folders,
  });

  @override
  int get hashCode => accountId.hashCode ^ accounts.hashCode ^ folders.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailboxUnreadCounts &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          accounts == other.accounts &&
          folders == other.folders;
}

class ManualAccountRequest {
  final DraftIncomingProtocol protocol;
  final String email;
  final String displayName;
  final String? accountLabel;
  final String? expectedRestoredAccountId;
  final String username;
  final String password;
  final String imapHost;
  final PlatformInt64 imapPort;
  final DraftConnectionSecurity imapSecurity;
  final String smtpHost;
  final PlatformInt64 smtpPort;
  final DraftConnectionSecurity smtpSecurity;

  const ManualAccountRequest({
    required this.protocol,
    required this.email,
    required this.displayName,
    this.accountLabel,
    this.expectedRestoredAccountId,
    required this.username,
    required this.password,
    required this.imapHost,
    required this.imapPort,
    required this.imapSecurity,
    required this.smtpHost,
    required this.smtpPort,
    required this.smtpSecurity,
  });

  @override
  int get hashCode =>
      protocol.hashCode ^
      email.hashCode ^
      displayName.hashCode ^
      accountLabel.hashCode ^ expectedRestoredAccountId.hashCode ^
      username.hashCode ^
      password.hashCode ^
      imapHost.hashCode ^
      imapPort.hashCode ^
      imapSecurity.hashCode ^
      smtpHost.hashCode ^
      smtpPort.hashCode ^
      smtpSecurity.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ManualAccountRequest &&
          runtimeType == other.runtimeType &&
          protocol == other.protocol &&
          email == other.email &&
          displayName == other.displayName &&
          accountLabel == other.accountLabel &&
          expectedRestoredAccountId == other.expectedRestoredAccountId &&
          username == other.username &&
          password == other.password &&
          imapHost == other.imapHost &&
          imapPort == other.imapPort &&
          imapSecurity == other.imapSecurity &&
          smtpHost == other.smtpHost &&
          smtpPort == other.smtpPort &&
          smtpSecurity == other.smtpSecurity;
}

enum ManualPasswordSlot { incoming, smtp }

class MessageAttachment {
  final String id;
  final String filename;
  final String mimeType;
  final PlatformInt64 size;
  final bool isInline;

  const MessageAttachment({
    required this.id,
    required this.filename,
    required this.mimeType,
    required this.size,
    required this.isInline,
  });

  @override
  int get hashCode =>
      id.hashCode ^
      filename.hashCode ^
      mimeType.hashCode ^
      size.hashCode ^
      isInline.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MessageAttachment &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          filename == other.filename &&
          mimeType == other.mimeType &&
          size == other.size &&
          isInline == other.isInline;
}

/// A detail view model with sanitized HTML and no raw body or filesystem paths.
class MessageDetail {
  final String id;
  final String accountId;
  final String? folderId;
  final bool isArchived;
  final bool isTrashed;
  final String? threadId;
  final String subject;
  final String fromAddress;
  final String fromName;
  final List<EmailRecipient> toList;
  final List<EmailRecipient> ccList;
  final List<EmailRecipient> bccList;
  final String bodyHtml;
  final PlatformInt64 dateSeconds;
  final bool isRead;
  final bool isStarred;
  final bool hasAttachments;
  final List<MessageAttachment> attachments;
  final List<BlockedTracker> trackersBlocked;
  final int imagesBlocked;
  final bool? remoteImagesAllowed;

  const MessageDetail({
    required this.id,
    required this.accountId,
    this.folderId,
    required this.isArchived,
    required this.isTrashed,
    this.threadId,
    required this.subject,
    required this.fromAddress,
    required this.fromName,
    required this.toList,
    required this.ccList,
    required this.bccList,
    required this.bodyHtml,
    required this.dateSeconds,
    required this.isRead,
    required this.isStarred,
    required this.hasAttachments,
    required this.attachments,
    required this.trackersBlocked,
    required this.imagesBlocked,
    this.remoteImagesAllowed,
  });

  @override
  int get hashCode =>
      id.hashCode ^
      accountId.hashCode ^
      folderId.hashCode ^
      isArchived.hashCode ^
      isTrashed.hashCode ^
      threadId.hashCode ^
      subject.hashCode ^
      fromAddress.hashCode ^
      fromName.hashCode ^
      toList.hashCode ^
      ccList.hashCode ^
      bccList.hashCode ^
      bodyHtml.hashCode ^
      dateSeconds.hashCode ^
      isRead.hashCode ^
      isStarred.hashCode ^
      hasAttachments.hashCode ^
      attachments.hashCode ^
      trackersBlocked.hashCode ^
      imagesBlocked.hashCode ^
      remoteImagesAllowed.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MessageDetail &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          accountId == other.accountId &&
          folderId == other.folderId &&
          isArchived == other.isArchived &&
          isTrashed == other.isTrashed &&
          threadId == other.threadId &&
          subject == other.subject &&
          fromAddress == other.fromAddress &&
          fromName == other.fromName &&
          toList == other.toList &&
          ccList == other.ccList &&
          bccList == other.bccList &&
          bodyHtml == other.bodyHtml &&
          dateSeconds == other.dateSeconds &&
          isRead == other.isRead &&
          isStarred == other.isStarred &&
          hasAttachments == other.hasAttachments &&
          attachments == other.attachments &&
          trackersBlocked == other.trackersBlocked &&
          imagesBlocked == other.imagesBlocked &&
          remoteImagesAllowed == other.remoteImagesAllowed;
}

class MessagePage {
  final List<MessagePreview> messages;
  final bool hasMore;

  const MessagePage({required this.messages, required this.hasMore});

  @override
  int get hashCode => messages.hashCode ^ hasMore.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MessagePage &&
          runtimeType == other.runtimeType &&
          messages == other.messages &&
          hasMore == other.hasMore;
}

class MessagePreview {
  final String id;
  final String accountId;
  final String? readerFolderId;
  final String subject;
  final String snippet;
  final String fromAddress;
  final String fromName;
  final PlatformInt64 dateSeconds;
  final PlatformInt64? snoozedUntilSeconds;
  final bool isRead;
  final bool isStarred;
  final bool hasAttachments;

  const MessagePreview({
    required this.id,
    required this.accountId,
    this.readerFolderId,
    required this.subject,
    required this.snippet,
    required this.fromAddress,
    required this.fromName,
    required this.dateSeconds,
    this.snoozedUntilSeconds,
    required this.isRead,
    required this.isStarred,
    required this.hasAttachments,
  });

  @override
  int get hashCode =>
      id.hashCode ^
      accountId.hashCode ^
      readerFolderId.hashCode ^
      subject.hashCode ^
      snippet.hashCode ^
      fromAddress.hashCode ^
      fromName.hashCode ^
      dateSeconds.hashCode ^
      snoozedUntilSeconds.hashCode ^
      isRead.hashCode ^
      isStarred.hashCode ^
      hasAttachments.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MessagePreview &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          accountId == other.accountId &&
          readerFolderId == other.readerFolderId &&
          subject == other.subject &&
          snippet == other.snippet &&
          fromAddress == other.fromAddress &&
          fromName == other.fromName &&
          dateSeconds == other.dateSeconds &&
          snoozedUntilSeconds == other.snoozedUntilSeconds &&
          isRead == other.isRead &&
          isStarred == other.isStarred &&
          hasAttachments == other.hasAttachments;
}

enum MessagePrivacyMode { strict, loadOnce, off }

class SavedContact {
  final String id;
  final String displayName;
  final String notes;
  final bool isFavorite;
  final List<SavedContactEmail> emails;

  const SavedContact({
    required this.id,
    required this.displayName,
    required this.notes,
    required this.isFavorite,
    required this.emails,
  });

  @override
  int get hashCode =>
      id.hashCode ^
      displayName.hashCode ^
      notes.hashCode ^
      isFavorite.hashCode ^
      emails.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SavedContact &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          displayName == other.displayName &&
          notes == other.notes &&
          isFavorite == other.isFavorite &&
          emails == other.emails;
}

class SavedContactEmail {
  final String address;
  final String label;
  final bool isPrimary;

  const SavedContactEmail({
    required this.address,
    required this.label,
    required this.isPrimary,
  });

  @override
  int get hashCode => address.hashCode ^ label.hashCode ^ isPrimary.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SavedContactEmail &&
          runtimeType == other.runtimeType &&
          address == other.address &&
          label == other.label &&
          isPrimary == other.isPrimary;
}

class SavedContactPage {
  final List<SavedContact> contacts;
  final bool hasMore;

  const SavedContactPage({required this.contacts, required this.hasMore});

  @override
  int get hashCode => contacts.hashCode ^ hasMore.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SavedContactPage &&
          runtimeType == other.runtimeType &&
          contacts == other.contacts &&
          hasMore == other.hasMore;
}
