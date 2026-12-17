/// Bounded, read-only provider draft discovery and MIME recovery;
/// port of crates/pebble-mail/src/drafts/remote.rs plus the
/// Gmail and Outlook provider implementations. Every failure in
/// this surface collapses to the same validation error so error
/// bodies and provider details never leak into recovery. The
/// IMAP variant lives in imap_remote_drafts.dart. Note: response
/// bodies arrive whole via package:http, so the byte caps are
/// enforced on the received body rather than while streaming.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'gmail_provider.dart';
import 'mime_parser.dart';
import 'models.dart';
import 'outlook_provider.dart';
import 'raw_message.dart';
import 'sync_common.dart';

const int remoteDraftPageSize = 20;
const int maxRemoteMimeBytes = 64 * 1024 * 1024;
const int maxRemoteMetadataBytes = 2 * 1024 * 1024;

Never invalidRemoteDraft() => throw MailValidationError(
      'The remote draft is unavailable or exceeds recovery limits',
    );

bool _isControl(int rune) => rune < 0x20 || rune == 0x7f;

void validateRemoteId(String id) {
  if (id.isEmpty ||
      id.length > 2048 ||
      id == '.' ||
      id == '..' ||
      id.runes.any((r) => _isControl(r) || RegExp(r'\s').hasMatch(String.fromCharCode(r)))) {
    invalidRemoteDraft();
  }
}

void validatePageToken(String token) {
  if (token.isEmpty || token.length > 8192 || token.runes.any(_isControl)) {
    invalidRemoteDraft();
  }
}

String _preview(String value, int maximum) {
  final runes = value.runes.toList();
  if (runes.length <= maximum) return value;
  return '${String.fromCharCodes(runes.take(maximum))}…';
}

class RemoteDraftSummary {
  const RemoteDraftSummary({
    required this.id,
    required this.subject,
    required this.to,
  });
  final String id;
  final String subject;
  final List<String> to;
}

/// remote_summary: display previews stay small; recovery reads
/// complete recipients and bodies from MIME.
RemoteDraftSummary remoteSummary(String id, String subject, List<String> to) {
  validateRemoteId(id);
  return RemoteDraftSummary(
    id: id,
    subject: _preview(subject, 512),
    to: [for (final address in to.take(10)) _preview(address, 320)],
  );
}

class RemoteDraftPage {
  const RemoteDraftPage({required this.drafts, required this.nextPage});
  final List<RemoteDraftSummary> drafts;
  final String? nextPage;
}

class RemoteDraftSnapshot {
  const RemoteDraftSnapshot({required this.draft, required this.attachments});
  final DraftMessage draft;
  final List<AttachmentData> attachments;
}

/// child_url: append the id as exactly one percent-encoded path
/// segment (opaque ids never become extra segments or a query).
Uri childUrl(String base, String id) {
  validateRemoteId(id);
  final Uri uri;
  try {
    uri = Uri.parse(base);
  } catch (_) {
    invalidRemoteDraft();
  }
  final segments = [...uri.pathSegments];
  if (segments.isNotEmpty && segments.last.isEmpty) segments.removeLast();
  segments.add(id);
  return uri.replace(pathSegments: segments);
}

Object? _boundedJson(http.Response response, int maximum) {
  if (response.statusCode < 200 ||
      response.statusCode >= 300 ||
      response.bodyBytes.length > maximum) {
    invalidRemoteDraft();
  }
  try {
    return jsonDecode(utf8.decode(response.bodyBytes));
  } catch (_) {
    invalidRemoteDraft();
  }
}

Uint8List _boundedBytes(http.Response response, int maximum) {
  if (response.statusCode < 200 ||
      response.statusCode >= 300 ||
      response.bodyBytes.length > maximum) {
    invalidRemoteDraft();
  }
  return response.bodyBytes;
}

