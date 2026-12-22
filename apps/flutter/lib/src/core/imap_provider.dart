import 'dart:async';

import 'package:enough_mail/enough_mail.dart';

import 'folder_roles.dart';
import 'mime_parser.dart';
import 'models.dart';
import 'thread.dart';

/// Bounds for one IMAP connection. enough_mail leaves response timeouts
/// unset by default, so a command on a half-open connection (after a
/// network or proxy switch) would wait forever and stall the sync pass.
/// Connect includes the server greeting, which enough_mail does not bound.
const imapConnectTimeout = Duration(seconds: 30);
const imapResponseTimeout = Duration(seconds: 90);
const imapWriteTimeout = Duration(seconds: 30);

/// IMAP provider, ported from pebble-mail/src/imap.rs on enough_mail.
///
/// The sync-facing surface mirrors the Rust provider: connection with
/// LOGIN or XOAUTH2 (a stored password that looks like a JWT access
/// token selects XOAUTH2), folder discovery with role detection,
/// UID/sequence fetches, flag fetches with CONDSTORE modseq, and IDLE.
/// Write-backs (STORE/COPY/APPEND, remote drafts) land with the session
/// layer in P3.
///
/// One deviation from the Rust shape: fetches return parsed messages
/// instead of raw bytes, because enough_mail decodes FETCH responses
/// into MimeMessage. Parsing shares the exact code path of
/// parse_raw_email (see mime_parser.dart).
class ImapMailException implements Exception {
  ImapMailException(this.message);
  final String message;
  @override
  String toString() => message;
}

enum ImapSecurity { tls, startTls, plain }

class ImapConfig {
  const ImapConfig({
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    this.security = ImapSecurity.tls,
    this.acceptInvalidCerts = false,
    this.proxyHost,
    this.proxyPort,
  });

  final String host;
  final int port;
  final String username;
  final String password;
  final ImapSecurity security;
  final bool acceptInvalidCerts;
  final String? proxyHost;
  final int? proxyPort;

  /// Deserialize the stored sync-state form, including the legacy
  /// `use_tls` boolean (false means plain, anything else TLS).
  factory ImapConfig.fromJson(Map<String, dynamic> json) {
    ImapSecurity security;
    final rawSecurity = (json['security'] as String?)?.toLowerCase();
    if (rawSecurity == 'starttls') {
      security = ImapSecurity.startTls;
    } else if (rawSecurity == 'plain') {
      security = ImapSecurity.plain;
    } else if (rawSecurity == 'tls') {
      security = ImapSecurity.tls;
    } else {
      security = json['use_tls'] == false
          ? ImapSecurity.plain
          : ImapSecurity.tls;
    }
    final proxy = json['proxy'] as Map<String, dynamic>?;
    return ImapConfig(
      host: json['host'] as String,
      port: (json['port'] as num).toInt(),
      username: json['username'] as String,
      password: json['password'] as String? ?? '',
      security: security,
      acceptInvalidCerts: json['accept_invalid_certs'] as bool? ?? false,
      proxyHost: proxy?['host'] as String?,
      proxyPort: (proxy?['port'] as num?)?.toInt(),
    );
  }
}

/// Whether a failure is worth reconnecting for. A session the server
/// ended because the access token expired counts: the reconnect that
/// follows is the only thing that asks for a new token.
bool isRetryableImapConnectionError(Object error) {
  if (isExpiredAccessTokenError(error)) return true;
  final lower = error.toString().toLowerCase();
  return lower.contains('os error 10053') ||
      lower.contains('connection reset') ||
      lower.contains('connection aborted') ||
      lower.contains('broken pipe') ||
      lower.contains('connection closed') ||
      lower.contains('closed connection') ||
      lower.contains('tls close_notify') ||
      lower.contains('unexpected eof') ||
      lower.contains('unexpected-eof') ||
      lower.contains('timeout') ||
      lower.contains('timed out') ||
      lower.trim() == 'not connected';
}

bool isMissingImapMailboxError(Object error) {
  final lower = error.toString().toLowerCase();
  return lower.contains('folder not exist') ||
      lower.contains('mailbox does not exist') ||
      lower.contains("mailbox doesn't exist") ||
      lower.contains('no such mailbox');
}

