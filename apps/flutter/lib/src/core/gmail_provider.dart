import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'compose.dart';
import 'mime_parser.dart' show decodeMailSubject;
import 'models.dart';
import 'raw_message.dart';
import 'sync_common.dart';
import 'thread.dart';

/// Gmail REST provider, ported from pebble-mail/src/provider/gmail.rs
/// (sync-facing surface: profile, labels, message list/fetch, trash and
/// label modification; compose/send helpers live with the session layer).
///
/// Every request is paced through a process-wide pacer: Gmail meters a
/// per-user quota of 6000 units/minute and one messages.get costs ~30, so
/// calls are spaced 400 ms apart by default (≈4500 units/minute).
/// Override with PEBBLE_GMAIL_REQUEST_INTERVAL_MS; 0 disables pacing.
const gmailApiBase = 'https://www.googleapis.com/gmail/v1/users/me';

/// Upper bound for one HTTP request. Without it a pooled connection that
/// went silent after a network or proxy switch hangs the whole sync pass
/// forever, and the worker never reaches its next poll or recovery trigger.
const gmailRequestTimeout = Duration(seconds: 60);

class GmailException implements Exception {
  GmailException(this.message, {this.statusCode, this.transport = false});
  final String message;
  final int? statusCode;
  final bool transport;
  @override
  String toString() => message;
}

class GmailMessageRef {
  const GmailMessageRef({required this.id, this.threadId});
  final String id;
  final String? threadId;
}

class GmailFetchedMessage {
  const GmailFetchedMessage({
    required this.message,
    required this.visibleLabelIds,
    required this.attachments,
  });

  final MailMessage message;
  final List<String> visibleLabelIds;
  final List<AttachmentData> attachments;
}

/// Hands out request slots so consecutive Gmail calls are at least
/// [minInterval] apart; the first request goes immediately.
class GmailRequestPacer {
  GmailRequestPacer(this.minInterval)
    : _nextSlot = DateTime.now().subtract(minInterval);

  final Duration minInterval;
  DateTime _nextSlot;
  Future<void> _tail = Future<void>.value();

  Future<void> pace() {
    final completer = Completer<void>();
    _tail = _tail.then((_) async {
      final now = DateTime.now();
      var wait = _nextSlot.difference(now);
      if (wait.isNegative) wait = Duration.zero;
      _nextSlot = now.add(wait).add(minInterval);
      if (wait > Duration.zero) {
        await Future<void>.delayed(wait);
      }
      completer.complete();
    });
    return completer.future;
  }
}

Duration gmailRequestMinInterval() {
  final raw = Platform.environment['PEBBLE_GMAIL_REQUEST_INTERVAL_MS'];
  if (raw != null) {
    final parsed = int.tryParse(raw.trim());
    if (parsed != null) return Duration(milliseconds: parsed);
  }
  return const Duration(milliseconds: 400);
}

final _pacer = GmailRequestPacer(gmailRequestMinInterval());

Future<void> paceGmailRequest() => _pacer.pace();

const _hiddenGmailLabels = {
  'CHAT',
  'IMPORTANT',
  'STARRED',
  'UNREAD',
  'CATEGORY_FORUMS',
  'CATEGORY_UPDATES',
  'CATEGORY_PERSONAL',
  'CATEGORY_PROMOTIONS',
  'CATEGORY_SOCIAL',
};

bool isHiddenGmailLabel(String id) => _hiddenGmailLabels.contains(id);

List<String> visibleLabelIds(List<String> labelIds) =>
    labelIds.where((id) => !isHiddenGmailLabel(id)).toList();

/// folder_sort_order from pebble-mail/src/imap.rs.
int folderSortOrder(String? role) => switch (role) {
  'inbox' => 0,
  'drafts' => 1,
  'sent' => 2,
  'archive' => 3,
  'spam' => 4,
  'trash' => 5,
  _ => 100,
};

String _collapseWhitespace(String body) {
  final out = StringBuffer();
  var inSpace = false;
  for (final rune in body.runes) {
    final ch = String.fromCharCode(rune);
    if (ch.trim().isEmpty && ch != '') {
      if (!inSpace) {
        out.write(' ');
        inSpace = true;
      }
    } else {
      out.write(ch);
      inSpace = false;
    }
  }
  return out.toString().trim();
}

