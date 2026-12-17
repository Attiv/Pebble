/// Draft provenance, provider persistence and durable local
/// fallback; port of crates/pebble-mail/src/drafts.rs. The OAuth
/// transport preparation (token refresh + identity verification)
/// belongs to the session layer, so it is injected as
/// [OAuthDraftTransportFactory]; everything else — provenance,
/// local staging, remote-first save with local fallback, the
/// retain-local-copy editor flow and deletion — lives here.
library;

import 'dart:io';

import 'attachments.dart';
import 'gmail_provider.dart';
import 'models.dart';
import 'outlook_provider.dart';
import 'raw_message.dart';
import 'store_write.dart';
import 'thread.dart';

/// Where an editor draft already lives: a local row, a remote
/// draft, both, or neither.
class DraftProvenance {
  const DraftProvenance({this.localId, this.remoteId});
  final String? localId;
  final String? remoteId;
}

/// RemoteDraftOperations (drafts.rs): provider draft persistence.
/// The IMAP/SMTP side has no remote drafts: create/update are
/// unsupported and delete is a no-op (see SmtpDraftOperations in
/// the session layer).
abstract class RemoteDraftOperations {
  Future<String> createDraft(DraftMessage draft);
  Future<void> updateDraft(String draftId, DraftMessage draft);
  Future<void> deleteDraft(String draftId);
}

class GmailDraftOperations implements RemoteDraftOperations {
  GmailDraftOperations(this.provider);
  final GmailProvider provider;
  @override
  Future<String> createDraft(DraftMessage draft) => provider.saveDraft(draft);
  @override
  Future<void> updateDraft(String draftId, DraftMessage draft) =>
      provider.updateDraft(draftId, draft);
  @override
  Future<void> deleteDraft(String draftId) => provider.deleteDraft(draftId);
}

class OutlookDraftOperations implements RemoteDraftOperations {
  OutlookDraftOperations(this.provider);
  final OutlookProvider provider;
  @override
  Future<String> createDraft(DraftMessage draft) => provider.saveDraft(draft);
  @override
  Future<void> updateDraft(String draftId, DraftMessage draft) =>
      provider.updateDraft(draftId, draft);
  @override
  Future<void> deleteDraft(String draftId) => provider.deleteDraft(draftId);
}

/// Prepares the OAuth-backed draft transport for an account and
/// returns it with the verified sender identity. Throws when the
/// identity cannot be verified.
typedef OAuthDraftTransportFactory =
    Future<(RemoteDraftOperations, EmailAddress)> Function(
      AccountRecord account,
    );

bool requiresRemoteDraftDelete(String? providerType) =>
    providerType == 'gmail' || providerType == 'outlook';

DraftProvenance resolveDraftProvenance(
  PebbleStoreWriter store,
  String accountId,
  String? existingDraftId,
) {
  if (existingDraftId == null) return const DraftProvenance();
  final existing = store.getMessage(existingDraftId);
  if (existing == null) {
    return DraftProvenance(remoteId: existingDraftId);
  }
  if (existing.accountId != accountId || !existing.isDraft) {
    throw MailValidationError(
      'Existing draft does not belong to the selected account',
    );
  }
  return DraftProvenance(
    localId: existing.id,
    remoteId: existing.remoteId.isEmpty ? null : existing.remoteId,
  );
}

/// Delete staged attachment files that no stored attachment row
/// references anymore (best-effort; failures are ignored).
void cleanupUnreferencedLocalAttachmentPaths(
  PebbleStoreWriter store,
  List<String> localPaths,
) {
  for (final path in localPaths) {
    final bool referenced;
    try {
      referenced = store.isAttachmentLocalPathReferenced(path);
    } catch (_) {
      continue;
    }
    if (referenced) continue;
    try {
      File(path).deleteSync();
    } catch (_) {}
    final parent = File(path).parent;
    try {
      parent.deleteSync();
    } catch (_) {}
  }
}

