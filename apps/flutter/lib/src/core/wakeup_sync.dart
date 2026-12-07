/// Background push wakeup sync; Dart port of crates/pebble-nse
/// (sync_wakeup_mail + store_and_summarize_messages). Used by the
/// Android FCM headless engine (lib/background_push.dart); iOS uses
/// the Swift implementation in the notification service extension.
///
/// Fetches at most 5 recent inbox messages for one account, stores
/// them into the shared profile database under the writer lease,
/// flags them in search_pending for the main app to index, evaluates
/// the global mail rules and summarizes the newest notification
/// candidate.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'access.dart';
import 'credential_store.dart';
import 'credentials.dart';
import 'gmail_provider.dart';
import 'imap_provider.dart';
import 'mime_parser.dart';
import 'models.dart';
import 'outlook_provider.dart';
import 'pebble_crypto.dart';
import 'pop3_provider.dart';
import 'rules.dart';
import 'store_write.dart';
import 'thread.dart';

const maxWakeupFetchMessages = 5;

class WakeupSyncResult {
  const WakeupSyncResult({
    required this.ok,
    required this.shouldNotify,
    required this.accountId,
    this.messageId,
    this.senderName,
    this.senderAddress,
    this.subject,
    this.snippet,
    required this.newCount,
    required this.totalUnread,
    this.error,
  });

  factory WakeupSyncResult.failure(String accountId, String error) =>
      WakeupSyncResult(
        ok: false,
        shouldNotify: false,
        accountId: accountId,
        newCount: 0,
        totalUnread: 0,
        error: error,
      );

  final bool ok;
  final bool shouldNotify;
  final String accountId;
  final String? messageId;
  final String? senderName;
  final String? senderAddress;
  final String? subject;
  final String? snippet;
  final int newCount;
  final int totalUnread;
  final String? error;

  Map<String, Object?> toMap() => {
        'ok': ok,
        'should_notify': shouldNotify,
        'account_id': accountId,
        'message_id': messageId,
        'sender_name': senderName,
        'sender_address': senderAddress,
        'subject': subject,
        'snippet': snippet,
        'new_count': newCount,
        'total_unread': totalUnread,
        if (error != null) 'error': error,
      };
}

