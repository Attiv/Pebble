/// RFC 5322 raw message building; port of the gmail.rs raw
/// builder (build_raw_message + helpers) and sender.rs sender
/// validation / From-header encoding (lettre semantics for the
/// cases Pebble exercises: bare, plain, quoted and RFC 2047
/// encoded-word display names).
library;

import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'thread.dart';

class MailValidationError implements Exception {
  MailValidationError(this.message);
  final String message;
  @override
  String toString() => message;
}

bool _hasControl(String value) =>
    value.codeUnits.any((c) => c < 0x20 || c == 0x7f);

bool _isValidAddrSpec(String address) {
  if (address.isEmpty || _hasControl(address)) return false;
  final at = address.lastIndexOf('@');
  if (at <= 0 || at == address.length - 1) return false;
  final local = address.substring(0, at);
  final domain = address.substring(at + 1);
  if (local.startsWith('"')) {
    if (local.length < 2 || !local.endsWith('"')) return false;
    final inner = local.substring(1, local.length - 1);
    if (_hasControl(inner)) return false;
  } else {
    const atextExtra = "!#\$%&'*+-/=?^_`{|}~";
    bool isAtext(int c) =>
        (c >= 0x30 && c <= 0x39) ||
        (c >= 0x41 && c <= 0x5a) ||
        (c >= 0x61 && c <= 0x7a) ||
        atextExtra.codeUnits.contains(c);
    if (local.startsWith('.') || local.endsWith('.') || local.contains('..')) {
      return false;
    }
    for (final segment in local.split('.')) {
      if (segment.isEmpty) return false;
      if (!segment.codeUnits.every(isAtext)) return false;
    }
  }
  for (final label in domain.split('.')) {
    if (label.isEmpty || label.startsWith('-') || label.endsWith('-')) {
      return false;
    }
    if (!label.codeUnits.every(
      (c) =>
          (c >= 0x30 && c <= 0x39) ||
          (c >= 0x41 && c <= 0x5a) ||
          (c >= 0x61 && c <= 0x7a) ||
          c == 0x2d,
    )) {
      return false;
    }
  }
  return true;
}

/// sender_mailbox (sender.rs): validate and normalize the sender
/// identity. Returns the trimmed name (null when blank) and the
/// trimmed address.
({String? name, String address}) senderMailboxParts(EmailAddress from) {
  if (_hasControl(from.address) ||
      (from.name != null && _hasControl(from.name!))) {
    throw MailValidationError('Sender identity contains control characters');
  }
  final address = from.address.trim();
  if (!_isValidAddrSpec(address)) {
    throw MailValidationError('Sender email address is invalid');
  }
  final trimmedName = from.name?.trim();
  return (
    name: (trimmedName == null || trimmedName.isEmpty) ? null : trimmedName,
    address: address,
  );
}

String _encodeDisplayName(String name) {
  final isAscii = name.codeUnits.every((c) => c < 0x80);
  if (isAscii) {
    const specials = '()<>[]:;@\\,."';
    final needsQuote = name.codeUnits.any((c) => specials.codeUnits.contains(c));
    if (!needsQuote) return name;
    final escaped = name.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
    return '"$escaped"';
  }
  return _encodedWords(name);
}

String subjectHeader(String subject) {
  validateHeaderValue('Subject', subject);
  final plain = subject.length <= 989 &&
      subject.codeUnits.every((c) => c >= 0x20 && c < 0x7f);
  return 'Subject: ${plain ? subject : _encodedWords(subject)}\r\n';
}

// Keep Unicode scalars intact and leave space for "Subject: " on line one.
String _encodedWords(String value) {
  final words = <String>[];
  var chunk = <int>[];
  for (final rune in value.runes) {
    final bytes = utf8.encode(String.fromCharCode(rune));
    if (chunk.length + bytes.length > (words.isEmpty ? 42 : 45)) {
      words.add('=?utf-8?b?${base64Encode(chunk)}?=');
      chunk = <int>[];
    }
    chunk.addAll(bytes);
  }
  if (chunk.isNotEmpty) {
    words.add('=?utf-8?b?${base64Encode(chunk)}?=');
  }
  return words.join('\r\n ');
}

/// from_header (sender.rs, lettre Headers rendering).
String fromHeader(EmailAddress from) {
  final parts = senderMailboxParts(from);
  final mailbox = parts.name == null
      ? parts.address
      : '${_encodeDisplayName(parts.name!)} <${parts.address}>';
  return 'From: $mailbox\r\n';
}