/// decode_draft_base64url: strict alphabet, strict padding shape,
/// strict decode (never lossy).
Uint8List decodeDraftBase64url(String value) {
  if (value.length > (maxRemoteMimeBytes / 3).ceil() * 4) {
    invalidRemoteDraft();
  }
  for (final byte in value.codeUnits) {
    final ok = (byte >= 0x30 && byte <= 0x39) ||
        (byte >= 0x41 && byte <= 0x5a) ||
        (byte >= 0x61 && byte <= 0x7a) ||
        byte == 0x2d || // -
        byte == 0x5f || // _
        byte == 0x3d; // =
    if (!ok) invalidRemoteDraft();
  }
  if (value.length % 4 == 1) invalidRemoteDraft();
  var padded = value.replaceAll('-', '+').replaceAll('_', '/');
  while (padded.length % 4 != 0) {
    padded = '$padded=';
  }
  final Uint8List decoded;
  try {
    decoded = base64StandardDecodeOutlook(padded);
  } catch (_) {
    invalidRemoteDraft();
  }
  if (decoded.length > maxRemoteMimeBytes) invalidRemoteDraft();
  return decoded;
}

/// parse_remote_mime: recover a draft from raw MIME with size and
/// count limits on every part.
RemoteDraftSnapshot parseRemoteMime(Uint8List bytes) {
  if (bytes.length > maxRemoteMimeBytes) invalidRemoteDraft();
  return snapshotFromParsed(parseRawEmail(bytes));
}

/// The limit checks and DraftMessage shape of parse_remote_mime,
/// shared with the IMAP path (which parses via enough_mail).
RemoteDraftSnapshot snapshotFromParsed(ParsedMessage parsed) {
  var totalAttachmentBytes = 0;
  for (final attachment in parsed.attachments) {
    if (attachment.data.length > 25 * 1024 * 1024) invalidRemoteDraft();
    totalAttachmentBytes += attachment.data.length;
  }
  if (parsed.attachments.length > 50 ||
      totalAttachmentBytes > 100 * 1024 * 1024 ||
      parsed.bodyText.length > 10 * 1024 * 1024 ||
      parsed.bodyHtml.length > 10 * 1024 * 1024) {
    invalidRemoteDraft();
  }
  return RemoteDraftSnapshot(
    draft: DraftMessage(
      from: null,
      id: null,
      to: parsed.toList,
      cc: parsed.ccList,
      bcc: parsed.bccList,
      subject: parsed.subject,
      bodyText: parsed.bodyText,
      bodyHtml: parsed.bodyHtml.isEmpty ? null : parsed.bodyHtml,
      inReplyTo: parsed.inReplyTo,
      attachmentPaths: const [],
    ),
    attachments: parsed.attachments,
  );
}

// ---------------------------------------------------------------------------
// Gmail (provider/gmail/remote_drafts.rs)
// ---------------------------------------------------------------------------

String? _gmailHeader(Object? payload, String name) {
  if (payload is Map) {
    final headers = payload['headers'];
    if (headers is List) {
      for (final header in headers) {
        if (header is Map &&
            (header['name'] as String?)?.toLowerCase() == name.toLowerCase()) {
          return header['value'] as String?;
        }
      }
    }
  }
  return null;
}

Future<RemoteDraftPage> gmailRemoteDraftPage(
  GmailProvider provider,
  String? cursor,
) async {
  var url = '$gmailApiBase/drafts?maxResults=$remoteDraftPageSize';
  if (cursor != null) {
    validatePageToken(cursor);
    url = '$url&pageToken=${Uri.encodeQueryComponent(cursor)}';
  }
  final page = _boundedJson(await provider.get(url), maxRemoteMetadataBytes);
  if (page is! Map<String, dynamic>) invalidRemoteDraft();
  final draftsRaw = page['drafts'];
  final draftRefs = draftsRaw is List ? draftsRaw : const [];
  if (draftRefs.length > remoteDraftPageSize) invalidRemoteDraft();
  final next = page['nextPageToken'] as String?;
  if (next != null) {
    validatePageToken(next);
    if (next == cursor) invalidRemoteDraft();
  }
  final seen = <String>{};
  final drafts = <RemoteDraftSummary>[];
  for (final ref in draftRefs) {
    if (ref is! Map) invalidRemoteDraft();
    final id = ref['id'];
    if (id is! String || !seen.add(id)) invalidRemoteDraft();
    final metaUrl = '${childUrl('$gmailApiBase/drafts/', id)}?format=metadata';
    final response = await provider.get(metaUrl);
    if (response.statusCode == 404) continue;
    final envelope = _boundedJson(response, maxRemoteMetadataBytes);
    if (envelope is! Map<String, dynamic>) invalidRemoteDraft();
    final message = envelope['message'];
    if (envelope['id'] != id || message is! Map) invalidRemoteDraft();
    final labels = message['labelIds'];
    if (labels is! List || !labels.contains('DRAFT')) invalidRemoteDraft();
    final payload = message['payload'];
    final subject = decodeMailSubject(_gmailHeader(payload, 'Subject') ?? '');
    final toHeader = _gmailHeader(payload, 'To') ?? '';
    final parsed = toHeader.isEmpty
        ? const <EmailAddress>[]
        : parseRawEmail(utf8.encode('To: $toHeader\r\n\r\n')).toList;
    drafts.add(remoteSummary(id, subject, [
      for (final address in parsed) address.address,
    ]));
  }
  return RemoteDraftPage(drafts: drafts, nextPage: next);
}