bool isExpiredAccessTokenError(Object error) {
  final lower = error.toString().toLowerCase();
  return lower.contains('invalid_grant') ||
      (lower.contains('expired') && lower.contains('token'));
}

/// OAuth access tokens are JWTs; a stored password starting with the
/// JWT header prefix is used with XOAUTH2 instead of LOGIN.
bool looksLikeAccessToken(String password) => password.startsWith('eyJ');

/// Whether this host requires an RFC 2971 ID command before LOGIN
/// (Coremail-based servers reject as "Unsafe Login" without it).
bool needsIdCommand(String host) {
  final h = host.toLowerCase();
  return const [
    '163.com',
    '126.com',
    '188.com',
    'yeah.net',
    'netease.com',
    'sina.com',
    'sina.cn',
    'qq.com',
    'exmail.qq.com',
    'tencent.com',
  ].any(h.contains);
}

/// UIDs from a search result that are newer than [sinceUid], sorted
/// and deduplicated (the `UID n:*` search also returns the last
/// message when nothing is newer, which the filter removes).
List<int> incrementalFetchUids(int? sinceUid, List<int> searchedUids) {
  if (sinceUid == null) return List.of(searchedUids);
  final uids = searchedUids.where((u) => u > sinceUid).toSet().toList()
    ..sort();
  return uids;
}

bool shouldSearchIncrementalUids(int nextUid, int? mailboxUidNext) =>
    mailboxUidNext == null || nextUid < mailboxUidNext;

class ImapMailboxStatus {
  const ImapMailboxStatus({
    required this.exists,
    this.uidValidity,
    this.highestModseq,
    this.uidNext,
  });

  final int exists;
  final int? uidValidity;
  final int? highestModseq;
  final int? uidNext;
}

enum ImapIdleEventKind { newMail, timeout, error }

class ImapIdleEvent {
  const ImapIdleEvent(this.kind, [this.errorMessage]);
  final ImapIdleEventKind kind;
  final String? errorMessage;
}

/// The provider surface the sync worker drives. The concrete
/// [ImapProvider] talks to a server through enough_mail; tests
/// substitute an in-memory implementation.
abstract class ImapSyncProvider {
  ImapConfig get config;
  Future<void> connect();
  Future<void> connectWithFreshToken();
  Future<void> connectRefreshingExpiredToken();
  Future<void> disconnect();
  Future<List<FolderRecord>> listFolders(String accountId);
  Future<ImapMailboxStatus> getMailboxStatus(String mailbox);
  Future<List<(int, ParsedMessage)>> fetchMessagesRaw(
    String mailbox,
    int? sinceUid,
    int limit,
  );
  Future<List<(int, ParsedMessage)>> fetchMessagesPage(
    String mailbox,
    int startSeq,
    int endSeq,
  );
  Future<List<(int, bool, bool)>> fetchFlags(String mailbox, List<int> uids);
  Future<(List<(int, bool, bool)>, int)> fetchFlagsWithModseq(
    String mailbox,
    List<int> uids,
  );
  Future<List<int>> fetchAllUids(String mailbox);
  Future<int> selectExists(String mailbox);
  Future<int?> getHighestModseq(String mailbox);
  Future<bool> supportsIdle();
  Future<bool> supportsCondstore();
  Future<ImapIdleEvent> idleWait(String mailbox, Duration timeout);
}

/// The write-back surface the mutation/session layer drives
/// (set_flags, move with dedup, delete from imap.rs).
abstract class ImapWriteProvider {
  Future<void> setFlags(
    String mailbox,
    int uid, {
    bool? isRead,
    bool? isStarred,
  });
  Future<void> setFlagsBulk(String mailbox, List<int> uids, bool isRead);
  Future<int> moveMessageWithDedup(
    String sourceMailbox,
    int uid,
    String destMailbox,
    String? messageIdHeader,
  );
  Future<void> deleteMessage(String mailbox, int uid);
}