void deleteLocalDraft(PebbleStoreWriter store, String draftId) {
  final localPaths = [
    for (final attachment in store.listAttachmentsByMessage(draftId))
      if (attachment.localPath != null) attachment.localPath!,
  ];
  store.hardDeleteMessages([draftId]);
  cleanupUnreferencedLocalAttachmentPaths(store, localPaths);
}

/// save_draft_locally: stage the attachments, replace the local
/// draft row (in the Drafts folder when the account has one) and
/// drop the previous staged files that are now unreferenced.
String saveDraftLocally(
  PebbleStoreWriter store,
  String attachmentsDir,
  String accountId,
  DraftMessage draft,
  String? existingLocalId,
  String? remoteDraftId,
) {
  final id = existingLocalId ?? newId();
  final previousLocalPaths = [
    for (final attachment in store.listAttachmentsByMessage(id))
      if (attachment.localPath != null) attachment.localPath!,
  ];
  final attachmentRecords = stageLocalAttachmentRecords(
    attachmentsDir,
    id,
    draft.attachmentPaths,
  );
  final now = PebbleStoreWriter.nowSeconds();
  final msg = MailMessage(
    id: id,
    accountId: accountId,
    remoteId: remoteDraftId ?? '',
    messageIdHeader: null,
    inReplyTo: draft.inReplyTo,
    referencesHeader: null,
    threadId: null,
    subject: draft.subject,
    snippet: String.fromCharCodes(draft.bodyText.runes.take(200)),
    fromAddress: draft.from?.address ?? '',
    fromName: draft.from?.name ?? '',
    toList: draft.to,
    ccList: draft.cc,
    bccList: draft.bcc,
    bodyText: draft.bodyText,
    bodyHtmlRaw: draft.localBodyHtml ?? draft.bodyHtml ?? '',
    hasAttachments: attachmentRecords.isNotEmpty,
    isRead: true,
    isStarred: false,
    isDraft: true,
    date: now,
    remoteVersion: null,
    isDeleted: false,
    deletedAt: null,
    createdAt: now,
    updatedAt: now,
  );
  final draftsFolder = store.findFolderByRoleOrNull(accountId, 'drafts');
  final folderIds = draftsFolder == null ? const <String>[] : [draftsFolder.id];
  try {
    store.replaceMessageWithAttachments(msg, folderIds, attachmentRecords);
  } catch (_) {
    cleanupStagedAttachmentRecords(attachmentRecords);
    rethrow;
  }
  cleanupUnreferencedLocalAttachmentPaths(store, previousLocalPaths);
  return id;
}

/// The drafts service: save_draft / save_draft_retaining_local_copy
/// / delete_draft (drafts.rs) over the store and the injected OAuth
/// transport factory.
class DraftService {
  DraftService({
    required this.store,
    required this.attachmentsDir,
    required this.prepareOAuthTransport,
  });

  final PebbleStoreWriter store;
  final String attachmentsDir;
  final OAuthDraftTransportFactory prepareOAuthTransport;

  AccountRecord _requireAccount(String accountId) {
    final account = store.getAccountRecord(accountId);
    if (account == null) throw MailValidationError('Account not found');
    return account;
  }