String? gmailErrorSummary(String body) {
  Object? value;
  try {
    value = jsonDecode(body);
  } catch (_) {
    return null;
  }
  if (value is! Map) return null;
  final error = value['error'];
  if (error is! Map) return null;
  final message = error['message'] as String?;
  String? reason;
  final details = error['details'];
  if (details is List) {
    for (final detail in details) {
      if (detail is Map && detail['reason'] is String) {
        reason = detail['reason'] as String;
        break;
      }
    }
  }
  if (message == null && reason == null) return null;
  var summary = message ?? '';
  if (reason != null && !summary.contains(reason)) {
    if (summary.isNotEmpty) summary += ' | ';
    summary += 'reason: $reason';
  }
  return summary;
}

const gmailErrorBodyLimit = 400;

String gmailErrorMessage(String what, int status, String body) {
  final trimmed = body.trim();
  if (trimmed.isEmpty) {
    return 'Gmail API $what failed (status $status)';
  }
  final summary = gmailErrorSummary(trimmed);
  if (summary != null) {
    return 'Gmail API $what failed (status $status): $summary';
  }
  final collapsed = _collapseWhitespace(trimmed);
  final runes = collapsed.runes.toList();
  var detail = String.fromCharCodes(runes.take(gmailErrorBodyLimit));
  if (runes.length > gmailErrorBodyLimit) detail += '...';
  return 'Gmail API $what failed (status $status): $detail';
}

/// (name, address) from a "Display Name <email>" or bare address header.
(String, String) parseEmailHeader(String raw) {
  final start = raw.lastIndexOf('<');
  if (start >= 0) {
    final end = raw.lastIndexOf('>');
    if (end > start) {
      final name = raw
          .substring(0, start)
          .trim()
          .replaceAll(RegExp(r'^"+|"+$'), '');
      final addr = raw.substring(start + 1, end).trim();
      return (name, addr);
    }
  }
  return ('', raw.trim());
}

List<EmailAddress> parseAddressList(String raw) {
  if (raw.isEmpty) return const [];
  return [
    for (final part in raw.split(','))
      () {
        final (name, address) = parseEmailHeader(part.trim());
        return EmailAddress(name: name.isEmpty ? null : name, address: address);
      }(),
  ];
}

/// Base64url decoding without padding (RFC 4648 section 5); mirrors the
/// hand-rolled Rust decoder, including mapping invalid characters to 0.
Uint8List base64urlDecode(String input) {
  final values = <int>[];
  for (final b in input.codeUnits) {
    if (b == 0x20 || b == 0x09 || b == 0x0a || b == 0x0d) continue;
    if (b >= 0x41 && b <= 0x5a) {
      values.add(b - 0x41);
    } else if (b >= 0x61 && b <= 0x7a) {
      values.add(b - 0x61 + 26);
    } else if (b >= 0x30 && b <= 0x39) {
      values.add(b - 0x30 + 52);
    } else if (b == 0x2d) {
      values.add(62);
    } else if (b == 0x5f) {
      values.add(63);
    } else {
      values.add(0);
    }
  }
  final out = <int>[];
  for (var i = 0; i < values.length; i += 4) {
    final chunk = values.sublist(i, i + 4 > values.length ? values.length : i + 4);
    if (chunk.length >= 2) {
      final b0 = (chunk[0] << 18) |
          (chunk[1] << 12) |
          ((chunk.length >= 3 ? chunk[2] : 0) << 6) |
          (chunk.length >= 4 ? chunk[3] : 0);
      out.add((b0 >> 16) & 0xff);
      if (chunk.length >= 3) out.add((b0 >> 8) & 0xff);
      if (chunk.length >= 4) out.add(b0 & 0xff);
    }
  }
  return Uint8List.fromList(out);
}

class _GmailPayload {
  _GmailPayload.fromJson(Map<String, dynamic> json)
    : headers = [
        for (final h in (json['headers'] as List? ?? const []))
          if (h is Map<String, dynamic>) (h['name'] as String? ?? '', h['value'] as String? ?? ''),
      ],
      mimeType = json['mimeType'] as String?,
      bodySize = (json['body'] as Map<String, dynamic>?)?['size'] as int?,
      bodyData = (json['body'] as Map<String, dynamic>?)?['data'] as String?,
      bodyAttachmentId =
          (json['body'] as Map<String, dynamic>?)?['attachmentId'] as String?,
      parts = [
        for (final p in (json['parts'] as List? ?? const []))
          if (p is Map<String, dynamic>) _GmailPayload.fromJson(p),
      ],
      filename = json['filename'] as String?;