/// imap_sequence_set: sorted, deduplicated, range-compressed
/// sequence set (e.g. `1:3,7,9:10`); null for an empty list.
String? imapSequenceSet(List<int> uids) {
  if (uids.isEmpty) return null;
  final sorted = [...uids]..sort();
  final deduped = <int>[];
  for (final uid in sorted) {
    if (deduped.isEmpty || deduped.last != uid) deduped.add(uid);
  }
  String render(int start, int end) =>
      start == end ? '$start' : '$start:$end';
  final parts = <String>[];
  var rangeStart = deduped.first;
  var rangeEnd = deduped.first;
  for (final uid in deduped.skip(1)) {
    if (uid == rangeEnd + 1) {
      rangeEnd = uid;
      continue;
    }
    parts.add(render(rangeStart, rangeEnd));
    rangeStart = uid;
    rangeEnd = uid;
  }
  parts.add(render(rangeStart, rangeEnd));
  return parts.join(',');
}

/// move_uid::quoted: an IMAP quoted string; control characters are
/// rejected outright.
String imapQuoted(String value) {
  for (final unit in value.codeUnits) {
    if (unit < 0x20 || unit == 0x7f) {
      throw ImapMailException('Invalid IMAP command argument');
    }
  }
  return '"${value.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"';
}

/// Whether an error from a MOVE attempt means the server refused the
/// command (tagged NO/BAD) rather than a connection failure.
/// enough_mail surfaces refusals as ImapException; socket and timeout
/// failures keep their dart:io types. Mirrors the Rust match on
/// async-imap Error::No / Error::Bad.
bool isImapCommandRefusal(Object error) => error is ImapException;

/// Produces a fresh OAuth access token on demand.
typedef ImapTokenRefresher = Future<String> Function();

class ImapProvider implements ImapSyncProvider, ImapWriteProvider {
  ImapProvider(
    this.config, {
    this.tokenRefresher,
    this.connectTimeout = imapConnectTimeout,
    this.responseTimeout = imapResponseTimeout,
    this.writeTimeout = imapWriteTimeout,
  });

  @override
  final ImapConfig config;
  final ImapTokenRefresher? tokenRefresher;
  final Duration connectTimeout;
  final Duration responseTimeout;
  final Duration writeTimeout;

  ImapClient? _client;
  String? _accessTokenOverride;
  final Map<String, Mailbox> _mailboxes = {};

  ImapClient get _requireClient {
    final client = _client;
    if (client == null) throw ImapMailException('Not connected');
    return client;
  }

  String get _effectivePassword => _accessTokenOverride ?? config.password;

  Future<void> _connectInternal(bool forceRefresh) async {
    if (forceRefresh && tokenRefresher != null) {
      _accessTokenOverride = await tokenRefresher!();
    }
    final client = ImapClient(
      isLogEnabled: false,
      defaultWriteTimeout: writeTimeout,
      defaultResponseTimeout: responseTimeout,
      onBadCertificate: config.acceptInvalidCerts ? (_) => true : null,
    );
    try {
      await client
          .connectToServer(
            config.host,
            config.port,
            isSecure: config.security == ImapSecurity.tls,
          )
          .timeout(connectTimeout);
      if (config.security == ImapSecurity.startTls) {
        await client.startTls();
      }
      if (needsIdCommand(config.host)) {
        try {
          await client.id(clientId: const Id(name: 'Pebble', version: '1.0'));
        } catch (_) {
          // ID is a pre-login requirement on Coremail hosts but must
          // not fail the connection elsewhere.
        }
      }
      final password = _effectivePassword;
      if (looksLikeAccessToken(password)) {
        await client.authenticateWithOAuth2(config.username, password);
      } else {
        await client.login(config.username, password);
      }
    } catch (e) {
      try {
        await client.disconnect();
      } catch (_) {}
      if (e is TimeoutException) {
        throw ImapMailException('IMAP connect timed out');
      }
      throw ImapMailException(e.toString());
    }
    _client = client;
    _mailboxes.clear();
  }

  @override
  Future<void> connect() => _connectInternal(false);

  @override
  Future<void> connectWithFreshToken() => _connectInternal(true);