  /// save_draft: OAuth accounts save remotely first (the verified
  /// connection is reused) and fall back to a durable local draft
  /// on any failure; other accounts save locally.
  Future<String> saveDraft(
    String accountId,
    DraftMessage draft, {
    String? existingDraftId,
  }) async {
    final provenance = resolveDraftProvenance(store, accountId, existingDraftId);
    final account = _requireAccount(accountId);
    final sender = account.senderIdentity();
    senderMailboxParts(sender);
    final working = draft.clone()
      ..from = sender
      ..id = provenance.remoteId;
    if (!requiresRemoteDraftDelete(account.provider)) {
      return saveDraftLocally(
        store,
        attachmentsDir,
        accountId,
        working,
        provenance.localId,
        provenance.remoteId,
      );
    }
    final (RemoteDraftOperations, EmailAddress) prepared;
    try {
      prepared = await prepareOAuthTransport(account);
    } catch (_) {
      // Identity verification failed; preserve the local draft.
      return saveDraftLocally(
        store,
        attachmentsDir,
        accountId,
        working,
        provenance.localId,
        provenance.remoteId,
      );
    }
    final (remote, verifiedSender) = prepared;
    final verifiedDraft = working.clone()..from = verifiedSender;
    return _saveOAuthDraftWithFallback(
      accountId,
      verifiedDraft,
      provenance,
      remote,
    );
  }

  Future<String> _saveOAuthDraftWithFallback(
    String accountId,
    DraftMessage draft,
    DraftProvenance provenance,
    RemoteDraftOperations remote,
  ) async {
    final String remoteId;
    try {
      final existingRemoteId = provenance.remoteId;
      if (existingRemoteId != null) {
        await remote.updateDraft(existingRemoteId, draft);
        remoteId = existingRemoteId;
      } else {
        remoteId = await remote.createDraft(draft);
      }
    } catch (_) {
      // Remote save failed; preserve the encrypted local fallback.
      return saveDraftLocally(
        store,
        attachmentsDir,
        accountId,
        draft,
        provenance.localId,
        provenance.remoteId,
      );
    }
    final localId = provenance.localId;
    if (localId != null) {
      try {
        deleteLocalDraft(store, localId);
      } catch (_) {}
    }
    return remoteId;
  }

  /// save_draft_retaining_local_copy: the editor keeps a durable
  /// local copy; the remote save is best-effort and linked back.
  Future<String> saveDraftRetainingLocalCopy(
    String accountId,
    DraftMessage draft, {
    String? existingDraftId,
  }) async {
    final provenance = resolveDraftProvenance(store, accountId, existingDraftId);
    final account = _requireAccount(accountId);
    final working = draft.clone()..from = account.senderIdentity();
    senderMailboxParts(working.from!);
    final localId = saveDraftLocally(
      store,
      attachmentsDir,
      accountId,
      working,
      provenance.localId,
      provenance.remoteId,
    );
    if (!requiresRemoteDraftDelete(account.provider)) return localId;
    // Local replacement can clean old attachments, so use only the
    // newly persisted copies for the remote save.
    working.attachmentPaths = [
      for (final attachment in store.listAttachmentsByMessage(localId))
        if (attachment.localPath != null) attachment.localPath!,
    ];
    try {
      final (remote, sender) = await prepareOAuthTransport(account);
      working.from = sender;
      working.id = provenance.remoteId;
      final existingRemoteId = provenance.remoteId;
      final String remoteId;
      if (existingRemoteId != null) {
        await remote.updateDraft(existingRemoteId, working);
        remoteId = existingRemoteId;
      } else {
        remoteId = await remote.createDraft(working);
      }
      try {
        store.linkLocalDraftToRemote(accountId, localId, remoteId);
      } catch (_) {}
    } catch (_) {
      // The draft is saved locally; the remote save is unavailable.
    }
    return localId;
  }

  /// delete_draft: remote deletion (Gmail/Outlook) happens first
  /// and its failure aborts the delete; the local copy follows.
  Future<void> deleteDraft(String accountId, String draftId) async {
    final provenance = resolveDraftProvenance(store, accountId, draftId);
    final providerType = store.getAccountRecord(accountId)?.provider;
    final remoteId = provenance.remoteId;
    if (requiresRemoteDraftDelete(providerType) && remoteId != null) {
      final account = _requireAccount(accountId);
      final (remote, _) = await prepareOAuthTransport(account);
      await remote.deleteDraft(remoteId);
    }
    final localId = provenance.localId;
    if (localId != null) deleteLocalDraft(store, localId);
  }
}