  final List<(String, String)> headers;
  final String? mimeType;
  final int? bodySize;
  final String? bodyData;
  final String? bodyAttachmentId;
  final List<_GmailPayload> parts;
  final String? filename;

  String? header(String name) {
    final lower = name.toLowerCase();
    for (final (n, v) in headers) {
      if (n.toLowerCase() == lower) return v;
    }
    return null;
  }
}

(String, String) _extractBodyParts(_GmailPayload payload) {
  var text = '';
  var html = '';
  void recurse(_GmailPayload part) {
    final mime = part.mimeType ?? '';
    final data = part.bodyData;
    if (data != null && data.isNotEmpty) {
      final decoded = base64urlDecode(data);
      final s = utf8.decode(decoded, allowMalformed: true);
      // Rust uses String::from_utf8 and skips the part on failure; a
      // malformed decode here only differs for invalid UTF-8 payloads.
      if (mime == 'text/plain' && text.isEmpty) {
        text = s;
      } else if (mime == 'text/html' && html.isEmpty) {
        html = s;
      }
    }
    for (final sub in part.parts) {
      recurse(sub);
    }
  }

  recurse(payload);
  return (text, html);
}

String? _payloadContentId(_GmailPayload payload) {
  final value = payload.header('Content-ID');
  if (value == null) return null;
  return value.replaceAll(RegExp(r'^[<>]+|[<>]+$'), '');
}

bool _payloadIsInline(_GmailPayload payload) {
  if (_payloadContentId(payload) != null) return true;
  final disposition = payload.header('Content-Disposition');
  return disposition?.toLowerCase().contains('inline') ?? false;
}

bool _isAttachmentPart(_GmailPayload payload) {
  final filename = (payload.filename ?? '').trim();
  if (filename.isNotEmpty) return true;
  final disposition = payload.header('Content-Disposition');
  return (disposition?.toLowerCase().contains('attachment') ?? false) ||
      _payloadContentId(payload) != null;
}

class _AttachmentDescriptor {
  const _AttachmentDescriptor({
    required this.filename,
    required this.mimeType,
    required this.size,
    required this.contentId,
    required this.isInline,
    required this.data,
    required this.attachmentId,
  });

  final String filename;
  final String mimeType;
  final int size;
  final String? contentId;
  final bool isInline;
  final Uint8List? data;
  final String? attachmentId;
}

List<_AttachmentDescriptor> _collectAttachmentDescriptors(_GmailPayload payload) {
  final out = <_AttachmentDescriptor>[];
  void recurse(_GmailPayload part) {
    if (_isAttachmentPart(part)) {
      final inlineData = part.bodyData != null
          ? base64urlDecode(part.bodyData!)
          : null;
      out.add(
        _AttachmentDescriptor(
          filename: () {
            final name = part.filename;
            return (name != null && name.trim().isNotEmpty)
                ? name
                : 'unnamed_attachment';
          }(),
          mimeType: part.mimeType ?? 'application/octet-stream',
          size: part.bodySize ?? inlineData?.length ?? 0,
          contentId: _payloadContentId(part),
          isInline: _payloadIsInline(part),
          data: inlineData,
          attachmentId: part.bodyAttachmentId,
        ),
      );
    }
    for (final sub in part.parts) {
      recurse(sub);
    }
  }

  recurse(payload);
  return out;
}

class GmailProvider {
  GmailProvider(
    String accessToken, {
    http.Client? client,
    Duration? requestTimeout,
  }) : _accessToken = accessToken,
       _client = client ?? http.Client(),
       _requestTimeout = requestTimeout ?? gmailRequestTimeout;

  final http.Client _client;
  final Duration _requestTimeout;
  String _accessToken;

  String get token => _accessToken;
  void setAccessToken(String token) => _accessToken = token;

  Map<String, String> get _headers => {
    'Authorization': 'Bearer $_accessToken',
  };

  Future<http.Response> get(String url) async {
    await paceGmailRequest();
    try {
      return await _client
          .get(Uri.parse(url), headers: _headers)
          .timeout(_requestTimeout);
    } catch (e) {
      throw GmailException('Gmail API request failed: $e', transport: true);
    }
  }

