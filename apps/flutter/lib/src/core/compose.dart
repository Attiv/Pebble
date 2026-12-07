/// Durable outgoing delivery; port of
/// crates/pebble-mail/src/compose.rs. The send flow stages a
/// placeholder in a local Outbox plus an in-progress send op, then
/// dispatches through a transport, then finalizes: receipt first,
/// local commit second, with the outcome-unknown stops mirroring
/// the Rust dispositions. OAuth transport construction lives in
/// the session layer; callers pass a [PreparedSendTransport].
library;

import 'dart:convert';
import 'dart:io';

import 'attachments.dart';
import 'models.dart';
import 'pending.dart';
import 'store_write.dart';
import 'thread.dart';

/// A transport-level network failure: the send may or may not have
/// been delivered (PebbleError::Network in the Rust send call).
class SendNetworkError implements Exception {
  SendNetworkError(this.message);
  final String message;
  @override
  String toString() => message;
}

abstract class PreparedSendTransport {
  Future<void> send(OutgoingMessage outgoing);
}

enum SendDisposition { sent, finalizePending, outcomeUnknown }

class SendReport {
  const SendReport({required this.disposition, required this.messageId});
  final SendDisposition disposition;
  final String messageId;
}

enum LocalOutgoingState { sent, queued }

(String, String, String?, int) _localOutgoingFolderSpec(LocalOutgoingState state) =>
    switch (state) {
      LocalOutgoingState.sent => ('__local_sent__', 'Sent', 'sent', 2),
      LocalOutgoingState.queued => ('__local_outbox__', 'Outbox', null, 3),
    };

/// ensure_local_outgoing_folder.
FolderRecord ensureLocalOutgoingFolder(
  PebbleStoreWriter store,
  String accountId,
  LocalOutgoingState state,
) {
  if (state == LocalOutgoingState.sent) {
    final byRole = store.findFolderByRoleOrNull(accountId, 'sent');
    if (byRole != null) return byRole;
  }
  final (remoteId, name, role, sortOrder) = _localOutgoingFolderSpec(state);
  final byName = store.findFolderByName(accountId, name);
  if (byName != null) return byName;
  final folder = FolderRecord(
    id: newId(),
    accountId: accountId,
    remoteId: remoteId,
    name: name,
    folderType: 'folder',
    role: role,
    isSystem: true,
    sortOrder: sortOrder,
  );
  store.insertFolder(folder);
  return folder;
}

/// stage_outgoing_message.
(MailMessage, List<MailAttachmentRecord>) stageOutgoingMessage(
  AccountSummary account,
  OutgoingMessage outgoing,
  LocalOutgoingState state,
  String attachmentsDir,
) {
  final now = PebbleStoreWriter.nowSeconds();
  final id = newId();
  final prefix = state == LocalOutgoingState.sent ? 'local-sent' : 'local-outbox';
  final attachments = stageLocalAttachmentRecords(
    attachmentsDir,
    id,
    outgoing.attachmentPaths,
  );
  final snippet = outgoing.bodyText.length <= 200
      ? outgoing.bodyText
      : outgoing.bodyText.substring(0, 200);
  final message = MailMessage(
    id: id,
    accountId: account.id,
    remoteId: '$prefix-$id',
    messageIdHeader: '<$id@pebble.local>',
    inReplyTo: outgoing.inReplyTo,
    referencesHeader: outgoing.inReplyTo,
    threadId: null,
    subject: outgoing.subject,
    snippet: snippet,
    fromAddress: outgoing.from.address,
    fromName: outgoing.from.name ?? '',
    toList: outgoing.to,
    ccList: outgoing.cc,
    bccList: outgoing.bcc,
    bodyText: outgoing.bodyText,
    bodyHtmlRaw: outgoing.bodyHtml ?? '',
    hasAttachments: attachments.isNotEmpty,
    isRead: true,
    isStarred: false,
    isDraft: false,
    date: now,
    remoteVersion: null,
    isDeleted: false,
    deletedAt: null,
    createdAt: now,
    updatedAt: now,
  );
  return (message, attachments);
}

/// outgoing_message_from_stored.
OutgoingMessage outgoingMessageFromStored(
  MailMessage message,
  List<String> attachmentPaths,
) => OutgoingMessage(
  from: EmailAddress(
    name: message.fromName.isEmpty ? null : message.fromName,
    address: message.fromAddress,
  ),
  to: message.toList,
  cc: message.ccList,
  bcc: message.bccList,
  subject: message.subject,
  bodyText: message.bodyText,
  bodyHtml: message.bodyHtmlRaw.isEmpty ? null : message.bodyHtmlRaw,
  inReplyTo: message.inReplyTo,
  attachmentPaths: attachmentPaths,
);