RemoteDraftSnapshot _gmailSnapshotFromRaw(Object? envelope, String id) {
  if (envelope is! Map<String, dynamic>) invalidRemoteDraft();
  final message = envelope['message'];
  if (envelope['id'] != id || message is! Map) invalidRemoteDraft();
  final messageId = message['id'];
  final labels = message['labelIds'];
  final raw = message['raw'];
  if (messageId is! String ||
      messageId.isEmpty ||
      labels is! List ||
      !labels.contains('DRAFT') ||
      raw is! String) {
    invalidRemoteDraft();
  }
  return parseRemoteMime(decodeDraftBase64url(raw));
}

Future<RemoteDraftSnapshot> gmailRemoteDraftSnapshot(
  GmailProvider provider,
  String id,
) async {
  validateRemoteId(id);
  final url = '${childUrl('$gmailApiBase/drafts/', id)}?format=raw';
  final envelope = _boundedJson(
    await provider.get(url),
    (maxRemoteMimeBytes / 3).ceil() * 4 + maxRemoteMetadataBytes,
  );
  return _gmailSnapshotFromRaw(envelope, id);
}

// ---------------------------------------------------------------------------
// Outlook (provider/outlook/remote_drafts.rs)
// ---------------------------------------------------------------------------

const String outlookDraftsPath = '/v1.0/me/mailFolders/drafts/messages';
const String outlookDraftFields = 'id,subject,toRecipients,isDraft';

Uri outlookDraftPageUrl(String? cursor) {
  if (cursor != null) {
    validatePageToken(cursor);
    final Uri url;
    try {
      url = Uri.parse(cursor);
    } catch (_) {
      invalidRemoteDraft();
    }
    if (url.scheme != 'https' ||
        url.host != 'graph.microsoft.com' ||
        url.port != 443 ||
        url.userInfo.isNotEmpty ||
        !url.path.startsWith('/v1.0/me/') ||
        url.path.toLowerCase() != outlookDraftsPath.toLowerCase() ||
        url.fragment.isNotEmpty) {
      invalidRemoteDraft();
    }
    final keys = <String>{};
    for (final entry in url.queryParametersAll.entries) {
      if (entry.value.length != 1 ||
          !keys.add(entry.key) ||
          !const {r'$select', r'$top', r'$skip', r'$skiptoken'}.contains(entry.key)) {
        invalidRemoteDraft();
      }
      final value = entry.value.single;
      if ((entry.key == r'$top' && value != '$remoteDraftPageSize') ||
          (entry.key == r'$select' && value != outlookDraftFields)) {
        invalidRemoteDraft();
      }
    }
    if (!keys.contains(r'$select') || !keys.contains(r'$top')) {
      invalidRemoteDraft();
    }
    return url;
  }
  return Uri.parse('https://graph.microsoft.com$outlookDraftsPath').replace(
    queryParameters: {r'$top': '$remoteDraftPageSize', r'$select': outlookDraftFields},
  );
}