  Future<http.Response> postJson(String url, Object body) async {
    await paceGmailRequest();
    try {
      return await _client
          .post(
            Uri.parse(url),
            headers: {..._headers, 'Content-Type': 'application/json'},
            body: jsonEncode(body),
          )
          .timeout(_requestTimeout);
    } catch (e) {
      throw GmailException('Gmail API POST failed: $e');
    }
  }

  Future<http.Response> delete(String url) async {
    await paceGmailRequest();
    try {
      return await _client
          .delete(Uri.parse(url), headers: _headers)
          .timeout(_requestTimeout);
    } catch (e) {
      throw GmailException('Gmail API DELETE failed: $e');
    }
  }

  Future<http.Response> _ensureSuccess(http.Response resp, String what) async {
    if (resp.statusCode >= 200 && resp.statusCode < 300) return resp;
    throw GmailException(
      gmailErrorMessage(what, resp.statusCode, resp.body), statusCode: resp.statusCode,
    );
  }

  Future<Map<String, dynamic>> _getJson(String url, String what) async {
    final resp = await _ensureSuccess(await get(url), what);
    try {
      final decoded = jsonDecode(resp.body);
      if (decoded is Map<String, dynamic>) return decoded;
      throw const FormatException('not a JSON object');
    } catch (e) {
      throw GmailException('Failed to parse $what: $e');
    }
  }

  /// (emailAddress, historyId) — historyId is a JSON number in the API.
  Future<(String, String)> getProfile() async {
    final profile = await _getJson('$gmailApiBase/profile', 'get profile');
    final email = profile['emailAddress'] as String? ?? '';
    final rawId = profile['historyId'];
    final historyId = switch (rawId) {
      String s => s,
      num n => n.toString(),
      _ => '',
    };
    return (email, historyId);
  }

