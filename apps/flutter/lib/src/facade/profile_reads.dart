/// Shared helpers for the facade's read-only *FromProfile functions:
/// profile-store validation with the bridge's error strings, the
/// saved_message_page assembly, visible-message resolution,
/// attachment export checks and existing-search-index opening.
library;

import 'dart:io';
import 'dart:typed_data';

import '../core/attachments.dart';
import '../core/models.dart' as core_models;
import '../core/platform_services.dart';
import '../core/profile_queries.dart';
import '../core/search.dart';
import '../core/store.dart';
import '../core/store_write.dart';
import 'api.dart' as facade;
import 'mapping.dart';

String cleanProfileDir(String raw) {
  var value = raw.trim();
  while (value.startsWith('\uFEFF')) {
    value = value.substring(1);
  }
  return value;
}

String profileDbPath(String profileDir) =>
    '${cleanProfileDir(profileDir)}${Platform.pathSeparator}db${Platform.pathSeparator}pebble.db';

/// read_folders: the account must exist, then its folders in order.
List<core_models.FolderSummary> readFolderSummaries(
  PebbleStore store,
  String accountId,
) {
  final exists = store.listAccounts().any((account) => account.id == accountId);
  if (!exists) throw 'Mailbox account is unavailable';
  try {
    return store.listFolders(accountId);
  } catch (_) {
    throw 'Existing profile folders could not be read';
  }
}

/// visible_folders: an explicit folder (validated) or the
/// account's inbox-role folders.
List<String> visibleFolderIds(
  PebbleStore store,
  String accountId,
  String? folderId,
) {
  final folders = readFolderSummaries(store, accountId);
  if (folderId != null) {
    if (!folders.any((folder) => folder.id == folderId)) {
      throw 'Mailbox folder is unavailable';
    }
    return [folderId];
  }
  return [
    for (final folder in folders)
      if (folder.role == 'inbox') folder.id,
  ];
}

/// Opens a writable store handle for read paths that need full
/// message rows (detail rendering, attachments, contacts), after the
/// read-only validation boundary has produced the bridge's errors.
PebbleStoreWriter openWriterForRead(String profileDir) {
  openProfileStoreReadOnly(profileDir).close();
  return PebbleStoreWriter.open(profileDbPath(profileDir), readOnly: true);
}

/// If opening the second handle fails (including scene cancellation), close the
/// already-open first one before releasing the native read ticket.
ProfileQueries openCompanionQueries(String profileDir, PebbleStore first) {
  try {
    return ProfileQueries.openReadOnly(profileDir);
  } catch (_) {
    first.close();
    rethrow;
  }
}

/// saved_message_page: hasMore from the limit+1 fetch, reader folder
/// resolved as the first folder (in folder order) containing the
/// message.
facade.MessagePage savedMessagePage(
  ProfileQueries queries,
  PebbleStore store,
  List<MessageSummaryRow> rows,
  int limit,
) {
  final hasMore = rows.length > limit;
  final page = hasMore ? rows.sublist(0, limit) : rows;
  final folderCache = <String, List<core_models.FolderSummary>>{};
  return facade.MessagePage(
    hasMore: hasMore,
    messages: [
      for (final row in page)
        row.toFacade(_readerFolderId(queries, store, folderCache, row)),
    ],
  );
}

String? _readerFolderId(
  ProfileQueries queries,
  PebbleStore store,
  Map<String, List<core_models.FolderSummary>> cache,
  MessageSummaryRow row,
) {
  final folders = cache.putIfAbsent(row.accountId, () {
    try {
      return store.listFolders(row.accountId);
    } catch (_) {
      throw 'Existing profile message could not be read';
    }
  });
  final List<String> membership;
  try {
    membership = queries.messageFolderIds(row.id);
  } catch (_) {
    throw 'Existing profile message could not be read';
  }
  for (final folder in folders) {
    if (membership.contains(folder.id)) return folder.id;
  }
  return null;
}