  @override
  Future<void> connectRefreshingExpiredToken() async {
    try {
      await connect();
    } catch (e) {
      if (isExpiredAccessTokenError(e)) {
        await connectWithFreshToken();
        return;
      }
      rethrow;
    }
  }

  @override
  Future<void> disconnect() async {
    final client = _client;
    _client = null;
    _mailboxes.clear();
    if (client != null) {
      try {
        // Logout is courtesy on a live session; on a dead connection the
        // tagged reply never arrives, so keep cleanup short.
        await client.logout().timeout(const Duration(seconds: 3));
      } catch (_) {}
      try {
        await client.disconnect();
      } catch (_) {}
    }
  }

  String? _roleFromFlags(Mailbox mailbox) {
    // The Rust provider scans LIST attributes in order for Archive,
    // Drafts, Junk, Sent, Trash, \Inbox; enough_mail exposes flags as
    // a set, so the same precedence order is applied explicitly.
    if (mailbox.isArchive) return 'archive';
    if (mailbox.isDrafts) return 'drafts';
    if (mailbox.isJunk) return 'spam';
    if (mailbox.isSent) return 'sent';
    if (mailbox.isTrash) return 'trash';
    if (mailbox.isInbox) return 'inbox';
    return null;
  }

  @override
  Future<List<FolderRecord>> listFolders(String accountId) async {
    final client = _requireClient;
    final List<Mailbox> mailboxes;
    try {
      mailboxes = await client.listMailboxes();
    } catch (e) {
      throw ImapMailException('LIST failed: $e');
    }
    _mailboxes.clear();
    final folders = <FolderRecord>[];
    for (final mailbox in mailboxes) {
      _mailboxes[mailbox.encodedPath] = mailbox;
      if (mailbox.isNotSelectable) continue;
      final role =
          _roleFromFlags(mailbox) ??
          detectFolderRole(mailbox.encodedPath) ??
          detectFolderRole(mailbox.path);
      folders.add(
        FolderRecord(
          id: newId(),
          accountId: accountId,
          remoteId: mailbox.encodedPath,
          name: mailbox.path,
          folderType: 'folder',
          role: role,
          isSystem: true,
          sortOrder: folderRoleSortOrder(role),
        ),
      );
    }
    folders.sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    return folders;
  }

  Future<Mailbox> _select(String mailbox) async {
    final client = _requireClient;
    try {
      final known = _mailboxes[mailbox];
      if (known != null) return await client.selectMailbox(known);
      return await client.selectMailboxByPath(mailbox);
    } catch (e) {
      throw ImapMailException(e.toString());
    }
  }

  // enough_mail re-encodes the final command-path component; preserve parent wire encoding.
  String _commandTargetPath(String mailbox) {
    final client = _requireClient;
    if (client.serverInfo.supportsUtf8) return mailbox;
    final separator = client.serverInfo.pathSeparator ?? '/';
    final index = mailbox.lastIndexOf(separator);
    final start = index < 0 ? 0 : index + separator.length;
    final component = mailbox.substring(start);
    final decodedComponent = Mailbox(
      encodedName: component,
      encodedPath: component,
      flags: [],
      pathSeparator: separator,
    ).name;
    return mailbox.substring(0, start) + decodedComponent;
  }

  @override
  Future<ImapMailboxStatus> getMailboxStatus(String mailbox) async {
    final box = await _select(mailbox);
    return ImapMailboxStatus(
      exists: box.messagesExists,
      uidValidity: box.uidValidity,
      highestModseq: box.highestModSequence,
      uidNext: box.uidNext,
    );
  }

  List<(int, ParsedMessage)> _convert(FetchImapResult result) {
    final out = <(int, ParsedMessage)>[];
    for (final message in result.messages) {
      final uid = message.uid;
      if (uid == null) continue;
      out.add((uid, parseMimeMessage(message)));
    }
    return out;
  }

  Future<List<(int, ParsedMessage)>> _fetchSequenceRange(
    ImapClient client,
    int startSeq,
    int endSeq,
  ) async {
    final FetchImapResult result;
    try {
      result = await client.fetchMessages(
        MessageSequence.fromRange(startSeq, endSeq),
        '(UID BODY.PEEK[])',
      );
    } catch (e) {
      throw ImapMailException('FETCH failed: $e');
    }
    return _convert(result);
  }