/// validate_attachment_paths: every path must canonicalize inside
/// the attachments dir, the user's Documents/Downloads/Desktop, or
/// the temp dir.
List<String> validateAttachmentPaths(List<String> paths, String attachmentsDir) {
  final allowedDirs = <String>[attachmentsDir];
  final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
  if (home != null) {
    for (final sub in ['Documents', 'Downloads', 'Desktop']) {
      final dir = Directory('$home/$sub');
      if (dir.existsSync()) allowedDirs.add(dir.path);
    }
  }
  allowedDirs.add(Directory.systemTemp.path);
  final canonicalAllowed = <String>[];
  for (final dir in allowedDirs) {
    try {
      canonicalAllowed.add(Directory(dir).resolveSymbolicLinksSync());
    } catch (_) {}
  }
  final validated = <String>[];
  for (final rawPath in paths) {
    final String canonical;
    try {
      canonical = File(rawPath).resolveSymbolicLinksSync();
    } catch (e) {
      throw AttachmentIoError('Attachment path not found: $rawPath ($e)');
    }
    final allowed = canonicalAllowed.any(
      (dir) => canonical == dir || canonical.startsWith('$dir/'),
    );
    if (!allowed) {
      throw AttachmentIoError(
        'Attachment path is outside allowed directories: $canonical',
      );
    }
    validated.add(canonical);
  }
  return validated;
}

const sendFinalizeDeletePlaceholder = 'delete_placeholder';
const sendFinalizeMoveToSent = 'move_to_sent';

bool sendFinalizeDeletesPlaceholder(Map<String, dynamic> payload) =>
    payload['local_finalize'] == sendFinalizeDeletePlaceholder;

class PreparedOutgoingSend {
  PreparedOutgoingSend({
    required this.message,
    required this.attachments,
    required this.opId,
    required this.sentFolderId,
    required this.deletePlaceholderAfterSend,
  });

  final MailMessage message;
  final List<MailAttachmentRecord> attachments;
  final String opId;
  final String? sentFolderId;
  final bool deletePlaceholderAfterSend;
}

/// prepare_outgoing_send_locally.
PreparedOutgoingSend prepareOutgoingSendLocally(
  PebbleStoreWriter store,
  String attachmentsDir,
  AccountSummary account,
  OutgoingMessage outgoing,
) {
  final outbox = ensureLocalOutgoingFolder(
    store,
    account.id,
    LocalOutgoingState.queued,
  );
  final deletePlaceholder =
      account.provider == 'gmail' || account.provider == 'outlook';
  final sentFolderId = deletePlaceholder
      ? null
      : ensureLocalOutgoingFolder(store, account.id, LocalOutgoingState.sent).id;
  final (message, attachments) = stageOutgoingMessage(
    account,
    outgoing,
    LocalOutgoingState.queued,
    attachmentsDir,
  );
  final payload = {
    'provider_account_id': message.accountId,
    'remote_id': message.remoteId,
    'op': 'send',
    'payload': {
      'local_finalize': deletePlaceholder
          ? sendFinalizeDeletePlaceholder
          : sendFinalizeMoveToSent,
      'sent_folder_id': sentFolderId,
    },
  };
  final String opId;
  try {
    opId = store.prepareOutgoingSend(
      message,
      [outbox.id],
      attachments,
      jsonEncode(payload),
    );
  } catch (e) {
    cleanupStagedAttachmentRecords(attachments);
    rethrow;
  }
  try {
    store.addSearchPending([message.id], 'upsert');
  } catch (_) {
    // Rust logs a warning and continues.
  }
  return PreparedOutgoingSend(
    message: message,
    attachments: attachments,
    opId: opId,
    sentFolderId: sentFolderId,
    deletePlaceholderAfterSend: deletePlaceholder,
  );
}