/// read_visible_message: an explicit folder must contain the message;
/// without one, the account's inbox folders define visibility.
core_models.MailMessage? readVisibleMessage(
  PebbleStoreWriter writer,
  String accountId,
  String? folderId,
  String messageId,
) {
  final folders = writer.listFoldersFull(accountId);
  final List<String> visible;
  if (folderId != null) {
    if (!folders.any((folder) => folder.id == folderId)) return null;
    visible = [folderId];
  } else {
    visible = [
      for (final folder in folders)
        if (folder.role == 'inbox') folder.id,
    ];
  }
  if (visible.isEmpty) return null;
  final core_models.MailMessage? message;
  try {
    message = writer.getMessage(messageId);
  } catch (_) {
    throw 'Existing profile message could not be read';
  }
  if (message == null || message.accountId != accountId || message.isDeleted) {
    return null;
  }
  final membership = writer.getMessageFolderIds(message.id);
  if (!visible.any(membership.contains)) return null;
  return message;
}

const maxAttachmentExportBytes = 25 * 1024 * 1024;

/// read_attachment_from_profile's file half: size limits and the
/// canonical attachments-root containment check.
facade.AttachmentExport readAttachmentBytes(
  String profileDir,
  PebbleStoreWriter writer,
  core_models.MailMessage message,
  String attachmentId,
) {
  const unavailable = 'Local attachment is unavailable';
  core_models.MailAttachmentRecord? attachment;
  try {
    for (final candidate in writer.listAttachmentsByMessage(message.id)) {
      if (candidate.id == attachmentId) attachment = candidate;
    }
  } catch (_) {
    throw unavailable;
  }
  if (attachment == null || attachment.messageId != message.id) {
    throw unavailable;
  }
  if (attachment.size < 0) throw unavailable;
  if (attachment.size > maxAttachmentExportBytes) {
    throw 'Attachment exceeds the 25 MiB export limit';
  }
  final storedPath = attachment.localPath;
  if (storedPath == null || !File(storedPath).isAbsolute) throw unavailable;
  final String profileCanonical;
  final String root;
  final String source;
  try {
    profileCanonical =
        Directory(cleanProfileDir(profileDir)).resolveSymbolicLinksSync();
    root = '$profileCanonical${Platform.pathSeparator}attachments';
    if (Directory(root).resolveSymbolicLinksSync() != root) throw unavailable;
    source = File(storedPath).resolveSymbolicLinksSync();
  } catch (error) {
    if (error == unavailable) rethrow;
    throw unavailable;
  }
  if (!source.startsWith('$root${Platform.pathSeparator}')) throw unavailable;
  final Uint8List bytes;
  try {
    bytes = File(source).readAsBytesSync();
  } catch (_) {
    throw unavailable;
  }
  return facade.AttachmentExport(filename: attachment.filename, bytes: bytes);
}

/// Opens the existing FTS index only: the directory must already
/// exist inside the canonical profile root and must not need a
/// rebuild (the Rust search_existing fails in both cases).
FtsSearchIndex openExistingSearchIndex(
  String profileDir, {
  String unavailableMessage = 'Existing local search index is unavailable',
  String failureMessage = 'Local search could not be completed',
  String? profileUnavailableMessage,
}) {
  final String root;
  try {
    root = Directory(cleanProfileDir(profileDir)).resolveSymbolicLinksSync();
  } catch (_) {
    throw profileUnavailableMessage ?? unavailableMessage;
  }
  final indexDir = '$root${Platform.pathSeparator}search_index';
  try {
    if (!Directory(indexDir).existsSync() ||
        Directory(indexDir).resolveSymbolicLinksSync() != indexDir ||
        !File(FtsSearchIndex.dbPathFor(indexDir)).existsSync()) {
      throw unavailableMessage;
    }
  } catch (error) {
    if (error == unavailableMessage) rethrow;
    throw unavailableMessage;
  }
  final index = FtsSearchIndex.openExistingReadOnly(indexDir);
  if (index.needsReindex) {
    index.close();
    throw failureMessage;
  }
  return index;
}
