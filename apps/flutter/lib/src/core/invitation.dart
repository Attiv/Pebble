/// Meeting-invitation inspection over a parsed MIME message;
/// port of crates/pebble-mail/src/invitation.rs. The Rust code
/// walks mail-parser parts of the original bytes; the Dart
/// port walks enough_mail parts of the fetched message
/// (enough_mail cannot return unparsed bytes), which preserves
/// the observable diagnostics and payload extraction.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:enough_mail/enough_mail.dart';

import 'raw_message.dart';

const maxInvitationEvents = 10;
const maxInvitationFieldChars = 512;

class InvitationEventTiming {
  String? start;
  String? end;
  String? duration;

  Map<String, dynamic> toJson() => {
        'start': start,
        'end': end,
        'duration': duration,
      };
}

class InvitationDiagnostic {
  List<String> mimeTypes = [];
  int calendarParts = 0;
  List<String> methods = [];
  List<InvitationEventTiming> events = [];
  bool hasOutlookLink = false;
  bool hasTnef = false;
  bool incomplete = false;

  Map<String, dynamic> toJson() => {
        'mime_types': mimeTypes,
        'calendar_parts': calendarParts,
        'methods': methods,
        'events': [for (final event in events) event.toJson()],
        'has_outlook_link': hasOutlookLink,
        'has_tnef': hasTnef,
        'incomplete': incomplete,
      };
}

String _stripAngleBrackets(String value) {
  var out = value.trim();
  if (out.startsWith('<')) out = out.substring(1);
  if (out.endsWith('>')) out = out.substring(0, out.length - 1);
  return out;
}

void _checkIdentity(MimeMessage message, String? expectedMessageId) {
  if (expectedMessageId == null) return;
  final actual = message.getHeaderValue('message-id');
  final actualStripped = actual == null ? null : _stripAngleBrackets(actual);
  if (actualStripped != _stripAngleBrackets(expectedMessageId)) {
    throw MailValidationError(
        'Message identity changed; sync this mailbox and retry');
  }
}

String _partMimeType(MimePart part) {
  try {
    return part.mediaType.text.toLowerCase();
  } catch (_) {
    return 'text/plain';
  }
}

String? _partFileName(MimePart part) {
  try {
    return part.decodeFileName();
  } catch (_) {
    return null;
  }
}

bool _isCalendarPart(MimePart part) {
  final mime = _partMimeType(part);
  if (mime == 'text/calendar' ||
      mime == 'application/ics' ||
      mime == 'application/icalendar') {
    return true;
  }
  final name = _partFileName(part);
  return name != null && name.toLowerCase().endsWith('.ics');
}

bool _isNestedMessage(MimePart part) => _partMimeType(part) == 'message/rfc822';

/// Decodes a part's text content; null when it cannot be read
/// as text. Sets [onEncodingProblem] when decoding fails.
String? _partText(MimePart part, void Function() onEncodingProblem) {
  // Text parts go through decodeContentText: decodeContentBinary
  // drops line breaks for text/* parts in enough_mail, which
  // would destroy the iCalendar line structure.
  if (_partMimeType(part).startsWith('text/')) {
    try {
      final text = part.decodeContentText();
      if (text != null) return text;
    } catch (_) {
      onEncodingProblem();
    }
  }
  final Uint8List bytes;
  try {
    final decoded = part.decodeContentBinary();
    if (decoded == null) return null;
    bytes = decoded;
  } catch (_) {
    onEncodingProblem();
    return null;
  }
  var charset = 'utf-8';
  try {
    final contentType = part.getHeaderValue('content-type') ?? '';
    final match = RegExp(r'charset="?([a-zA-Z0-9_-]+)"?')
        .firstMatch(contentType.toLowerCase());
    if (match != null) charset = match.group(1)!;
  } catch (_) {}
  try {
    if (charset == 'iso-8859-1' || charset == 'latin1' || charset == 'latin-1') {
      return latin1.decode(bytes);
    }
    return utf8.decode(bytes);
  } catch (_) {
    // Unknown or mismatched charsets fall back to latin1 (which
    // never fails) and are reported as encoding problems, the
    // closest equivalent of mail-parser's is_encoding_problem.
    onEncodingProblem();
    return latin1.decode(bytes);
  }
}

Iterable<MimePart> _walkParts(MimeMessage message) sync* {
  // The message itself is the first part: for a single-part
  // message, enough_mail leaves the part list to the root,
  // which carries the content (mail-parser counts it too).
  yield* _walkPart(message);
}

Iterable<MimePart> _walkPart(MimePart part) sync* {
  yield part;
  if (_isNestedMessage(part)) return;
  List<MimePart> children;
  try {
    children = part.parts ?? const [];
  } catch (_) {
    children = const [];
  }
  for (final child in children) {
    yield* _walkPart(child);
  }
}