Future<RemoteDraftPage> outlookRemoteDraftPage(
  OutlookProvider provider,
  String? cursor,
) async {
  final url = outlookDraftPageUrl(cursor);
  final page = _boundedJson(await provider.get(url.toString()), maxRemoteMetadataBytes);
  if (page is! Map<String, dynamic>) invalidRemoteDraft();
  final values = page['value'];
  final items = values is List ? values : const [];
  if (items.length > remoteDraftPageSize) invalidRemoteDraft();
  final next = page['@odata.nextLink'] as String?;
  if (next != null) {
    outlookDraftPageUrl(next);
    if (next == cursor) invalidRemoteDraft();
  }
  final seen = <String>{};
  final drafts = <RemoteDraftSummary>[];
  for (final item in items) {
    if (item is! Map) invalidRemoteDraft();
    final id = item['id'];
    if (id is! String) invalidRemoteDraft();
    validateRemoteId(id);
    if (!seen.add(id)) invalidRemoteDraft();
    if (item['isDraft'] != true) continue;
    final recipients = item['toRecipients'];
    final to = <String>[];
    if (recipients is List) {
      for (final recipient in recipients) {
        if (recipient is Map) {
          final emailAddress = recipient['emailAddress'];
          if (emailAddress is Map) {
            to.add(emailAddress['address'] as String? ?? '');
          } else {
            to.add('');
          }
        }
      }
    }
    drafts.add(remoteSummary(id, item['subject'] as String? ?? '', to));
  }
  return RemoteDraftPage(drafts: drafts, nextPage: next);
}

class _OutlookRecoveryMetadata {
  _OutlookRecoveryMetadata({
    required this.id,
    required this.isDraft,
    required this.changeKey,
    required this.bcc,
  });
  final String id;
  final bool isDraft;
  final String changeKey;
  final List<EmailAddress> bcc;
}

Future<_OutlookRecoveryMetadata> _outlookConfirmRemoteDraft(
  OutlookProvider provider,
  String id,
) async {
  final base = childUrl('https://graph.microsoft.com$outlookDraftsPath/', id);
  final url = base.replace(queryParameters: {
    r'$select': 'id,isDraft,changeKey,bccRecipients',
  });
  final decoded = _boundedJson(await provider.get(url.toString()), maxRemoteMetadataBytes);
  if (decoded is! Map<String, dynamic>) invalidRemoteDraft();
  final changeKey = decoded['changeKey'];
  if (decoded['id'] != id ||
      decoded['isDraft'] != true ||
      changeKey is! String ||
      changeKey.isEmpty) {
    invalidRemoteDraft();
  }
  final bcc = <EmailAddress>[];
  final recipients = decoded['bccRecipients'];
  if (recipients is List) {
    for (final recipient in recipients) {
      if (recipient is Map) {
        final emailAddress = recipient['emailAddress'];
        if (emailAddress is Map) {
          bcc.add(EmailAddress(
            name: emailAddress['name'] as String?,
            address: emailAddress['address'] as String? ?? '',
          ));
        }
      }
    }
  }
  return _OutlookRecoveryMetadata(
    id: id,
    isDraft: true,
    changeKey: changeKey,
    bcc: bcc,
  );
}

RemoteDraftSnapshot _outlookFinishSnapshot(
  String id,
  Uint8List bytes,
  _OutlookRecoveryMetadata before,
  _OutlookRecoveryMetadata after,
) {
  if (before.id != id ||
      after.id != id ||
      !before.isDraft ||
      !after.isDraft ||
      before.changeKey.isEmpty ||
      before.changeKey != after.changeKey) {
    invalidRemoteDraft();
  }
  final snapshot = parseRemoteMime(bytes);
  // MIME export need not carry envelope-only Bcc; use the
  // same-version Graph property.
  final bcc = <EmailAddress>[];
  for (final recipient in after.bcc) {
    if (recipient.address.trim().isEmpty) invalidRemoteDraft();
    bcc.add(recipient);
  }
  snapshot.draft.bcc = bcc;
  return snapshot;
}

Future<RemoteDraftSnapshot> outlookRemoteDraftSnapshot(
  OutlookProvider provider,
  String id,
) async {
  validateRemoteId(id);
  final before = await _outlookConfirmRemoteDraft(provider, id);
  final base = childUrl('https://graph.microsoft.com$outlookDraftsPath/', id);
  final valueUrl = base.replace(
    pathSegments: [...base.pathSegments, r'$value'],
  );
  final bytes = _boundedBytes(
    await provider.get(valueUrl.toString()),
    maxRemoteMimeBytes,
  );
  final after = await _outlookConfirmRemoteDraft(provider, id);
  return _outlookFinishSnapshot(id, bytes, before, after);
}