  Future<List<FolderRecord>> listFolders() async {
    final resp = await _ensureSuccess(
      await get('$gmailApiBase/labels'),
      'list labels',
    );
    final Map<String, dynamic> list;
    try {
      list = jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (e) {
      throw GmailException('Failed to parse labels: $e');
    }
    final labels = list['labels'] as List? ?? const [];
    return [
      for (final raw in labels)
        if (raw is Map<String, dynamic> && !isHiddenGmailLabel(raw['id'] as String))
          _labelToFolder(raw),
    ];
  }

  FolderRecord _labelToFolder(Map<String, dynamic> label) {
    final id = label['id'] as String;
    final role = switch (id) {
      'INBOX' => 'inbox',
      'SENT' => 'sent',
      'DRAFT' => 'drafts',
      'TRASH' => 'trash',
      'SPAM' => 'spam',
      _ => null,
    };
    return FolderRecord(
      id: newId(),
      accountId: '',
      remoteId: id,
      name: label['name'] as String? ?? '',
      folderType: 'label',
      role: role,
      isSystem: label['type'] == 'system',
      sortOrder: folderSortOrder(role),
    );
  }

  Future<(List<GmailMessageRef>, String?)> listMessageIds(
    String labelId,
    int maxResults,
    String? pageToken,
  ) async {
    var url = '$gmailApiBase/messages?labelIds=$labelId&maxResults=$maxResults';
    if (pageToken != null) url += '&pageToken=$pageToken';
    final resp = await get(url);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw GmailException(
        'Failed to list messages for label $labelId '
        '(status ${resp.statusCode}): ${resp.body}',
      );
    }
    final Map<String, dynamic> list;
    try {
      list = jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (e) {
      throw GmailException('Failed to parse message list: $e');
    }
    final messages = list['messages'] as List? ?? const [];
    return (
      [
        for (final m in messages)
          if (m is Map<String, dynamic>)
            GmailMessageRef(
              id: m['id'] as String,
              threadId: m['threadId'] as String?,
            ),
      ],
      list['nextPageToken'] as String?,
    );
  }

  Future<Map<String, dynamic>> _fetchFullGmailMessage(String gmailId) async {
    final resp = await get('$gmailApiBase/messages/$gmailId?format=full');
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw GmailException(
        'Failed to fetch message $gmailId '
        '(status ${resp.statusCode}): ${resp.body}',
      );
    }
    try {
      return jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (e) {
      throw GmailException('Failed to parse message $gmailId: $e');
    }
  }

  Future<Uint8List> _fetchAttachmentBytes(
    String gmailId,
    String attachmentId,
  ) async {
    final resp = await get(
      '$gmailApiBase/messages/$gmailId/attachments/$attachmentId',
    );
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw GmailException(
        'Failed to fetch attachment $attachmentId for message $gmailId '
        '(status ${resp.statusCode}): ${resp.body}',
      );
    }
    final Map<String, dynamic> decoded;
    try {
      decoded = jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (e) {
      throw GmailException('Failed to parse attachment body: $e');
    }
    final data = decoded['data'] as String?;
    return data != null ? base64urlDecode(data) : Uint8List(0);
  }

  Future<List<AttachmentData>> _fetchAttachmentParts(
    String gmailId,
    _GmailPayload payload,
  ) async {
    final descriptors = _collectAttachmentDescriptors(payload);
    final attachments = <AttachmentData>[];
    for (final d in descriptors) {
      final data = d.data ??
          (d.attachmentId != null
              ? await _fetchAttachmentBytes(gmailId, d.attachmentId!)
              : Uint8List(0));
      attachments.add(
        AttachmentData(
          meta: AttachmentMeta(
            filename: d.filename,
            mimeType: d.mimeType,
            size: d.size > data.length ? d.size : data.length,
            contentId: d.contentId,
            isInline: d.isInline,
          ),
          data: data,
        ),
      );
    }
    return attachments;
  }

  Future<GmailFetchedMessage> fetchSyncMessage(
    String gmailId,
    String accountId,
  ) async {
    final gm = await _fetchFullGmailMessage(gmailId);
    final labelIds = [
      for (final l in (gm['labelIds'] as List? ?? const [])) l as String,
    ];
    final payloadJson = gm['payload'] as Map<String, dynamic>?;
    final payload = payloadJson != null ? _GmailPayload.fromJson(payloadJson) : null;
    final attachments = payload != null
        ? await _fetchAttachmentParts(gmailId, payload)
        : <AttachmentData>[];
    return GmailFetchedMessage(
      message: _gmailMessageToMessage(gm, payload, accountId),
      visibleLabelIds: visibleLabelIds(labelIds),
      attachments: attachments,
    );
  }

  Future<MailMessage> fetchFullMessage(String gmailId, String accountId) async {
    final fetched = await fetchSyncMessage(gmailId, accountId);
    return fetched.message;
  }

  MailMessage _gmailMessageToMessage(
    Map<String, dynamic> gm,
    _GmailPayload? payload,
    String accountId,
  ) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    String? header(String name) => payload?.header(name);

    final subject = decodeMailSubject(header('Subject') ?? '');
    final (fromName, fromAddress) = parseEmailHeader(header('From') ?? '');
    final toList = parseAddressList(header('To') ?? '');
    final ccList = parseAddressList(header('Cc') ?? '');
    final internalDate = gm['internalDate'] as String?;
    final parsedMs = internalDate != null ? int.tryParse(internalDate) : null;
    final date = parsedMs != null ? parsedMs ~/ 1000 : now;

    final labelIds = [
      for (final l in (gm['labelIds'] as List? ?? const [])) l as String,
    ];
    final (bodyText, bodyHtml) =
        payload != null ? _extractBodyParts(payload) : ('', '');
    final hasAttachments = payload != null &&
        _collectAttachmentDescriptors(payload).isNotEmpty;

    return MailMessage(
      id: newId(),
      accountId: accountId,
      remoteId: gm['id'] as String,
      messageIdHeader: header('Message-ID'),
      inReplyTo: header('In-Reply-To'),
      referencesHeader: header('References'),
      threadId: gm['threadId'] as String?,
      subject: subject,
      snippet: gm['snippet'] as String? ?? '',
      fromAddress: fromAddress,
      fromName: fromName,
      toList: toList,
      ccList: ccList,
      bodyText: bodyText,
      bodyHtmlRaw: bodyHtml,
      hasAttachments: hasAttachments,
      isRead: !labelIds.contains('UNREAD'),
      isStarred: labelIds.contains('STARRED'),
      isDraft: labelIds.contains('DRAFT'),
      date: date,
      isDeleted: false,
      createdAt: now,
      updatedAt: now,
    );
  }

