import 'dart:typed_data';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'attachment_export.dart';
import 'rust_api.dart';
import 'src/core/platform_services.dart' show ProfileDatabaseMissing;

const profileChannel = MethodChannel('com.vitta.pebble/profile');
Future<void>? _bridgeInitialization;

Future<void> pruneExpiredProfileExports() async {
  try {
    await loadProfileDirectory();
    await pruneExpiredTemporaryExports();
  } catch (_) {
    // Startup remains available; expired copies can be retried after the next launch.
  }
}

/// Only an iOS container positively identified as unused by the native host
/// gets this recovery action. Ordinary read or authorization failures do not.
class FirstIosProfileRequired implements Exception {
  const FirstIosProfileRequired(this.create);
  final Future<void> Function() create;
}

Future<List<AccountSummary>> _mailboxAccounts(String directory) async {
  try {
    return await listAccountsFromProfile(profileDir: directory);
  } on ProfileDatabaseMissing {
    if (Platform.isIOS) {
      // A failed probe must not reclassify an unknown IO error as a fresh install.
      bool? available;
      try {
        available = await profileChannel.invokeMethod<bool>(
          'canCreateFirstProfile',
        );
      } on PlatformException {
        available = false;
      }
      if (available == true) {
        throw FirstIosProfileRequired(
          () => profileChannel.invokeMethod<void>('createFirstProfile'),
        );
      }
    }
    rethrow;
  }
}

Future<List<AccountSummary>> loadProfileAccounts() async {
  return _mailboxAccounts(await loadProfileDirectory());
}

typedef LoadSyncAccounts =
    Future<({String directory, List<AccountSummary> accounts})> Function();

Future<({String directory, List<AccountSummary> accounts})>
loadProfileSyncAccounts() async {
  final directory = await loadProfileDirectory();
  final accounts = await _mailboxAccounts(directory);
  return (directory: directory, accounts: accounts);
}

Future<SavedContactPage> loadProfileContacts({
  String? query,
  required bool favoriteOnly,
  required int offset,
}) async => listContactsFromProfile(
  profileDir: await loadProfileDirectory(),
  query: query,
  favoriteOnly: favoriteOnly,
  limit: 50,
  offset: offset,
);

Future<List<FolderSummary>> loadProfileFolders(String accountId) async {
  return listFoldersFromProfile(
    profileDir: await loadProfileDirectory(),
    accountId: accountId,
  );
}

/// Badge and mailbox reads are protected by the same iOS admission gate.
Future<MailboxUnreadCounts> loadProfileUnreadCounts({
  required String directory,
  required String? accountId,
}) async {
  bool active() =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  if (Platform.isIOS && !active()) throw StateError('Unread counts are paused');
  if (await loadProfileDirectory() != directory)
    throw StateError('Profile changed');
  return getMailboxUnreadCountsFromProfile(profileDir: directory, accountId: accountId);
}

Future<List<MessageLabels>> loadProfileMessageLabels({
  required String directory,
  required List<MailSelection> selection,
}) async {
  final snapshot = List<MailSelection>.unmodifiable(selection);
  if (await loadProfileDirectory() != directory) {
    throw StateError('Profile changed');
  }
  return getMessageLabelsBatchFromProfile(
    profileDir: directory,
    selection: snapshot,
  );
}

Future<MessagePage> loadProfileMessages({
  String? accountId,
  String? folderId,
  required int offset,
}) async {
  return listMessagesFromProfile(
    profileDir: await loadProfileDirectory(),
    accountId: accountId,
    folderId: folderId,
    limit: 50,
    offset: offset,
  );
}

Future<MessagePage> loadProfileStarredMessages({
  required String? accountId,
  required int offset,
}) async => listStarredMessagesFromProfile(
  profileDir: await loadProfileDirectory(),
  accountId: accountId,
  limit: 50,
  offset: offset,
);

Future<MessagePage> loadProfileSnoozedMessages({
  required String? accountId,
  required int offset,
}) async => listSnoozedMessagesFromProfile(
  profileDir: await loadProfileDirectory(),
  accountId: accountId,
  limit: 50,
  offset: offset,
);

Future<MessagePage> searchProfileMessages({
  required String? accountId,
  required String query,
}) async => searchMessagesFromProfile(
  profileDir: await loadProfileDirectory(),
  accountId: accountId,
  query: query,
);