/// The original iCalendar payload of the first calendar part.
String? calendarPayload(MimeMessage message, String? expectedMessageId) {
  _checkIdentity(message, expectedMessageId);
  for (final part in _walkParts(message)) {
    if (!_isCalendarPart(part) || _isNestedMessage(part)) continue;
    var encodingProblem = false;
    final text = _partText(part, () => encodingProblem = true);
    if (encodingProblem) {
      throw MailValidationError('Calendar payload could not be decoded');
    }
    if (text == null) {
      throw MailValidationError('Calendar payload is not readable text');
    }
    return text;
  }
  return null;
}

String _boundedField(String value, InvitationDiagnostic report) {
  final runes = value.runes;
  if (runes.length <= maxInvitationFieldChars) return value;
  report.incomplete = true;
  return String.fromCharCodes(runes.take(maxInvitationFieldChars));
}

/// Inspect decoded MIME parts locally, without returning mail
/// bodies, addresses or meeting links.
InvitationDiagnostic inspectMeetingInvitation(
  MimeMessage message,
  String? expectedMessageId,
) {
  _checkIdentity(message, expectedMessageId);
  final report = InvitationDiagnostic();
  final mimeTypes = <String>{};
  for (final part in _walkParts(message)) {
    final mime = _partMimeType(part);
    final label = _boundedField(mime, report);
    if (mimeTypes.length < 32 || mimeTypes.contains(label)) {
      mimeTypes.add(label);
    } else {
      report.incomplete = true;
    }
    if (_isNestedMessage(part)) report.incomplete = true;
    final fileName = _partFileName(part);
    if (mime == 'application/ms-tnef' ||
        mime == 'application/vnd.ms-tnef' ||
        (fileName != null && fileName.toLowerCase() == 'winmail.dat')) {
      report.hasTnef = true;
    }
    if (mime.startsWith('text/')) {
      var encodingProblem = false;
      final text = _partText(part, () => encodingProblem = true);
      if (encodingProblem) report.incomplete = true;
      if (text != null && (mime == 'text/plain' || mime == 'text/html')) {
        final lower = text.toLowerCase();
        if (lower.contains('outlook.office365.com/owa/') ||
            lower.contains('outlook.office.com/owa/')) {
          report.hasOutlookLink = true;
        }
      }
      if (_isCalendarPart(part)) {
        report.calendarParts++;
        if (text != null) {
          _inspectCalendar(text, report);
        } else {
          report.incomplete = true;
        }
      }
    } else if (_isCalendarPart(part)) {
      report.calendarParts++;
      var encodingProblem = false;
      final text = _partText(part, () => encodingProblem = true);
      if (encodingProblem) report.incomplete = true;
      if (text != null) {
        _inspectCalendar(text, report);
      } else {
        report.incomplete = true;
      }
    }
  }
  report.mimeTypes = mimeTypes.toList()..sort();
  report.incomplete = report.incomplete || report.hasTnef;
  return report;
}

void _inspectCalendar(String text, InvitationDiagnostic report) {
  final rawLines = text.split('\n');
  final lines = <String>[];
  for (final raw0 in rawLines) {
    final raw =
        raw0.endsWith('\r') ? raw0.substring(0, raw0.length - 1) : raw0;
    if ((raw.startsWith(' ') || raw.startsWith('\t')) && lines.isNotEmpty) {
      lines[lines.length - 1] = lines.last + raw.substring(1);
    } else {
      lines.add(raw);
    }
  }
  var inCalendar = false;
  var sawCalendarBegin = false;
  var sawCalendarEnd = false;
  InvitationEventTiming? event;
  var nestedDepth = 0;
  for (final line in lines) {
    final colon = line.indexOf(':');
    if (colon < 0) continue;
    final property = line.substring(0, colon);
    final value = line.substring(colon + 1);
    final name = property.split(';').first;
    if (name.toLowerCase() == 'begin') {
      if (value.toLowerCase() == 'vcalendar') {
        inCalendar = true;
        sawCalendarBegin = true;
      } else if (inCalendar &&
          event == null &&
          value.toLowerCase() == 'vevent') {
        event = InvitationEventTiming();
      } else if (event != null) {
        nestedDepth++;
      }
    } else if (name.toLowerCase() == 'end') {
      if (nestedDepth > 0) {
        nestedDepth--;
      } else if (value.toLowerCase() == 'vevent') {
        if (event != null) {
          if (report.events.length < maxInvitationEvents) {
            report.events.add(event);
          } else {
            report.incomplete = true;
          }
          event = null;
        }
      } else if (value.toLowerCase() == 'vcalendar') {
        sawCalendarEnd = true;
        inCalendar = false;
      }
    } else if (inCalendar && nestedDepth == 0) {
      if (event != null) {
        if (name.toLowerCase() == 'dtstart') {
          event.start = _boundedField(line, report);
        } else if (name.toLowerCase() == 'dtend') {
          event.end = _boundedField(line, report);
        } else if (name.toLowerCase() == 'duration') {
          event.duration = _boundedField(line, report);
        }
      } else if (name.toLowerCase() == 'method') {
        if (report.methods.length < 10) {
          report.methods.add(_boundedField(value, report));
        } else {
          report.incomplete = true;
        }
      }
    }
  }
  report.incomplete = report.incomplete ||
      !sawCalendarBegin ||
      !sawCalendarEnd ||
      event != null ||
      inCalendar;
}