/// send_message (compose.rs): dispatch through [transport] and
/// finalize the durable placeholder per the Rust dispositions.
/// [outgoing.from] must already be the verified sender identity
/// (the session layer resolves it, as prepare_send_transport does).
Future<SendReport> sendOutgoingMessage(
  PebbleStoreWriter store,
  String attachmentsDir,
  AccountSummary account,
  OutgoingMessage outgoing,
  PreparedSendTransport transport,
) async {
  final prepared = prepareOutgoingSendLocally(
    store,
    attachmentsDir,
    account,
    outgoing,
  );
  final dispatch = outgoingMessageFromStored(
    prepared.message,
    [
      for (final a in prepared.attachments)
        if (a.localPath != null) a.localPath!,
    ],
  );
  SendDisposition disposition;
  try {
    await transport.send(dispatch);
    // Dispatch succeeded: persist the receipt before the local
    // commit. A failed receipt write means the outcome is unknown.
    try {
      store.markPendingMailOpRemoteSucceeded(prepared.opId);
    } catch (receiptError) {
      try {
        store.markPendingMailOpOutcomeUnknown(
          prepared.opId,
          sendOutcomeUnknownMessage(receiptError),
        );
      } catch (_) {}
      return SendReport(
        disposition: SendDisposition.outcomeUnknown,
        messageId: prepared.message.id,
      );
    }
    try {
      store.completeOutgoingSend(
        prepared.message.id,
        prepared.opId,
        prepared.sentFolderId,
      );
      if (prepared.deletePlaceholderAfterSend) {
        cleanupStagedAttachmentRecords(prepared.attachments);
      }
      disposition = SendDisposition.sent;
    } catch (finalizeError) {
      try {
        store.markPendingMailOpFailed(prepared.opId, finalizeError.toString());
      } catch (_) {}
      disposition = SendDisposition.finalizePending;
    }
  } on SendNetworkError catch (e) {
    try {
      store.markPendingMailOpOutcomeUnknown(
        prepared.opId,
        sendOutcomeUnknownMessage(e),
      );
    } catch (_) {}
    disposition = SendDisposition.outcomeUnknown;
  } catch (e) {
    // Definite failure: discard the placeholder and surface the
    // provider error (cleanup failures are secondary).
    var discarded = true;
    try {
      store.discardPreparedOutgoingSend(prepared.message.id, prepared.opId);
    } catch (_) {
      discarded = false;
    }
    if (discarded) cleanupStagedAttachmentRecords(prepared.attachments);
    try {
      store.addSearchPending([prepared.message.id], 'delete');
    } catch (_) {}
    rethrow;
  }
  try {
    store.addSearchPending([prepared.message.id], 'upsert');
  } catch (_) {}
  return SendReport(disposition: disposition, messageId: prepared.message.id);
}

/// stage_compose_attachment_bytes: stage bytes under
/// `<attachments>/compose_staging/<uuid>/<sanitized name>`.
String stageComposeAttachmentBytes(
  String attachmentsDir,
  String filename,
  List<int> bytes,
) {
  final stagingDir = Directory('$attachmentsDir/compose_staging');
  try {
    stagingDir.createSync(recursive: true);
  } catch (e) {
    throw AttachmentIoError(
      'Failed to create compose attachment staging directory ${stagingDir.path}: $e',
    );
  }
  final String canonicalStaging;
  final String canonicalRoot;
  try {
    canonicalStaging = stagingDir.resolveSymbolicLinksSync();
    canonicalRoot = Directory(attachmentsDir).resolveSymbolicLinksSync();
  } catch (e) {
    throw AttachmentIoError(
      'Failed to resolve compose attachment staging directory ${stagingDir.path}: $e',
    );
  }
  if (File(canonicalStaging).parent.path != canonicalRoot) {
    throw AttachmentValidationError('Unsafe compose staging directory');
  }
  final safeFilename = sanitizeStoredFilename(filename);
  final stagedDir = Directory('$canonicalStaging/${newId()}');
  try {
    stagedDir.createSync(recursive: true);
  } catch (e) {
    throw AttachmentIoError(
      'Failed to create compose attachment staging directory ${stagedDir.path}: $e',
    );
  }
  final stagedPath = '${stagedDir.path}/$safeFilename';
  try {
    File(stagedPath).writeAsBytesSync(bytes);
  } catch (e) {
    throw AttachmentIoError('Failed to stage compose attachment $stagedPath: $e');
  }
  return stagedPath;
}

/// cleanup_staged_compose_attachment_path: only removes paths that
/// are staged compose attachments (direct children of a staging
/// uuid directory).
void cleanupStagedComposeAttachmentPath(String attachmentsDir, String path) {
  final stagingDir = Directory('$attachmentsDir/compose_staging');
  final String canonicalStaging;
  final String canonicalPath;
  try {
    canonicalStaging = stagingDir.resolveSymbolicLinksSync();
    canonicalPath = File(path).resolveSymbolicLinksSync();
  } catch (e) {
    throw AttachmentIoError('Failed to resolve staged compose attachment $path: $e');
  }
  final parent = File(canonicalPath).parent;
  if (!canonicalPath.startsWith('$canonicalStaging/') ||
      parent.parent.path != canonicalStaging ||
      FileSystemEntity.typeSync(canonicalPath) != FileSystemEntityType.file) {
    throw AttachmentValidationError(
      'Path is not a staged compose attachment: $canonicalPath',
    );
  }
  try {
    File(canonicalPath).deleteSync();
  } catch (e) {
    throw AttachmentIoError(
      'Failed to remove staged compose attachment $canonicalPath: $e',
    );
  }
  try {
    parent.deleteSync();
  } on FileSystemException catch (e) {
    if (e.osError?.errorCode != 39 && // ENOTEMPTY
        e.osError?.errorCode != 2) {
      throw AttachmentIoError(
        'Failed to remove staged compose attachment directory ${parent.path}: $e',
      );
    }
  }
}