  Future<void> trashMessage(String remoteId) async {
    final resp = await postJson('$gmailApiBase/messages/$remoteId/trash', const {});
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw GmailException(
        'Failed to move message to trash (status ${resp.statusCode}): ${resp.body}',
      );
    }
  }

  Future<void> untrashMessage(String remoteId) async {
    final resp = await postJson('$gmailApiBase/messages/$remoteId/untrash', const {});
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw GmailException(
        'Failed to restore message from trash (status ${resp.statusCode}): ${resp.body}',
      );
    }
  }

  Future<void> deleteMessagePermanently(String remoteId) async {
    final resp = await delete('$gmailApiBase/messages/$remoteId');
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw GmailException(
        'Failed to permanently delete message (status ${resp.statusCode}): ${resp.body}',
      );
    }
  }

  /// Gmail "move" is label modification; the message id stays the same.
  Future<String> moveMessage(String remoteId, String toFolderRemoteId) async {
    final resp = await postJson('$gmailApiBase/messages/$remoteId/modify', {
      'addLabelIds': [toFolderRemoteId],
    });
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw GmailException('Failed to move message (status ${resp.statusCode})');
    }
    return remoteId;
  }

  /// This operation removes only the UNREAD label; it never edits other labels.
  Future<void> markMessagesRead(List<String> ids) async {
    if (ids.isEmpty || ids.length > 1000 || ids.any((id) => id.trim().isEmpty)) {
      throw GmailException('Invalid mark-read scope');
    }
    final resp = await postJson('$gmailApiBase/messages/batchModify', {
      'ids': ids,
      'removeLabelIds': ['UNREAD'],
    });
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw GmailException('Mark read was not accepted (status ${resp.statusCode})');
    }
  }

  Future<void> modifyLabels(
    String remoteId,
    List<String> add,
    List<String> remove,
  ) async {
    final resp = await postJson('$gmailApiBase/messages/$remoteId/modify', {
      'addLabelIds': add,
      'removeLabelIds': remove,
    });
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw GmailException('Failed to modify labels (status ${resp.statusCode})');
    }
  }

  /// send_message (MailTransport): POST the RFC 5322 raw message.
  /// Every failure is a SendNetworkError: the Rust provider maps
  /// send failures to PebbleError::Network, which the send flow
  /// treats as outcome-unknown rather than a definite failure.
  Future<void> sendMessage(OutgoingMessage message) async {
    final raw = buildRawMessage(message);
    final encoded = base64Url.encode(raw).replaceAll('=', '');
    final http.Response resp;
    try {
      resp = await postJson('$gmailApiBase/messages/send', {'raw': encoded});
    } on GmailException catch (e) {
      throw SendNetworkError(e.message);
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw SendNetworkError(
        'Failed to send message via Gmail (status ${resp.statusCode}): ${resp.body}',
      );
    }
  }

  Future<http.Response> putJson(String url, Object body) async {
    await paceGmailRequest();
    try {
      return await _client.put(
        Uri.parse(url),
        headers: {..._headers, 'Content-Type': 'application/json'},
        body: jsonEncode(body),
      );
    } catch (e) {
      throw GmailException('Failed to update draft: $e');
    }
  }

  /// save_draft (DraftProvider): POST /drafts with the rendered raw
  /// message; the response id is the remote draft id.
  Future<String> saveDraft(DraftMessage draft) async {
    final raw = buildDraftRaw(draft);
    final encoded = base64Url.encode(raw).replaceAll('=', '');
    final resp = await postJson('$gmailApiBase/drafts', {
      'message': {'raw': encoded},
    });
    try {
      final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
      final id = decoded['id'];
      if (id is String && id.isNotEmpty) return id;
      throw const FormatException('draft response has no id');
    } catch (e) {
      throw GmailException('Failed to parse draft response: $e');
    }
  }

  /// update_draft: PUT /drafts/{id} replaces the draft content.
  Future<void> updateDraft(String draftId, DraftMessage draft) async {
    final raw = buildDraftRaw(draft);
    final encoded = base64Url.encode(raw).replaceAll('=', '');
    final resp = await putJson('$gmailApiBase/drafts/$draftId', {
      'message': {'raw': encoded},
    });
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw GmailException('Failed to update draft (status ${resp.statusCode})');
    }
  }

  /// delete_draft: DELETE /drafts/{id}; already-gone is success.
  Future<void> deleteDraft(String draftId) async {
    final resp = await delete('$gmailApiBase/drafts/$draftId');
    if (resp.statusCode == 404) return;
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw GmailException('Failed to delete draft (status ${resp.statusCode})');
    }
  }
}