  @override
  Future<List<(int, ParsedMessage)>> fetchMessagesRaw(
    String mailbox,
    int? sinceUid,
    int limit,
  ) async {
    final client = _requireClient;
    final box = await _select(mailbox);
    final exists = box.messagesExists;
    if (exists == 0) return const [];
    if (sinceUid != null) {
      final nextUid = sinceUid + 1;
      if (!shouldSearchIncrementalUids(nextUid, box.uidNext)) return const [];
      final SearchImapResult search;
      try {
        search = await client.uidSearchMessages(
          searchCriteria: 'UID $nextUid:*',
        );
      } catch (e) {
        throw ImapMailException('UID SEARCH failed: $e');
      }
      final searched = search.matchingSequence?.toList() ?? const <int>[];
      final fetchUids = incrementalFetchUids(sinceUid, searched);
      if (fetchUids.isEmpty) return const [];
      final FetchImapResult result;
      try {
        result = await client.uidFetchMessages(
          MessageSequence.fromIds(fetchUids, isUid: true),
          '(UID BODY.PEEK[])',
        );
      } catch (e) {
        throw ImapMailException('UID FETCH failed: $e');
      }
      return _convert(result);
    }
    final start = exists > limit ? exists - limit + 1 : 1;
    return _fetchSequenceRange(client, start, exists);
  }

  @override
  Future<List<(int, ParsedMessage)>> fetchMessagesPage(
    String mailbox,
    int startSeq,
    int endSeq,
  ) async {
    if (startSeq == 0 || endSeq < startSeq) return const [];
    final client = _requireClient;
    final box = await _select(mailbox);
    final exists = box.messagesExists;
    if (exists == 0 || startSeq > exists) return const [];
    final end = endSeq < exists ? endSeq : exists;
    return _fetchSequenceRange(client, startSeq, end);
  }

  @override
  Future<List<(int, bool, bool)>> fetchFlags(
    String mailbox,
    List<int> uids,
  ) async {
    if (uids.isEmpty) return const [];
    final client = _requireClient;
    await _select(mailbox);
    final FetchImapResult result;
    try {
      result = await client.uidFetchMessages(
        MessageSequence.fromIds(uids, isUid: true),
        'FLAGS',
      );
    } catch (e) {
      throw ImapMailException('UID FETCH FLAGS failed: $e');
    }
    return [
      for (final m in result.messages)
        if (m.uid != null) (m.uid!, m.isSeen, m.isFlagged),
    ];
  }

  @override
  Future<(List<(int, bool, bool)>, int)> fetchFlagsWithModseq(
    String mailbox,
    List<int> uids,
  ) async {
    if (uids.isEmpty) return (const <(int, bool, bool)>[], 0);
    final client = _requireClient;
    await _select(mailbox);
    final FetchImapResult result;
    try {
      result = await client.uidFetchMessages(
        MessageSequence.fromIds(uids, isUid: true),
        '(FLAGS MODSEQ)',
      );
    } catch (e) {
      throw ImapMailException('UID FETCH FLAGS MODSEQ failed: $e');
    }
    var highest = 0;
    final flags = <(int, bool, bool)>[];
    for (final m in result.messages) {
      final uid = m.uid;
      if (uid == null) continue;
      final ms = m.modSequence;
      if (ms != null && ms > highest) highest = ms;
      flags.add((uid, m.isSeen, m.isFlagged));
    }
    return (flags, highest);
  }

  @override
  Future<List<int>> fetchAllUids(String mailbox) async {
    final client = _requireClient;
    await _select(mailbox);
    try {
      final search = await client.uidSearchMessages(searchCriteria: 'ALL');
      return search.matchingSequence?.toList() ?? const [];
    } catch (e) {
      throw ImapMailException('UID SEARCH ALL failed: $e');
    }
  }

  @override
  Future<int> selectExists(String mailbox) async {
    final box = await _select(mailbox);
    return box.messagesExists;
  }

