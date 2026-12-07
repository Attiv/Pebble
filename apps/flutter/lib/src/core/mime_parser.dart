import 'dart:typed_data';

import 'package:enough_mail/enough_mail.dart';

import 'models.dart';
import 'snippet.dart';
import 'sync_common.dart';

/// The result of parsing a raw email message (pebble-mail ParsedMessage).
class ParsedMessage {
  const ParsedMessage({
    this.messageIdHeader,
    this.inReplyTo,
    this.referencesHeader,
    required this.subject,
    required this.fromAddress,
    required this.fromName,
    required this.toList,
    required this.ccList,
    required this.bccList,
    required this.date,
    required this.bodyText,
    required this.bodyHtml,
    required this.snippet,
    required this.hasAttachments,
    required this.attachments,
  });

  final String? messageIdHeader;
  final String? inReplyTo;
  final String? referencesHeader;
  final String subject;
  final String fromAddress;
  final String fromName;
  final List<EmailAddress> toList;
  final List<EmailAddress> ccList;
  final List<EmailAddress> bccList;
  final int date;
  final String bodyText;
  final String bodyHtml;
  final String snippet;
  final bool hasAttachments;
  final List<AttachmentData> attachments;
}

bool _isCalendarMime(String mimeType) {
  final lower = mimeType.toLowerCase();
  return lower == 'text/calendar' ||
      lower == 'application/ics' ||
      lower == 'application/calendar+xml';
}

bool _isCalendarPart(MimePart part) {
  final text = part.mediaType.text;
  return text == 'text/calendar' ||
      text == 'application/ics' ||
      text == 'application/calendar';
}

List<EmailAddress> _addresses(List<MailAddress>? addresses) {
  if (addresses == null) return const [];
  return [
    for (final a in addresses)
      EmailAddress(name: a.personalName, address: a.email),
  ];
}

String? _contentId(MimePart part) {
  final raw = part.getHeaderValue('content-id');
  if (raw == null) return null;
  var value = raw.trim();
  if (value.startsWith('<') && value.endsWith('>')) {
    value = value.substring(1, value.length - 1);
  }
  return value;
}

String? _idListHeader(MimeMessage message, String name) {
  final value = message.decodeHeaderValue(name);
  if (value == null || value.trim().isEmpty) return null;
  return value.trim();
}

Iterable<MimePart> _walkParts(MimePart part) sync* {
  yield part;
  final children = part.parts;
  if (children != null) {
    for (final child in children) {
      yield* _walkParts(child);
    }
  }
}

/// Parse a raw email byte slice into a ParsedMessage. Port of
/// pebble-mail/src/parser.rs (mail-parser semantics) on enough_mail.
ParsedMessage parseRawEmail(Uint8List raw) =>
    parseMimeMessage(MimeMessage.parseFromData(raw));

/// The same conversion starting from an already-decoded [MimeMessage]
/// (what an IMAP FETCH returns).
ParsedMessage parseMimeMessage(MimeMessage message) {

  // Message-ID: mail-parser returns it without angle brackets.
  String? messageIdHeader;
  final rawId = message.decodeHeaderValue('message-id');
  if (rawId != null && rawId.trim().isNotEmpty) {
    var id = rawId.trim();
    if (id.startsWith('<') && id.endsWith('>')) {
      id = id.substring(1, id.length - 1);
    }
    messageIdHeader = '<$id>';
  }

  final inReplyTo = _idListHeader(message, 'in-reply-to');
  final referencesHeader = _idListHeader(message, 'references');
  final subject = message.decodeSubject() ?? '';

  final fromList = _addresses(message.decodeHeaderMailAddressValue('from'));
  final fromAddress = fromList.isNotEmpty ? fromList.first.address : '';
  final fromName = fromList.isNotEmpty ? (fromList.first.name ?? '') : '';

  final toList = _addresses(message.decodeHeaderMailAddressValue('to'));
  final ccList = _addresses(message.decodeHeaderMailAddressValue('cc'));
  final bccList = _addresses(message.decodeHeaderMailAddressValue('bcc'));

  final date = message.decodeDate();
  final dateSeconds = date != null
      ? date.millisecondsSinceEpoch ~/ 1000
      : 0;

  final bodyText = message.decodeTextPlainPart() ?? '';
  final bodyHtml = message.decodeTextHtmlPart() ?? '';
  final snippet = buildSnippet(bodyText, bodyHtml);

  // Attachments: parts with an attachment/inline disposition carrying a
  // filename, or non-text parts with a filename.
  final allParts = _walkParts(message).toList();
  final claimed = <MimePart>{};
  final attachments = <AttachmentData>[];
  for (final part in allParts) {
    final disposition = part.getHeaderContentDisposition()?.disposition;
    final filename = part.decodeFileName();
    final mediaText = part.mediaType.text;
    final isBodyCandidate = mediaText == 'text/plain' || mediaText == 'text/html';
    final isAttachment =
        disposition == ContentDisposition.attachment ||
        (filename != null && filename.isNotEmpty && !isBodyCandidate);
    if (!isAttachment) continue;
    claimed.add(part);
    final data = part.decodeContentBinary() ?? Uint8List(0);
    attachments.add(
      AttachmentData(
        meta: AttachmentMeta(
          filename: filename ?? 'unnamed',
          mimeType: mediaText,
          size: data.length,
          contentId: _contentId(part),
          isInline: disposition == ContentDisposition.inline,
        ),
        data: Uint8List.fromList(data),
      ),
    );
  }

  // Calendar attachments without a usable name get invite.ics.
  for (var i = 0; i < attachments.length; i++) {
    final att = attachments[i];
    if (_isCalendarMime(att.meta.mimeType) &&
        (att.meta.filename.isEmpty || att.meta.filename == 'unnamed')) {
      attachments[i] = AttachmentData(
        meta: AttachmentMeta(
          filename: 'invite.ics',
          mimeType: att.meta.mimeType,
          size: att.meta.size,
          contentId: att.meta.contentId,
          isInline: att.meta.isInline,
        ),
        data: att.data,
      );
    }
  }

  // Calendar parts that are not shaped like attachments are kept too,
  // so meeting invitations leave a trace (see the Rust comment).
  for (final part in allParts) {
    if (claimed.contains(part) || !_isCalendarPart(part)) continue;
    final data = part.decodeContentBinary();
    if (data == null || data.isEmpty) continue;
    final name = part.decodeFileName();
    attachments.add(
      AttachmentData(
        meta: AttachmentMeta(
          filename: (name != null && name.isNotEmpty) ? name : 'invite.ics',
          mimeType: 'text/calendar',
          size: data.length,
          contentId: _contentId(part),
          isInline: false,
        ),
        data: Uint8List.fromList(data),
      ),
    );
  }

  return ParsedMessage(
    messageIdHeader: messageIdHeader,
    inReplyTo: inReplyTo,
    referencesHeader: referencesHeader,
    subject: subject,
    fromAddress: fromAddress,
    fromName: fromName,
    toList: toList,
    ccList: ccList,
    bccList: bccList,
    date: dateSeconds,
    bodyText: bodyText,
    bodyHtml: bodyHtml,
    snippet: snippet,
    hasAttachments: attachments.isNotEmpty,
    attachments: attachments,
  );
}
