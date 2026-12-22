import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'compose.dart';
import 'folder_roles.dart';
import 'models.dart';
import 'raw_message.dart';
import 'sync_common.dart';
import 'thread.dart';

/// Microsoft Graph (Outlook) provider, ported from
/// pebble-mail/src/provider/outlook.rs — the sync-facing surface
/// (folders, delta pages, attachments) plus the simple write-backs
/// (move/trash/restore/delete, read/flag status). Draft and category
/// operations live with the session layer (P3).
class OutlookException implements Exception {
  OutlookException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The stored delta cursor was rejected by Graph (HTTP 410, or a 4xx
/// whose body mentions syncStateNotFound). Callers recover by
/// restarting the folder's delta from scratch.
class SyncCursorExpiredException implements Exception {
  SyncCursorExpiredException(this.message);
  final String message;
  @override
  String toString() => message;
}

const graphApiBase = 'https://graph.microsoft.com/v1.0/me';

/// Upper bound for one Graph request; see gmailRequestTimeout for why
/// an unbounded request can stall a sync pass for good.
const outlookRequestTimeout = Duration(seconds: 60);
const graphMessageSelect =
    'id,subject,bodyPreview,body,from,toRecipients,ccRecipients,isRead,'
    'flag,isDraft,receivedDateTime,internetMessageId,conversationId,'
    'hasAttachments,categories';
const maxGraphContinuationPages = 1000;

int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// Only continuation URLs Graph itself could have issued are trusted:
/// https on graph.microsoft.com, default port, no credentials, under
/// /v1.0/me/. Anything else is refused before it is fetched with the
/// account's bearer token.
String validateGraphContinuationUrl(String url) {
  final Uri parsed;
  try {
    parsed = Uri.parse(url);
  } catch (e) {
    throw OutlookException(
      'Refusing untrusted Graph continuation URL: invalid URL ($e)',
    );
  }
  final trusted =
      parsed.scheme == 'https' &&
      parsed.host.toLowerCase() == 'graph.microsoft.com' &&
      (parsed.port == 443) &&
      parsed.userInfo.isEmpty &&
      parsed.path.startsWith('/v1.0/me/');
  if (!trusted) {
    throw OutlookException('Refusing untrusted Graph continuation URL');
  }
  return url;
}

Exception outlookDeltaResponseError(int status, String body) {
  if (status == 410 ||
      (status >= 400 &&
          status < 500 &&
          body.toLowerCase().contains('syncstatenotfound'))) {
    return SyncCursorExpiredException(
      'Outlook delta cursor was rejected (status $status)',
    );
  }
  return OutlookException('Failed to fetch Outlook delta (status $status): $body');
}

/// Parse an ISO 8601 datetime string (e.g. "2024-01-15T10:30:00Z") to a
/// Unix timestamp. Faithful port of the Rust helper, including its
/// limits: a trailing 'Z' is stripped and no numeric offset is applied.
int? parseGraphDatetime(String s) {
  var t = s.trim();
  while (t.endsWith('Z')) {
    t = t.substring(0, t.length - 1);
  }
  final parts = t.split('T');
  if (parts.length != 2) return null;
  final dateParts = [
    for (final p in parts[0].split('-'))
      if (int.tryParse(p) != null) int.parse(p),
  ];
  if (dateParts.length != 3) return null;
  final timeStr = parts[1].split('.').first;
  final timeParts = [
    for (final p in timeStr.split(':'))
      if (int.tryParse(p) != null) int.parse(p),
  ];
  if (timeParts.length != 3) return null;

  final year = dateParts[0];
  final month = dateParts[1];
  final day = dateParts[2];
  final hour = timeParts[0];
  final min = timeParts[1];
  final sec = timeParts[2];

  final m = month <= 2 ? month + 9 : month - 3;
  final y = month <= 2 ? year - 1 : year;
  final days =
      365 * y + y ~/ 4 - y ~/ 100 + y ~/ 400 + (m * 306 + 5) ~/ 10 + day - 1 - 719468;
  return days * 86400 + hour * 3600 + min * 60 + sec;
}

/// Map Graph API well-known folder names to roles.
String? wellKnownNameToRole(String name) => switch (name.toLowerCase()) {
  'inbox' => 'inbox',
  'sentitems' => 'sent',
  'drafts' => 'drafts',
  'deleteditems' => 'trash',
  'archive' => 'archive',
  'junkemail' => 'spam',
  _ => null,
};

bool shouldHideOutlookFolder(String? displayName, String? wellKnownName) {
  final wellKnown = (wellKnownName ?? '').trim().toLowerCase();
  if (wellKnown == 'outbox' || wellKnown == 'conversationhistory') {
    return true;
  }
  final name = (displayName ?? '').trim().toLowerCase();
  return const {
    'outbox',
    '发件箱',
    'conversation history',
    '对话历史记录',
  }.contains(name);
}

FolderRecord graphFolderToFolder(Map<String, dynamic> gf, String accountId) {
  final wellKnown = gf['wellKnownName'] as String?;
  final displayName = gf['displayName'] as String?;
  final role =
      (wellKnown != null ? wellKnownNameToRole(wellKnown) : null) ??
      (displayName != null ? detectFolderRole(displayName) : null);
  return FolderRecord(
    id: newId(),
    accountId: accountId,
    remoteId: gf['id'] as String,
    name: displayName ?? '',
    folderType: 'folder',
    role: role,
    isSystem: role != null,
    sortOrder: folderRoleSortOrder(role),
  );
}

(String, String) _recipientParts(Object? recipient) {
  if (recipient is Map) {
    final address = recipient['emailAddress'];
    if (address is Map) {
      return (
        address['name'] as String? ?? '',
        address['address'] as String? ?? '',
      );
    }
  }
  return ('', '');
}

EmailAddress _recipientToEmailAddress(Object? recipient) {
  final (name, address) = _recipientParts(recipient);
  return EmailAddress(name: name.isEmpty ? null : name, address: address);
}

List<EmailAddress> _recipientList(Object? value) {
  if (value is! List) return const [];
  return [for (final r in value) _recipientToEmailAddress(r)];
}

/// graph_message_to_message: a complete Graph message JSON object to a
/// stored message. The thread id is the Graph conversationId.
MailMessage graphMessageToMessage(Map<String, dynamic> gm, String accountId) {
  final now = _nowSeconds();
  final (fromName, fromAddress) = _recipientParts(gm['from']);
  final flag = gm['flag'];
  final flagStatus = flag is Map ? flag['flagStatus'] as String? : null;

  var bodyText = '';
  var bodyHtmlRaw = '';
  final body = gm['body'];
  if (body is Map) {
    final content = body['content'] as String? ?? '';
    final contentType = body['contentType'] as String? ?? 'text';
    if (contentType.toLowerCase() == 'html') {
      bodyHtmlRaw = content;
    } else {
      bodyText = content;
    }
  }

  final received = gm['receivedDateTime'] as String?;
  return MailMessage(
    id: newId(),
    accountId: accountId,
    remoteId: gm['id'] as String,
    messageIdHeader: gm['internetMessageId'] as String?,
    threadId: gm['conversationId'] as String?,
    subject: gm['subject'] as String? ?? '',
    snippet: gm['bodyPreview'] as String? ?? '',
    fromAddress: fromAddress,
    fromName: fromName,
    toList: _recipientList(gm['toRecipients']),
    ccList: _recipientList(gm['ccRecipients']),
    bodyText: bodyText,
    bodyHtmlRaw: bodyHtmlRaw,
    hasAttachments: gm['hasAttachments'] as bool? ?? false,
    isRead: gm['isRead'] as bool? ?? false,
    isStarred: flagStatus == 'flagged',
    isDraft: gm['isDraft'] as bool? ?? false,
    date: (received != null ? parseGraphDatetime(received) : null) ?? now,
    isDeleted: false,
    createdAt: now,
    updatedAt: now,
  );
}

bool _hasFieldsOrNull(Object? value, List<String> required) =>
    value == null ||
    (value is Map && required.every((f) => value.containsKey(f)));

bool _completeRecipient(Object? value) {
  if (value == null) return true;
  if (value is! Map) return false;
  if (!value.containsKey('emailAddress')) return false;
  return _hasFieldsOrNull(value['emailAddress'], const ['name', 'address']);
}

/// Delta responses may omit unchanged properties even when they were
/// selected; a message is only convertible without a follow-up fetch
/// when every selected field (except categories, which is not stored)
/// is present, with complete nested body/flag/recipient shapes.
/// Explicit nulls, empty strings/lists and false values count as
/// intentional values.
bool graphMessageHasCompleteFields(Map<String, dynamic> value) {
  const requiredKeys = [
    'id',
    'subject',
    'bodyPreview',
    'body',
    'from',
    'toRecipients',
    'ccRecipients',
    'isRead',
    'flag',
    'isDraft',
    'receivedDateTime',
    'internetMessageId',
    'conversationId',
    'hasAttachments',
  ];
  for (final key in requiredKeys) {
    if (!value.containsKey(key)) return false;
  }
  bool recipientsComplete(Object? v) =>
      v == null || (v is List && v.every(_completeRecipient));
  return _hasFieldsOrNull(value['body'], const ['content', 'contentType']) &&
      _hasFieldsOrNull(value['flag'], const ['flagStatus']) &&
      _completeRecipient(value['from']) &&
      recipientsComplete(value['toRecipients']) &&
      recipientsComplete(value['ccRecipients']);
}

String graphMessageFetchUrl(String remoteId) =>
    '$graphApiBase/messages/${Uri.encodeComponent(remoteId)}'
    '?\$select=$graphMessageSelect';

/// One resolved delta page: converted messages, tombstoned remote ids,
/// and the continuation links from the response.
class OutlookDeltaPage {
  const OutlookDeltaPage({
    required this.messages,
    required this.deletedRemoteIds,
    required this.nextLink,
    required this.deltaLink,
  });

  final List<MailMessage> messages;
  final List<String> deletedRemoteIds;
  final String? nextLink;
  final String? deltaLink;
}

/// resolve_outlook_delta_page: tombstones become deletions, incomplete
/// messages are completed through [fetchMessage] (a message that
/// vanished in between becomes a deletion), complete messages convert
/// directly.
Future<OutlookDeltaPage> resolveOutlookDeltaPage(
  Map<String, dynamic> list,
  String accountId,
  Future<Map<String, dynamic>?> Function(String remoteId) fetchMessage,
) async {
  final messages = <MailMessage>[];
  final deletedRemoteIds = <String>[];
  final values = list['value'] as List? ?? const [];
  for (final raw in values) {
    if (raw is! Map<String, dynamic>) {
      throw OutlookException('Invalid delta message: not a JSON object');
    }
    var value = raw;
    final idRaw = value['id'];
    if (idRaw is! String || idRaw.trim().isEmpty) {
      throw OutlookException('Delta message did not include an ID');
    }
    final remoteId = idRaw;
    final removed = value['@removed'];
    if (removed != null) {
      if (removed is! Map) {
        throw OutlookException('Invalid delta tombstone');
      }
      deletedRemoteIds.add(remoteId);
      continue;
    }
    if (!graphMessageHasCompleteFields(value)) {
      final complete = await fetchMessage(remoteId);
      if (complete == null) {
        deletedRemoteIds.add(remoteId);
        continue;
      }
      if (complete['id'] != remoteId ||
          complete['@removed'] != null ||
          !graphMessageHasCompleteFields(complete)) {
        throw OutlookException(
          'Incomplete or mismatched Graph message response for $remoteId',
        );
      }
      value = complete;
    }
    messages.add(graphMessageToMessage(value, accountId));
  }
  return OutlookDeltaPage(
    messages: messages,
    deletedRemoteIds: deletedRemoteIds,
    nextLink: list['@odata.nextLink'] as String?,
    deltaLink: list['@odata.deltaLink'] as String?,
  );
}

/// Strict standard-alphabet base64 decode (the Rust helper rejects
/// non-multiple-of-4 lengths, misplaced padding and non-canonical
/// trailing bits rather than guessing).
Uint8List base64StandardDecodeOutlook(String input) {
  int? sextet(int byte) {
    if (byte >= 0x41 && byte <= 0x5a) return byte - 0x41; // A-Z
    if (byte >= 0x61 && byte <= 0x7a) return byte - 0x61 + 26; // a-z
    if (byte >= 0x30 && byte <= 0x39) return byte - 0x30 + 52; // 0-9
    if (byte == 0x2b) return 62; // +
    if (byte == 0x2f) return 63; // /
    return null;
  }

  if (input.isEmpty) return Uint8List(0);
  final bytes = input.codeUnits;
  if (bytes.length % 4 != 0) {
    throw OutlookException(
      'Invalid Outlook attachment base64 content: length is not a multiple of four',
    );
  }
  var padding = 0;
  for (var i = bytes.length - 1; i >= 0 && bytes[i] == 0x3d; i--) {
    padding++;
  }
  if (padding > 2 || bytes.sublist(0, bytes.length - padding).contains(0x3d)) {
    throw OutlookException(
      'Invalid Outlook attachment base64 content: invalid padding',
    );
  }
  final out = <int>[];
  final chunkCount = bytes.length ~/ 4;
  for (var ci = 0; ci < chunkCount; ci++) {
    final isLast = ci == chunkCount - 1;
    final chunkPadding = isLast ? padding : 0;
    final chunk = bytes.sublist(ci * 4, ci * 4 + 4);
    final a = sextet(chunk[0]);
    final b = sextet(chunk[1]);
    final c = chunkPadding == 2 ? 0 : sextet(chunk[2]);
    final d = chunkPadding >= 1 ? 0 : sextet(chunk[3]);
    if (a == null || b == null || c == null || d == null) {
      throw OutlookException(
        'Invalid Outlook attachment base64 content: non-standard alphabet character',
      );
    }
    if ((chunkPadding == 2 && (b & 0x0f) != 0) ||
        (chunkPadding == 1 && (c & 0x03) != 0)) {
      throw OutlookException(
        'Invalid Outlook attachment base64 content: non-canonical trailing bits',
      );
    }
    final n = (a << 18) | (b << 12) | (c << 6) | d;
    out.add((n >> 16) & 0xff);
    if (chunkPadding < 2) out.add((n >> 8) & 0xff);
    if (chunkPadding == 0) out.add(n & 0xff);
  }
  return Uint8List.fromList(out);
}

bool _isGraphFileAttachment(Map<String, dynamic> item) {
  final type = item['@odata.type'] as String?;
  return type != null &&
      type.toLowerCase() == '#microsoft.graph.fileattachment';
}

/// graph_attachment_items_to_data: only fileAttachment items carry
/// inline content bytes; other attachment kinds are skipped.
List<AttachmentData> graphAttachmentItemsToData(
  List<Map<String, dynamic>> items,
) {
  final out = <AttachmentData>[];
  for (final item in items) {
    if (!_isGraphFileAttachment(item)) continue;
    final b64 = item['contentBytes'] as String?;
    if (b64 == null) {
      throw OutlookException(
        'Outlook file attachment ${item['id']} did not include contentBytes',
      );
    }
    final data = base64StandardDecodeOutlook(b64);
    final declared = item['size'] as int?;
    var size = declared ?? data.length;
    if (size < 0) size = 0;
    out.add(
      AttachmentData(
        meta: AttachmentMeta(
          filename: item['name'] as String? ?? 'attachment',
          mimeType:
              item['contentType'] as String? ?? 'application/octet-stream',
          size: size,
          contentId: item['contentId'] as String?,
          isInline: item['isInline'] as bool? ?? false,
        ),
        data: data,
      ),
    );
  }
  return out;
}

class OutlookProvider {
  OutlookProvider(
    String accessToken,
    this.accountId, {
    http.Client? client,
    Duration? requestTimeout,
  }) : _accessToken = accessToken,
       _client = client ?? http.Client(),
       _requestTimeout = requestTimeout ?? outlookRequestTimeout;

  final http.Client _client;
  final Duration _requestTimeout;
  final String accountId;
  String _accessToken;

  void setAccessToken(String token) => _accessToken = token;
  String get token => _accessToken;

  Map<String, String> get _headers => {
    'Authorization': 'Bearer $_accessToken',
  };

  Future<http.Response> get(String url) async {
    try {
      return await _client
          .get(Uri.parse(url), headers: _headers)
          .timeout(_requestTimeout);
    } catch (e) {
      throw OutlookException('Graph API GET failed: $e');
    }
  }

  Future<http.Response> postJson(String url, Object body) async {
    try {
      return await _client
          .post(
            Uri.parse(url),
            headers: {..._headers, 'Content-Type': 'application/json'},
            body: jsonEncode(body),
          )
          .timeout(_requestTimeout);
    } catch (e) {
      throw OutlookException('Graph API POST failed: $e');
    }
  }

  Future<http.Response> patchJson(String url, Object body) async {
    try {
      return await _client
          .patch(
            Uri.parse(url),
            headers: {..._headers, 'Content-Type': 'application/json'},
            body: jsonEncode(body),
          )
          .timeout(_requestTimeout);
    } catch (e) {
      throw OutlookException('Graph API PATCH failed: $e');
    }
  }

  Future<http.Response> delete(String url) async {
    try {
      return await _client
          .delete(Uri.parse(url), headers: _headers)
          .timeout(_requestTimeout);
    } catch (e) {
      throw OutlookException('Graph API DELETE failed: $e');
    }
  }

  static bool _isSuccess(http.Response resp) =>
      resp.statusCode >= 200 && resp.statusCode < 300;

  Future<List<FolderRecord>> listFolders() async {
    final resp = await get('$graphApiBase/mailFolders?\$top=100');
    if (!_isSuccess(resp)) {
      throw OutlookException(
        'Failed to list folders (status ${resp.statusCode}): ${resp.body}',
      );
    }
    final Map<String, dynamic> list;
    try {
      list = jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (e) {
      throw OutlookException('Failed to parse folder list: $e');
    }
    final folders = <FolderRecord>[];
    for (final raw in (list['value'] as List? ?? const [])) {
      if (raw is! Map<String, dynamic>) continue;
      if (shouldHideOutlookFolder(
        raw['displayName'] as String?,
        raw['wellKnownName'] as String?,
      )) {
        continue;
      }
      folders.add(graphFolderToFolder(raw, accountId));
    }
    return folders;
  }

  Future<OutlookDeltaPage> fetchDeltaPage(
    String folderId,
    String? cursor,
  ) async {
    final url = (cursor != null && cursor.isNotEmpty)
        ? validateGraphContinuationUrl(cursor)
        : '$graphApiBase/mailFolders/$folderId/messages/delta'
              '?\$top=50&\$select=$graphMessageSelect';
    final resp = await get(url);
    if (!_isSuccess(resp)) {
      throw outlookDeltaResponseError(resp.statusCode, resp.body);
    }
    final Map<String, dynamic> list;
    try {
      list = jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (e) {
      throw OutlookException('Failed to parse delta response: $e');
    }
    for (final continuation in [
      list['@odata.nextLink'] as String?,
      list['@odata.deltaLink'] as String?,
    ]) {
      if (continuation != null) validateGraphContinuationUrl(continuation);
    }
    return resolveOutlookDeltaPage(list, accountId, fetchGraphMessage);
  }

  /// A single complete message, or null when it no longer exists.
  Future<Map<String, dynamic>?> fetchGraphMessage(String remoteId) async {
    final resp = await get(graphMessageFetchUrl(remoteId));
    if (resp.statusCode == 404) return null;
    if (!_isSuccess(resp)) {
      throw OutlookException(
        'Failed to fetch Outlook message (status ${resp.statusCode}): ${resp.body}',
      );
    }
    try {
      return jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (e) {
      throw OutlookException('Failed to parse Outlook message: $e');
    }
  }

  /// All file attachments of a message, following attachment paging.
  Future<List<AttachmentData>> listMessageAttachments(String remoteId) async {
    final items = await _collectAttachmentPages(
      '$graphApiBase/messages/$remoteId/attachments',
    );
    return graphAttachmentItemsToData(items);
  }

  Future<List<Map<String, dynamic>>> _collectAttachmentPages(
    String initialUrl,
  ) async {
    var url = initialUrl;
    final items = <Map<String, dynamic>>[];
    final visited = <String>{};
    var pageCount = 0;
    while (true) {
      if (pageCount == maxGraphContinuationPages) {
        throw OutlookException('Graph attachment pagination exceeded page limit');
      }
      pageCount++;
      if (!visited.add(url)) {
        throw OutlookException(
          'Graph attachment pagination returned a repeated nextLink',
        );
      }
      final resp = await get(url);
      if (!_isSuccess(resp)) {
        throw OutlookException(
          'Failed to fetch attachments (status ${resp.statusCode}): ${resp.body}',
        );
      }
      final Map<String, dynamic> page;
      try {
        page = jsonDecode(resp.body) as Map<String, dynamic>;
      } catch (e) {
        throw OutlookException('Failed to parse attachment list: $e');
      }
      for (final raw in (page['value'] as List? ?? const [])) {
        if (raw is Map<String, dynamic>) items.add(raw);
      }
      final nextLink = page['@odata.nextLink'] as String?;
      if (nextLink == null) return items;
      try {
        validateGraphContinuationUrl(nextLink);
      } catch (_) {
        throw OutlookException('Refusing untrusted Graph attachment nextLink');
      }
      url = nextLink;
    }
  }

  // --- Write-backs (Graph assigns a new message id on every move) ---

  Future<String> moveMessage(String remoteId, String toFolderId) async {
    final resp = await postJson('$graphApiBase/messages/$remoteId/move', {
      'destinationId': toFolderId,
    });
    if (!_isSuccess(resp)) {
      throw OutlookException(
        'Failed to move message (status ${resp.statusCode}): ${resp.body}',
      );
    }
    final Map<String, dynamic> moved;
    try {
      moved = jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (e) {
      throw OutlookException('Failed to parse move response: $e');
    }
    final newId = moved['id'] as String?;
    if (newId == null) {
      throw OutlookException('Move response missing id field');
    }
    return newId;
  }

  Future<String> trashMessage(String remoteId) =>
      moveMessage(remoteId, 'deleteditems');

  Future<String> restoreMessage(String remoteId) =>
      moveMessage(remoteId, 'inbox');

  Future<void> deleteMessagePermanently(String remoteId) async {
    final resp = await delete('$graphApiBase/messages/$remoteId');
    if (!_isSuccess(resp)) {
      throw OutlookException(
        'Failed to permanently delete message (status ${resp.statusCode}): ${resp.body}',
      );
    }
  }

  Future<void> updateReadStatus(String remoteId, bool isRead) async {
    final resp = await patchJson('$graphApiBase/messages/$remoteId', {
      'isRead': isRead,
    });
    if (!_isSuccess(resp)) {
      throw OutlookException(
        'Failed to update read status (status ${resp.statusCode}): ${resp.body}',
      );
    }
  }

  /// graph_file_attachment_from_path: read a file into a Graph
  /// fileAttachment payload. Read failures are internal errors.
  Map<String, dynamic> _graphFileAttachment(String pathStr) {
    final base = pathStr.split(RegExp(r'[/\\]')).last;
    final filename = base.isEmpty ? 'attachment' : base;
    final List<int> data;
    try {
      data = File(pathStr).readAsBytesSync();
    } catch (e) {
      throw OutlookException('Failed to read attachment $pathStr: $e');
    }
    return {
      '@odata.type': '#microsoft.graph.fileAttachment',
      'name': filename,
      'contentType': guessMimeType(filename),
      'contentBytes': base64Encode(data),
    };
  }

  Map<String, dynamic> _graphRecipient(EmailAddress addr) => {
    'emailAddress': {
      if (addr.name != null) 'name': addr.name,
      'address': addr.address,
    },
  };

  /// send_message (MailTransport): POST /sendMail. Attachments are
  /// read eagerly; an unreadable attachment is an internal error
  /// (unlike Gmail's skip). Failures are SendNetworkError, matching
  /// the Rust provider's PebbleError::Network mapping.
  Future<void> sendMessage(OutgoingMessage message) async {
    final attachments = [
      for (final pathStr in message.attachmentPaths)
        _graphFileAttachment(pathStr),
    ];
    final body = {
      'message': {
        // Exchange controls the name; only the verified mailbox
        // address is submitted for the sender.
        'from': _graphRecipient(
          EmailAddress(address: message.from.address),
        ),
        'subject': message.subject,
        'body': {
          'contentType': message.bodyHtml != null ? 'HTML' : 'Text',
          'content': message.bodyHtml ?? message.bodyText,
        },
        'toRecipients': [for (final a in message.to) _graphRecipient(a)],
        'ccRecipients': [for (final a in message.cc) _graphRecipient(a)],
        'bccRecipients': [for (final a in message.bcc) _graphRecipient(a)],
        'attachments': attachments,
      },
    };
    final http.Response resp;
    try {
      resp = await postJson('$graphApiBase/sendMail', body);
    } on OutlookException catch (e) {
      throw SendNetworkError(e.message);
    }
    if (!_isSuccess(resp)) {
      throw SendNetworkError(
        'Failed to send message via Outlook (status ${resp.statusCode}): ${resp.body}',
      );
    }
  }

  Map<String, dynamic> _graphDraftBody(DraftMessage draft) => {
    'subject': draft.subject,
    'body': {
      'contentType': draft.bodyHtml != null ? 'HTML' : 'Text',
      'content': draft.bodyHtml ?? draft.bodyText,
    },
    'toRecipients': [for (final a in draft.to) _graphRecipient(a)],
    'ccRecipients': [for (final a in draft.cc) _graphRecipient(a)],
    'bccRecipients': [for (final a in draft.bcc) _graphRecipient(a)],
    'isDraft': true,
  };

  /// save_draft (DraftProvider): POST /messages creates the draft,
  /// then its attachments are uploaded; an attachment failure
  /// deletes the newly created draft and rethrows.
  Future<String> saveDraft(DraftMessage draft) async {
    final attachments = [
      for (final pathStr in draft.attachmentPaths)
        _graphFileAttachment(pathStr),
    ];
    final resp = await postJson('$graphApiBase/messages', _graphDraftBody(draft));
    if (!_isSuccess(resp)) {
      throw OutlookException(
        'Failed to save draft (status ${resp.statusCode}): ${resp.body}',
      );
    }
    final String draftId;
    try {
      final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
      draftId = decoded['id'] as String;
    } catch (e) {
      throw OutlookException('Failed to parse draft response: $e');
    }
    if (attachments.isNotEmpty) {
      try {
        await _replaceDraftAttachments(draftId, attachments, false);
      } catch (attachmentError) {
        // finish_created_draft_attachments: delete the new draft;
        // if the cleanup also fails, report both errors.
        try {
          final cleanup = await delete('$graphApiBase/messages/$draftId');
          if (!_isSuccess(cleanup)) {
            throw OutlookException(
              'Failed to delete newly created draft (status ${cleanup.statusCode}): ${cleanup.body}',
            );
          }
        } catch (cleanupError) {
          throw OutlookException(
            '$attachmentError; additionally failed to delete newly created draft $draftId: $cleanupError',
          );
        }
        rethrow;
      }
    }
    return draftId;
  }

  /// update_draft: PATCH the draft, then replace its attachment set
  /// (new uploads land before any old attachment is deleted).
  Future<void> updateDraft(String draftId, DraftMessage draft) async {
    final attachments = [
      for (final pathStr in draft.attachmentPaths)
        _graphFileAttachment(pathStr),
    ];
    final resp = await patchJson(
      '$graphApiBase/messages/$draftId',
      _graphDraftBody(draft),
    );
    if (!_isSuccess(resp)) {
      throw OutlookException(
        'Failed to update draft (status ${resp.statusCode}): ${resp.body}',
      );
    }
    await _replaceDraftAttachments(draftId, attachments, true);
  }

  /// delete_draft: DELETE the message; already-gone is success.
  Future<void> deleteDraft(String draftId) async {
    final resp = await delete('$graphApiBase/messages/$draftId');
    if (_isSuccess(resp) || resp.statusCode == 404) return;
    throw OutlookException(
      'Failed to delete draft (status ${resp.statusCode}): ${resp.body}',
    );
  }

  /// collect_graph_attachment_pages: page through a message's
  /// attachments with the continuation-URL trust checks, the page
  /// cap and repeated-link detection.
  Future<List<Map<String, dynamic>>> _listGraphAttachmentItems(
    String remoteId,
  ) async {
    var url = '$graphApiBase/messages/$remoteId/attachments';
    final items = <Map<String, dynamic>>[];
    final visited = <String>{};
    var pageCount = 0;
    while (true) {
      if (pageCount == maxGraphContinuationPages) {
        throw OutlookException('Graph attachment pagination exceeded page limit');
      }
      pageCount += 1;
      if (!visited.add(url)) {
        throw OutlookException(
          'Graph attachment pagination returned a repeated nextLink',
        );
      }
      final resp = await get(url);
      if (!_isSuccess(resp)) {
        throw OutlookException(
          'Failed to list attachments (status ${resp.statusCode}): ${resp.body}',
        );
      }
      final Map<String, dynamic> page;
      try {
        page = jsonDecode(resp.body) as Map<String, dynamic>;
      } catch (e) {
        throw OutlookException('Failed to parse attachment list: $e');
      }
      final value = page['value'] as List? ?? const [];
      for (final raw in value) {
        if (raw is Map<String, dynamic>) items.add(raw);
      }
      final nextLink = page['@odata.nextLink'] as String?;
      if (nextLink == null) return items;
      try {
        validateGraphContinuationUrl(nextLink);
      } catch (_) {
        throw OutlookException('Refusing untrusted Graph attachment nextLink');
      }
      url = nextLink;
    }
  }

  static bool _isGraphFileAttachment(Map<String, dynamic> item) {
    final type = item['@odata.type'];
    return type is String &&
        type.toLowerCase() == '#microsoft.graph.fileattachment';
  }

  Future<String> _uploadDraftAttachment(
    String draftId,
    Map<String, dynamic> attachment,
  ) async {
    final resp = await postJson(
      '$graphApiBase/messages/$draftId/attachments',
      attachment,
    );
    if (!_isSuccess(resp)) {
      throw OutlookException(
        'Failed to add draft attachment (status ${resp.statusCode}): ${resp.body}',
      );
    }
    final String id;
    try {
      final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
      id = decoded['id'] as String;
    } catch (e) {
      throw OutlookException('Failed to parse uploaded draft attachment: $e');
    }
    if (id.trim().isEmpty) {
      throw OutlookException(
        'Uploaded draft attachment response did not include an ID',
      );
    }
    return id;
  }

  Future<void> _deleteDraftAttachment(String draftId, String attachmentId) async {
    final resp = await delete(
      '$graphApiBase/messages/$draftId/attachments/$attachmentId',
    );
    if (!_isSuccess(resp)) {
      throw OutlookException(
        'Failed to delete draft attachment (status ${resp.statusCode}): ${resp.body}',
      );
    }
  }

  /// replace_draft_attachment_set: upload every new attachment
  /// first; an upload failure rolls the new ones back (newest
  /// first) and leaves the old set untouched. Only once all uploads
  /// land are the old attachments deleted, in order.
  Future<void> _replaceDraftAttachmentSet(
    String draftId,
    List<Map<String, dynamic>> newAttachments,
    List<String> oldAttachmentIds,
  ) async {
    final uploadedIds = <String>[];
    for (final attachment in newAttachments) {
      try {
        uploadedIds.add(await _uploadDraftAttachment(draftId, attachment));
      } catch (uploadError) {
        final rollbackFailures = <String>[];
        for (final id in uploadedIds.reversed) {
          try {
            await _deleteDraftAttachment(draftId, id);
          } catch (e) {
            rollbackFailures.add('$id: $e');
          }
        }
        if (rollbackFailures.isEmpty) rethrow;
        throw OutlookException(
          '$uploadError; additionally failed to roll back uploaded draft attachments: ${rollbackFailures.join(', ')}',
        );
      }
    }
    for (final id in oldAttachmentIds) {
      await _deleteDraftAttachment(draftId, id);
    }
  }

  /// replace_draft_attachments: the old set is only listed (and
  /// later deleted) when [removeExisting] is set.
  Future<void> _replaceDraftAttachments(
    String draftId,
    List<Map<String, dynamic>> newAttachments,
    bool removeExisting,
  ) async {
    final oldIds = removeExisting
        ? [
            for (final item in await _listGraphAttachmentItems(draftId))
              if (_isGraphFileAttachment(item)) item['id'] as String,
          ]
        : const <String>[];
    await _replaceDraftAttachmentSet(draftId, newAttachments, oldIds);
  }

  Future<void> updateFlagStatus(String remoteId, bool isStarred) async {
    final resp = await patchJson('$graphApiBase/messages/$remoteId', {
      'flag': {'flagStatus': isStarred ? 'flagged' : 'notFlagged'},
    });
    if (!_isSuccess(resp)) {
      throw OutlookException(
        'Failed to update flag status (status ${resp.statusCode}): ${resp.body}',
      );
    }
  }
}