  @override
  Future<int?> getHighestModseq(String mailbox) async =>
      (await getMailboxStatus(mailbox)).highestModseq;

  Future<bool> _hasCapability(String name) async {
    final client = _client;
    if (client == null) return false;
    try {
      final caps = await client.capability();
      return caps.any((c) => c.name.toUpperCase() == name);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> supportsIdle() => _hasCapability('IDLE');

  @override
  Future<bool> supportsCondstore() => _hasCapability('CONDSTORE');

  @override
  Future<ImapIdleEvent> idleWait(String mailbox, Duration timeout) async {
    final client = _requireClient;
    await _select(mailbox);
    try {
      await client.idleStart();
    } catch (e) {
      return ImapIdleEvent(ImapIdleEventKind.error, 'IDLE start failed: $e');
    }
    try {
      await client.eventBus.on<ImapEvent>().first.timeout(timeout);
      return const ImapIdleEvent(ImapIdleEventKind.newMail);
    } on TimeoutException {
      return const ImapIdleEvent(ImapIdleEventKind.timeout);
    } catch (e) {
      return ImapIdleEvent(ImapIdleEventKind.error, 'IDLE wait error: $e');
    } finally {
      try {
        await client.idleDone();
      } catch (_) {}
    }
  }

  // --- Write-backs (imap.rs set_flags / move / delete) ---

  @override
  Future<void> setFlags(
    String mailbox,
    int uid, {
    bool? isRead,
    bool? isStarred,
  }) async {
    final client = _requireClient;
    await _select(mailbox);
    final sequence = MessageSequence.fromId(uid, isUid: true);
    try {
      if (isRead != null) {
        await client.uidStore(
          sequence,
          ['\\Seen'],
          action: isRead ? StoreAction.add : StoreAction.remove,
        );
      }
      if (isStarred != null) {
        await client.uidStore(
          sequence,
          ['\\Flagged'],
          action: isStarred ? StoreAction.add : StoreAction.remove,
        );
      }
    } catch (e) {
      throw ImapMailException(e.toString());
    }
  }

  @override
  Future<void> setFlagsBulk(String mailbox, List<int> uids, bool isRead) async {
    final set = imapSequenceSet(uids);
    if (set == null) return;
    final client = _requireClient;
    await _select(mailbox);
    try {
      await client.uidStore(
        MessageSequence.parse(set, isUidSequence: true),
        ['\\Seen'],
        action: isRead ? StoreAction.add : StoreAction.remove,
      );
    } catch (e) {
      throw ImapMailException(e.toString());
    }
  }

  @override
  Future<void> deleteMessage(String mailbox, int uid) async {
    final client = _requireClient;
    await _select(mailbox);
    try {
      await client.uidStore(
        MessageSequence.fromId(uid, isUid: true),
        ['\\Deleted'],
        action: StoreAction.add,
      );
      await client.expunge();
    } catch (e) {
      throw ImapMailException(e.toString());
    }
  }

  /// The destination UID from a MOVE/COPY result's COPYUID code,
  /// validated the way move_uid::command validates it: the mapping
  /// must be a singleton for exactly this source UID under a nonzero
  /// UIDVALIDITY. Returns null when the server sent no COPYUID at
  /// all; throws when it sent an invalid one.
  int? _copyUidDestination(GenericImapResult result, int uid) {
    final code = result.responseCodeCopyUid;
    if (code == null) return null;
    int? singleton(MessageSequence? sequence) {
      if (sequence == null) return null;
      final list = sequence.toList();
      return list.length == 1 && list.first > 0 ? list.first : null;
    }

    final sourceUid = singleton(code.originalSequence);
    final destUid = singleton(code.targetSequence);
    if (code.uidValidity <= 0 || sourceUid == null || destUid == null || sourceUid != uid) {
      throw ImapMailException('Invalid IMAP COPYUID mapping');
    }
    return destUid;
  }

  /// move_uid::message_id: fetch the Message-ID header (peek, so the
  /// source is not marked read) and normalize it to `<id>` form.
  Future<String> _fetchMessageId(int uid) async {
    final client = _requireClient;
    final FetchImapResult result;
    try {
      result = await client.uidFetchMessages(
        MessageSequence.fromId(uid, isUid: true),
        '(UID BODY.PEEK[HEADER.FIELDS (MESSAGE-ID)])',
      );
    } catch (e) {
      throw ImapMailException(e.toString());
    }
    for (final message in result.messages) {
      if (message.uid != uid) continue;
      final raw = message.getHeaderValue('Message-ID');
      if (raw == null) continue;
      final trimmed = raw.trim();
      final open = trimmed.indexOf('<');
      final close = trimmed.indexOf('>', open + 1);
      if (open >= 0 && close > open) {
        final id = trimmed.substring(open, close + 1);
        imapQuoted(id);
        return id;
      }
      if (trimmed.isNotEmpty) {
        final id = '<$trimmed>';
        imapQuoted(id);
        return id;
      }
    }
    throw ImapMailException(
      'IMAP move requires a Message-ID when COPYUID is unavailable; '
      'sync and retry',
    );
  }

  /// move_uid::find_destination: SEARCH HEADER is a substring match,
  /// so the single hit's full header is verified before its UID is
  /// trusted.
  Future<int?> _findDestination(String mailbox, String header) async {
    final client = _requireClient;
    await _select(mailbox);
    final SearchImapResult result;
    try {
      result = await client.uidSearchMessages(
        searchCriteria: 'HEADER "Message-ID" ${imapQuoted(header)}',
      );
    } catch (e) {
      throw ImapMailException(e.toString());
    }
    final uids = result.matchingSequence?.toList() ?? const <int>[];
    if (uids.isEmpty) return null;
    if (uids.length != 1) {
      throw ImapMailException(
        'IMAP destination identity is ambiguous; sync and retry',
      );
    }
    final uid = uids.single;
    if (uid == 0 || (await _fetchMessageId(uid)) != header) {
      throw ImapMailException(
        'IMAP destination identity does not match; sync and retry',
      );
    }
    return uid;
  }

  @override
  Future<int> moveMessageWithDedup(
    String sourceMailbox,
    int uid,
    String destMailbox,
    String? messageIdHeader,
  ) async {
    if (uid == 0 || sourceMailbox == destMailbox) {
      throw ImapMailException('Invalid IMAP move scope');
    }
    imapQuoted(sourceMailbox);
    imapQuoted(destMailbox);
    var header = messageIdHeader;
    if (header != null && header.trim().isEmpty) header = null;
    if (header != null) imapQuoted(header);
    final client = _requireClient;
    final sequence = MessageSequence.fromId(uid, isUid: true);
    await _select(sourceMailbox);

    // UID MOVE first; only a server refusal (NO/BAD) falls back to
    // COPY + STORE \Deleted + EXPUNGE.
    try {
      final result = await client.uidMove(
        sequence,
        targetMailboxPath: _commandTargetPath(destMailbox),
      );
      final movedUid = _copyUidDestination(result, uid);
      if (movedUid != null) return movedUid;
      final effectiveHeader = header;
      if (effectiveHeader == null) {
        throw ImapMailException(
          'IMAP move returned no destination UID; sync before retrying',
        );
      }
      final found = await _findDestination(destMailbox, effectiveHeader);
      if (found == null) {
        throw ImapMailException(
          'IMAP moved message is not identifiable; sync before retrying',
        );
      }
      return found;
    } on ImapMailException {
      rethrow;
    } catch (e) {
      if (!isImapCommandRefusal(e)) {
        throw ImapMailException('UID MOVE failed: $e');
      }
      // Refused: fall through to the COPY fallback below.
    }

    header ??= await _fetchMessageId(uid);
    final existing = await _findDestination(destMailbox, header);
    await _select(sourceMailbox);
    final int destUid;
    if (existing != null) {
      destUid = existing;
    } else {
      final GenericImapResult copyResult;
      try {
        copyResult = await client.uidCopy(
          sequence,
          targetMailboxPath: _commandTargetPath(destMailbox),
        );
      } catch (e) {
        throw ImapMailException(e.toString());
      }
      final copiedUid = _copyUidDestination(copyResult, uid);
      if (copiedUid != null) {
        destUid = copiedUid;
      } else {
        final found = await _findDestination(destMailbox, header);
        if (found == null) {
          throw ImapMailException(
            'IMAP copy returned no destination UID; source retained for retry',
          );
        }
        destUid = found;
        await _select(sourceMailbox);
      }
    }
    try {
      await client.uidStore(
        sequence,
        ['\\Deleted'],
        action: StoreAction.add,
      );
      await client.expunge();
    } catch (e) {
      throw ImapMailException(e.toString());
    }
    return destUid;
  }

  // --- Remote draft discovery primitives (imap/remote_drafts.rs) ---

  /// EXAMINE the mailbox and return its state.
  Future<Mailbox> examineDraftsMailbox(String mailbox) async {
    final client = _requireClient;
    try {
      var known = _mailboxes[mailbox];
      if (known == null) {
        final boxes = await client.listMailboxes();
        for (final box in boxes) {
          _mailboxes[box.encodedPath] = box;
        }
        known = _mailboxes[mailbox];
      }
      if (known == null) {
        throw ImapMailException('Mailbox not found: $mailbox');
      }
      return await client.examineMailbox(known);
    } catch (e) {
      if (e is ImapMailException) rethrow;
      throw ImapMailException(e.toString());
    }
  }

  /// FETCH headers for a sequence range as
  /// (sequence, uid, isDeleted, message) rows.
  Future<List<(int, int, bool, MimeMessage)>> fetchDraftHeaders(
    String mailbox,
    int start,
    int end,
  ) async {
    final client = _requireClient;
    await _select(mailbox);
    final FetchImapResult result;
    try {
      result = await client.fetchMessages(
        MessageSequence.fromRange(start, end),
        '(UID FLAGS BODY.PEEK[HEADER])',
      );
    } catch (e) {
      throw ImapMailException('FETCH failed: $e');
    }
    final rows = <(int, int, bool, MimeMessage)>[];
    var index = 0;
    for (final message in result.messages) {
      final uid = message.uid;
      if (uid == null) continue;
      final sequence = message.sequenceId ?? (start + index);
      index++;
      final deleted = (message.flags ?? const <String>[])
          .any((flag) => flag.toLowerCase() == '\\deleted');
      rows.add((sequence, uid, deleted, message));
    }
    return rows;
  }

  /// UID FETCH one full message as (isDeleted, message), or null
  /// when the UID is absent.
  Future<(bool, MimeMessage)?> fetchDraftFull(String mailbox, int uid) async {
    final client = _requireClient;
    await _select(mailbox);
    final FetchImapResult result;
    try {
      result = await client.uidFetchMessages(
        MessageSequence.fromId(uid, isUid: true),
        '(UID FLAGS BODY.PEEK[])',
      );
    } catch (e) {
      throw ImapMailException('UID FETCH failed: $e');
    }
    if (result.messages.isEmpty) return null;
    final message = result.messages.first;
    final deleted = (message.flags ?? const <String>[])
        .any((flag) => flag.toLowerCase() == '\\deleted');
    return (deleted, message);
  }

  /// APPEND a draft message text with flags.
  Future<void> appendDraftMessage(
    String mailbox,
    String text,
    List<String> flags,
  ) async {
    final client = _requireClient;
    try {
      await client.appendMessageText(
        text,
        flags: flags,
        targetMailboxPath: _commandTargetPath(mailbox),
      );
    } catch (e) {
      throw ImapMailException(e.toString());
    }
  }

  /// UID SEARCH for the X-Pebble-Draft-Id marker header.
  Future<List<int>> uidSearchDraftMarker(String mailbox, String marker) async {
    final client = _requireClient;
    await _select(mailbox);
    final SearchImapResult search;
    try {
      search = await client.uidSearchMessages(
        searchCriteria: 'HEADER X-Pebble-Draft-Id $marker',
      );
    } catch (e) {
      throw ImapMailException('UID SEARCH failed: $e');
    }
    return search.matchingSequence?.toList() ?? const [];
  }
}