String formatAddress(EmailAddress addr) => addr.name != null
    ? '${addr.name} <${addr.address}>'
    : addr.address;

void validateHeaderValue(String label, String value) {
  if (value.contains('\r') || value.contains('\n')) {
    throw MailValidationError('$label contains invalid header characters');
  }
}

void _validateEmailAddress(String label, EmailAddress addr) {
  if (addr.name != null) validateHeaderValue('$label display name', addr.name!);
  validateHeaderValue('$label address', addr.address);
}

String quoteMimeParam(String label, String value) {
  validateHeaderValue(label, value);
  return value.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
}

String rfc5987Encode(String value) {
  bool isAttrChar(int byte) =>
      (byte >= 0x30 && byte <= 0x39) ||
      (byte >= 0x41 && byte <= 0x5a) ||
      (byte >= 0x61 && byte <= 0x7a) ||
      const [0x21, 0x23, 0x24, 0x26, 0x2b, 0x2d, 0x2e, 0x5e, 0x5f, 0x60, 0x7c, 0x7e]
          .contains(byte);
  final out = StringBuffer();
  for (final byte in utf8.encode(value)) {
    if (isAttrChar(byte)) {
      out.writeCharCode(byte);
    } else {
      out.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return out.toString();
}

String asciiFilenameFallback(String value) {
  final fallback = value
      .split('')
      .map((ch) {
        final c = ch.codeUnitAt(0);
        return (c < 0x80 && c >= 0x20 && c != 0x7f) ? ch : '_';
      })
      .join();
  final trimmed = fallback.replaceAll(RegExp(r'^_+|_+$'), '').trim();
  if (trimmed.isEmpty) return 'attachment';
  return trimmed;
}

/// mime_filename_param: ASCII names stay a quoted parameter;
/// non-ASCII names get an ASCII fallback plus an RFC 5987 part.
String mimeFilenameParam(String name, String label, String value) {
  validateHeaderValue(label, value);
  if (value.codeUnits.every((c) => c < 0x80)) {
    return '$name="${quoteMimeParam(label, value)}"';
  }
  final fallback = quoteMimeParam(label, asciiFilenameFallback(value));
  final encoded = rfc5987Encode(value);
  return "$name=\"$fallback\"; $name*=UTF-8''$encoded";
}

String newMimeBoundary(String prefix) => '$prefix-${newId()}';

/// write_common_headers (gmail.rs).
String writeCommonHeaders(
  List<EmailAddress> to,
  List<EmailAddress> cc,
  List<EmailAddress> bcc,
  String subject,
  String? inReplyTo,
) {
  for (final addr in to) {
    _validateEmailAddress('To', addr);
  }
  for (final addr in cc) {
    _validateEmailAddress('Cc', addr);
  }
  for (final addr in bcc) {
    _validateEmailAddress('Bcc', addr);
  }
  if (inReplyTo != null) validateHeaderValue('In-Reply-To', inReplyTo);
  final out = StringBuffer();
  out.write('To: ${to.map(formatAddress).join(', ')}\r\n');
  out.write(subjectHeader(subject));
  if (cc.isNotEmpty) {
    out.write('Cc: ${cc.map(formatAddress).join(', ')}\r\n');
  }
  // Gmail's raw send API derives recipients from the RFC 5322
  // message. Bcc must be present in the submission raw for Gmail to
  // deliver to those recipients; Gmail strips it from delivered
  // copies. Do not remove this without an envelope-level API.
  if (bcc.isNotEmpty) {
    out.write('Bcc: ${bcc.map(formatAddress).join(', ')}\r\n');
  }
  if (inReplyTo != null) {
    out.write('In-Reply-To: $inReplyTo\r\n');
  }
  out.write('MIME-Version: 1.0\r\n');
  return out.toString();
}

// Keep the 7-bit representation for small ASCII bodies. Rich quotations
// may produce long HTML lines and non-ASCII text, so encode those parts
// before placing them in the raw Gmail/IMAP draft MIME.
String _rawTextPart(String subtype, String body) {
  final normalized = body.replaceAll(RegExp(r'\r\n?|\n'), '\r\n');
  final header = 'Content-Type: text/$subtype; charset=utf-8\r\n';
  final needsEncoding = normalized.codeUnits.any(
    (c) => c >= 0x7f || (c < 0x20 && c != 9 && c != 10 && c != 13),
  ) || normalized.split('\r\n').any((line) => line.length > 998);
  if (!needsEncoding) return '$header\r\n$normalized\r\n';
  final b64 = base64Encode(utf8.encode(normalized));
  final part = StringBuffer('$header'
      'Content-Transfer-Encoding: base64\r\n\r\n');
  for (var start = 0; start < b64.length; start += 76) {
    final end = start + 76;
    part.write(b64.substring(start, end < b64.length ? end : b64.length));
    part.write('\r\n');
  }
  return part.toString();
}

/// append_body (gmail.rs).
String appendBody(String bodyText, String? bodyHtml) {
  final text = _rawTextPart('plain', bodyText);
  if (bodyHtml == null || bodyHtml.trim().isEmpty) return text;
  final boundary = newMimeBoundary('pebble-gmail-boundary');
  return 'Content-Type: multipart/alternative; boundary="$boundary"\r\n\r\n'
      '--$boundary\r\n$text'
      '--$boundary\r\n${_rawTextPart('html', bodyHtml)}'
      '--$boundary--\r\n';
}

String guessMimeType(String filename) {
  final ext = filename.split('.').last.toLowerCase();
  return switch (ext) {
    'pdf' => 'application/pdf',
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'svg' => 'image/svg+xml',
    'txt' => 'text/plain',
    'html' || 'htm' => 'text/html',
    'css' => 'text/css',
    'js' => 'application/javascript',
    'json' => 'application/json',
    'xml' => 'application/xml',
    'zip' => 'application/zip',
    'gz' || 'gzip' => 'application/gzip',
    'tar' => 'application/x-tar',
    'doc' => 'application/msword',
    'docx' => 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xls' => 'application/vnd.ms-excel',
    'xlsx' => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'ppt' => 'application/vnd.ms-powerpoint',
    'pptx' => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    'csv' => 'text/csv',
    'mp3' => 'audio/mpeg',
    'mp4' => 'video/mp4',
    'wav' => 'audio/wav',
    'eml' => 'message/rfc822',
    _ => 'application/octet-stream',
  };
}

/// build_raw_message (gmail.rs). Attachments that cannot be read
/// are skipped (the Rust builder logs a warning and continues).
List<int> buildRawMessage(OutgoingMessage msg) {
  final raw = StringBuffer();
  raw.write(fromHeader(msg.from));
  raw.write(
    writeCommonHeaders(msg.to, msg.cc, msg.bcc, msg.subject, msg.inReplyTo),
  );
  if (msg.attachmentPaths.isEmpty) {
    raw.write(appendBody(msg.bodyText, msg.bodyHtml));
  } else {
    final mixedBoundary = newMimeBoundary('pebble-mixed-boundary');
    raw.write('Content-Type: multipart/mixed; boundary="$mixedBoundary"\r\n\r\n');
    raw.write('--$mixedBoundary\r\n');
    raw.write(appendBody(msg.bodyText, msg.bodyHtml));
    for (final pathStr in msg.attachmentPaths) {
      final base = pathStr.split(RegExp(r'[/\\]')).last;
      final filename = base.isEmpty ? 'attachment' : base;
      final contentTypeFilename =
          mimeFilenameParam('name', 'attachment filename', filename);
      final contentDispositionFilename =
          mimeFilenameParam('filename', 'attachment filename', filename);
      final List<int> data;
      try {
        data = File(pathStr).readAsBytesSync();
      } catch (_) {
        continue;
      }
      final encoded = base64Encode(data);
      final contentType = guessMimeType(filename);
      raw.write('--$mixedBoundary\r\n');
      raw.write('Content-Type: $contentType; $contentTypeFilename\r\n');
      raw.write('Content-Transfer-Encoding: base64\r\n');
      raw.write(
        'Content-Disposition: attachment; $contentDispositionFilename\r\n\r\n',
      );
      for (var i = 0; i < encoded.length; i += 76) {
        final end = i + 76 > encoded.length ? encoded.length : i + 76;
        raw.write(encoded.substring(i, end));
        raw.write('\r\n');
      }
    }
    raw.write('--$mixedBoundary--\r\n');
  }
  return utf8.encode(raw.toString());
}

/// build_draft_raw (gmail.rs): a draft without a sender identity
/// cannot be rendered.
List<int> buildDraftRaw(DraftMessage draft) {
  final from = draft.from;
  if (from == null) {
    throw MailValidationError('Draft has no sender identity');
  }
  return buildRawMessage(
    OutgoingMessage(
      from: from,
      to: draft.to,
      cc: draft.cc,
      bcc: draft.bcc,
      subject: draft.subject,
      bodyText: draft.bodyText,
      bodyHtml: draft.bodyHtml,
      inReplyTo: draft.inReplyTo,
      attachmentPaths: draft.attachmentPaths,
    ),
  );
}