Future<WakeupSyncResult> syncWakeupMail({
  required String dataDir,
  required String dekHex,
  required String accountId,
  String? cursorHint,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final clamped = timeout < const Duration(seconds: 5)
      ? const Duration(seconds: 5)
      : (timeout > const Duration(seconds: 25)
          ? const Duration(seconds: 25)
          : timeout);
  try {
    return await _syncWakeupMailInner(dataDir, dekHex, accountId)
        .timeout(clamped);
  } on TimeoutException {
    return WakeupSyncResult.failure(
      accountId,
      'Background push sync timed out after ${clamped.inSeconds}s',
    );
  } catch (error) {
    return WakeupSyncResult.failure(accountId, _errorText(error));
  }
}

String _errorText(Object error) {
  if (error is StateError) return error.message;
  return error.toString();
}

Future<WakeupSyncResult> _syncWakeupMailInner(
  String dataDir,
  String dekHex,
  String accountId,
) async {
  final dbPath =
      '$dataDir${Platform.pathSeparator}db${Platform.pathSeparator}pebble.db';
  if (!File(dbPath).existsSync()) {
    throw StateError('Pebble database not found at $dbPath');
  }
  final guard = await ProfileWriterGuard.tryAcquire(dataDir);
  if (guard == null) {
    throw StateError(
        'Background push sync could not acquire the profile writer lease');
  }
  try {
    final store = PebbleStoreWriter.open(dbPath);
    try {
      final crypto = PebbleCrypto.fromKeyHex(dekHex);
      final creds = CredentialStore(store, crypto);
      final account = store.getFullAccount(accountId);
      if (account == null) {
        throw StateError('Account $accountId not found');
      }
      final inbox = _ensureInboxFolder(store, account);
      final authBytes = await creds.loadAccountAuthData(accountId);
      if (authBytes == null) {
        throw StateError('No stored auth_data for account $accountId');
      }
      final fetched = switch (account.provider) {
        'imap' => await _fetchImap(store, creds, account, inbox),
        'gmail' => await _fetchGmail(store, account, authBytes),
        'outlook' => await _fetchOutlook(store, account, inbox, authBytes),
        'pop3' => await _fetchPop3(store, creds, account),
        _ => throw StateError('Unsupported provider ${account.provider}'),
      };
      return _storeAndSummarize(store, accountId, inbox.id, fetched);
    } finally {
      store.close();
    }
  } finally {
    await guard.release();
  }
}

FolderRecord _ensureInboxFolder(
  PebbleStoreWriter store,
  FullAccountRecord account,
) {
  final existing = store.findFolderByRoleOrNull(account.id, 'inbox');
  if (existing != null) return existing;
  final folder = FolderRecord(
    id: newId(),
    accountId: account.id,
    remoteId: account.provider == 'outlook' ? 'inbox' : 'INBOX',
    name: 'INBOX',
    role: 'inbox',
    isSystem: true,
    sortOrder: 0,
  );
  final id = store.insertFolder(folder);
  return FolderRecord(
    id: id,
    accountId: folder.accountId,
    remoteId: folder.remoteId,
    name: folder.name,
    folderType: folder.folderType,
    role: folder.role,
    parentId: folder.parentId,
    color: folder.color,
    isSystem: folder.isSystem,
    sortOrder: folder.sortOrder,
  );
}

MailMessage _messageFromParsed(
  String accountId,
  String remoteId,
  ParsedMessage parsed,
  int now,
) {
  return MailMessage(
    id: newId(),
    accountId: accountId,
    remoteId: remoteId,
    messageIdHeader: parsed.messageIdHeader,
    inReplyTo: parsed.inReplyTo,
    referencesHeader: parsed.referencesHeader,
    subject: parsed.subject,
    snippet: parsed.snippet,
    fromAddress: parsed.fromAddress,
    fromName: parsed.fromName,
    toList: parsed.toList,
    ccList: parsed.ccList,
    bccList: parsed.bccList,
    bodyText: parsed.bodyText,
    bodyHtmlRaw: parsed.bodyHtml,
    hasAttachments: parsed.hasAttachments,
    isRead: false,
    isStarred: false,
    isDraft: false,
    date: parsed.date,
    isDeleted: false,
    createdAt: now,
    updatedAt: now,
  );
}

Future<List<MailMessage>> _fetchImap(
  PebbleStoreWriter store,
  CredentialStore creds,
  FullAccountRecord account,
  FolderRecord inbox,
) async {
  final config = await loadImapConfig(creds, account.id);
  final sinceRaw = store.getMaxRemoteId(account.id, inbox.id);
  final sinceUid = sinceRaw == null ? null : int.tryParse(sinceRaw);
  final provider = ImapProvider(config);
  await provider.connect();
  final List<(int, ParsedMessage)> raw;
  try {
    raw = await provider.fetchMessagesRaw(
      inbox.remoteId,
      sinceUid,
      maxWakeupFetchMessages,
    );
  } finally {
    await provider.disconnect();
  }
  final now = PebbleStoreWriter.nowSeconds();
  final messages = <MailMessage>[];
  for (final (uid, parsed) in raw) {
    final remoteId = uid.toString();
    if (store.hasMessageByRemoteId(account.id, remoteId)) continue;
    messages.add(_messageFromParsed(account.id, remoteId, parsed, now));
  }
  return messages;
}

String _oauthAccessToken(Uint8List authBytes) {
  try {
    final decoded = jsonDecode(utf8.decode(authBytes));
    if (decoded is Map<String, dynamic>) {
      final token = decoded['access_token'];
      if (token is String && token.isNotEmpty) return token;
    }
  } catch (_) {}
  throw StateError('Invalid OAuth auth blob');
}

Future<List<MailMessage>> _fetchGmail(
  PebbleStoreWriter store,
  FullAccountRecord account,
  Uint8List authBytes,
) async {
  final provider = GmailProvider(_oauthAccessToken(authBytes));
  final (refs, _) =
      await provider.listMessageIds('INBOX', maxWakeupFetchMessages, null);
  final messages = <MailMessage>[];
  for (final ref in refs) {
    if (store.hasMessageByRemoteId(account.id, ref.id)) continue;
    try {
      messages.add(await provider.fetchFullMessage(ref.id, account.id));
    } catch (_) {
      // Per-message failures only skip that message, as in Rust.
    }
  }
  return messages;
}

Future<List<MailMessage>> _fetchOutlook(
  PebbleStoreWriter store,
  FullAccountRecord account,
  FolderRecord inbox,
  Uint8List authBytes,
) async {
  final provider = OutlookProvider(_oauthAccessToken(authBytes), account.id);
  final page = await provider.fetchDeltaPage(inbox.remoteId, null);
  final fresh = [
    for (final message in page.messages)
      if (!store.hasMessageByRemoteId(account.id, message.remoteId)) message,
  ];
  fresh.sort((a, b) => b.date.compareTo(a.date));
  return fresh.take(maxWakeupFetchMessages).toList();
}

Future<List<MailMessage>> _fetchPop3(
  PebbleStoreWriter store,
  CredentialStore creds,
  FullAccountRecord account,
) async {
  final config = await loadPop3Config(creds, account.id);
  final provider = Pop3Provider(config);
  final (_, retrieved) = await provider.listAndRetrieveSelected((refs) {
    final chosen = <Pop3MessageRef>[];
    for (final ref in refs.reversed) {
      if (chosen.length >= maxWakeupFetchMessages) break;
      if (!store.hasMessageByRemoteId(account.id, ref.uid)) chosen.add(ref);
    }
    return chosen;
  });
  final now = PebbleStoreWriter.nowSeconds();
  final messages = <MailMessage>[];
  for (final (ref, raw) in retrieved) {
    final ParsedMessage parsed;
    try {
      parsed = parseRawEmail(raw);
    } catch (_) {
      continue;
    }
    messages.add(_messageFromParsed(account.id, ref.uid, parsed, now));
  }
  return messages;
}

MailMessage _withRead(MailMessage message, bool isRead) {
  return MailMessage(
    id: message.id,
    accountId: message.accountId,
    remoteId: message.remoteId,
    messageIdHeader: message.messageIdHeader,
    inReplyTo: message.inReplyTo,
    referencesHeader: message.referencesHeader,
    threadId: message.threadId,
    subject: message.subject,
    snippet: message.snippet,
    fromAddress: message.fromAddress,
    fromName: message.fromName,
    toList: message.toList,
    ccList: message.ccList,
    bccList: message.bccList,
    bodyText: message.bodyText,
    bodyHtmlRaw: message.bodyHtmlRaw,
    hasAttachments: message.hasAttachments,
    isRead: isRead,
    isStarred: message.isStarred,
    isDraft: message.isDraft,
    date: message.date,
    remoteVersion: message.remoteVersion,
    isDeleted: message.isDeleted,
    deletedAt: message.deletedAt,
    createdAt: message.createdAt,
    updatedAt: message.updatedAt,
  );
}

WakeupSyncResult _storeAndSummarize(
  PebbleStoreWriter store,
  String accountId,
  String inboxFolderId,
  List<MailMessage> messages,
) {
  final engine = RuleEngine.fromRules(store.listRules());
  final insertedIds = <String>[];
  final candidates = <MailMessage>[];
  for (var message in messages) {
    if (store.hasMessageByRemoteId(accountId, message.remoteId)) continue;
    final actions = engine.evaluate(message);
    var targetFolder = inboxFolderId;
    var suppressed = message.isRead;
    for (final action in actions) {
      switch (action) {
        case RuleMarkRead():
          message = _withRead(message, true);
          suppressed = true;
        case RuleArchive():
          suppressed = true;
          final archive = store.findFolderByRoleOrNull(accountId, 'archive');
          if (archive != null) targetFolder = archive.id;
        case RuleMoveToFolder(:final folderName):
          targetFolder = folderName;
        case RuleAddLabel() || RuleSetKanbanColumn():
          break;
      }
    }
    store.insertMessage(message, [targetFolder]);
    insertedIds.add(message.id);
    final now = PebbleStoreWriter.nowSeconds();
    for (final action in actions) {
      switch (action) {
        case RuleAddLabel(:final label):
          try {
            store.addLabel(message.id, label);
          } catch (_) {}
        case RuleSetKanbanColumn(:final column):
          try {
            store.upsertKanbanCard(KanbanCardRecord(
              messageId: message.id,
              column: column,
              position: 0,
              createdAt: now,
              updatedAt: now,
            ));
          } catch (_) {}
        case RuleMarkRead() || RuleArchive() || RuleMoveToFolder():
          break;
      }
    }
    if (!suppressed) candidates.add(message);
  }
  if (insertedIds.isNotEmpty) {
    store.addSearchPending(insertedIds, 'index');
  }
  final totalUnread = store
      .getUnreadCountsByAccount()
      .values
      .fold(0, (sum, count) => sum + count);
  candidates.sort((a, b) => b.date.compareTo(a.date));
  final newest = candidates.isEmpty ? null : candidates.first;
  return WakeupSyncResult(
    ok: true,
    shouldNotify: newest != null,
    accountId: accountId,
    messageId: newest?.id,
    senderName: newest == null
        ? null
        : (newest.fromName.trim().isNotEmpty
            ? newest.fromName
            : newest.fromAddress),
    senderAddress: newest?.fromAddress,
    subject: newest?.subject,
    snippet: newest?.snippet,
    newCount: candidates.length,
    totalUnread: totalUnread,
  );
}