Future<MessagePage> searchAdvancedProfileMessages({
  required String? accountId,
  required AdvancedMailSearch query,
}) async => advancedSearchFromProfile(
  profileDir: await loadProfileDirectory(),
  accountId: accountId,
  query: query,
);

Future<MessagePage> loadProfileBoard({
  required String? accountId,
  required BoardColumn column,
  required int offset,
}) async => listBoardMessagesFromProfile(
  profileDir: await loadProfileDirectory(),
  accountId: accountId,
  column: column,
  limit: 50,
  offset: offset,
);

Future<MessageDetail?> loadProfileMessageDetail({
  required String accountId,
  String? folderId,
  required String messageId,
  MessagePrivacyMode privacyMode = MessagePrivacyMode.strict,
}) async {
  return getMessageDetailFromProfile(
    profileDir: await loadProfileDirectory(),
    accountId: accountId,
    folderId: folderId,
    messageId: messageId,
    privacyMode: privacyMode,
  );
}

Future<String> loadProfileDirectory() async {
  // The Dart core needs no native initialization; the shared future
  // still deduplicates concurrent bootstrap callers.
  final initialization = _bridgeInitialization ??= initializeRustBridge();
  try {
    await initialization;
  } finally {
    if (identical(_bridgeInitialization, initialization)) {
      _bridgeInitialization = null;
    }
  }
  final platformDirectory =
      Platform.isIOS || Platform.isAndroid || Platform.isMacOS
      ? await profileChannel.invokeMethod<String>('getProfileDirectory')
      : null;
  return resolveProfileDirectory(platformDir: platformDirectory);
}

Future<String> loadProfileStorageNamespace() async {
  return getProfileStorageNamespace(profileDir: await loadProfileDirectory());
}

Future<SavedContact?> loadProfileMessageContact({
  required String accountId,
  String? folderId,
  required String messageId,
  required String address,
  required bool Function() isCurrent,
}) async {
  final profile = await loadProfileDirectory();
  if (!isCurrent()) return null;
  final contact = await getMessageContactFromProfile(
    profileDir: profile,
    accountId: accountId,
    folderId: folderId,
    messageId: messageId,
    address: address,
  );
  return isCurrent() ? contact : null;
}

Future<Uint8List?> loadProfileAttachmentBytes({
  required String accountId,
  String? folderId,
  required String messageId,
  required String attachmentId,
}) async {
  try {
    final profile = await loadProfileDirectory();
    final attachment = await readAttachmentFromProfile(
      profileDir: profile,
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      attachmentId: attachmentId,
    );
    return attachment.bytes;
  } catch (_) {
    return null;
  }
}

Future<bool> exportProfileAttachment({
  required String accountId,
  String? folderId,
  required String messageId,
  required String attachmentId,
  required bool Function() isCurrent,
  bool share = false,
}) async {
  if (!(share ? supportsAttachmentShare : supportsAttachmentSave)) {
    throw UnsupportedError('Attachment export is unavailable');
  }
  final profile = await loadProfileDirectory();
  if (!isCurrent()) return false;
  final attachment = await readAttachmentFromProfile(
    profileDir: profile,
    accountId: accountId,
    folderId: folderId,
    messageId: messageId,
    attachmentId: attachmentId,
  );
  if (!isCurrent()) return false;
  return exportAttachmentToSystem(
    attachment,
    profileDirectory: profile,
    share: share,
    isCurrent: isCurrent,
  );
}

Future<bool> shareProfileAttachment({
  required String accountId,
  String? folderId,
  required String messageId,
  required String attachmentId,
  required bool Function() isCurrent,
}) => exportProfileAttachment(
  accountId: accountId,
  folderId: folderId,
  messageId: messageId,
  attachmentId: attachmentId,
  isCurrent: isCurrent,
  share: true,
);

Future<bool> openProfileAttachment({
  required String accountId,
  String? folderId,
  required String messageId,
  required String attachmentId,
  required bool Function() isCurrent,
}) async {
  if (!supportsAttachmentOpen) {
    throw UnsupportedError('Opening attachments is unavailable');
  }
  final profile = await loadProfileDirectory();
  if (!isCurrent()) return false;
  final attachment = await readAttachmentFromProfile(
    profileDir: profile,
    accountId: accountId,
    folderId: folderId,
    messageId: messageId,
    attachmentId: attachmentId,
  );
  if (!isCurrent() || await loadProfileDirectory() != profile || !isCurrent()) {
    return false;
  }
  return openAttachmentToSystem(attachment, isCurrent: isCurrent);
}
