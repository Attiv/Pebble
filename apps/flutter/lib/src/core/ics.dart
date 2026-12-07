/// A deliberately small iCalendar reader for meeting
/// invitations; port of crates/pebble-mail/src/ics.rs. Only
/// the first VEVENT is read; recurrence stays a raw string.
library;

class CalendarTime {
  const CalendarTime({
    required this.utcEpoch,
    required this.tzid,
    required this.local,
    required this.dateOnly,
  });

  final int? utcEpoch;
  final String? tzid;
  final String local;
  final bool dateOnly;
}

class CalendarInvite {
  String? method;
  String? uid;
  String? summary;
  String? location;
  String? description;
  String? organizerName;
  String? organizerEmail;
  CalendarTime? start;
  CalendarTime? end;
  String? status;
  int? sequence;
  String? recurrence;

  bool get isCancelled => method == 'CANCEL' || status == 'CANCELLED';
  bool get isAllDay => start?.dateOnly ?? false;
}

List<String> _unfold(String content) {
  final lines = <String>[];
  for (final raw in content.split('\n')) {
    var line = raw;
    if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
    if ((line.startsWith(' ') || line.startsWith('\t')) && lines.isNotEmpty) {
      lines[lines.length - 1] = lines.last + line.substring(1);
      continue;
    }
    lines.add(line);
  }
  return lines;
}

List<String> _splitUnquoted(String input, String separator) {
  final parts = <String>[];
  var start = 0;
  var quoted = false;
  for (var i = 0; i < input.length; i++) {
    final c = input[i];
    if (c == '"') {
      quoted = !quoted;
    } else if (c == separator && !quoted) {
      parts.add(input.substring(start, i));
      start = i + 1;
    }
  }
  parts.add(input.substring(start));
  return parts;
}

String _unescape(String value) {
  final out = StringBuffer();
  final chars = value.runes.toList();
  var i = 0;
  while (i < chars.length) {
    final ch = chars[i];
    if (ch != 92) {
      out.writeCharCode(ch);
      i++;
      continue;
    }
    i++;
    if (i >= chars.length) break;
    final next = chars[i];
    i++;
    if (next == 0x6e || next == 0x4e) {
      out.write('\n');
    } else {
      out.writeCharCode(next);
    }
  }
  return out.toString();
}

String _stripMailto(String value) {
  final trimmed = value.trim();
  if (trimmed.length >= 7 &&
      trimmed.substring(0, 7).toLowerCase() == 'mailto:') {
    return trimmed.substring(7);
  }
  return trimmed;
}

class _Property {
  _Property(this.name, this.params, this.value);

  final String name;
  final List<(String, String)> params;
  final String value;

  String? param(String name) {
    for (final (key, value) in params) {
      if (key.toLowerCase() == name.toLowerCase()) return _unescape(value);
    }
    return null;
  }

  static _Property? parse(String line) {
    var quoted = false;
    int? splitAt;
    for (var i = 0; i < line.length; i++) {
      final c = line[i];
      if (c == '"') {
        quoted = !quoted;
      } else if (c == ':' && !quoted) {
        splitAt = i;
        break;
      }
    }
    if (splitAt == null) return null;
    final head = line.substring(0, splitAt);
    final value = line.substring(splitAt + 1);
    final segments = _splitUnquoted(head, ';');
    var name = segments.first.trim().toUpperCase();
    if (name.isEmpty) return null;
    name = name.split('.').last;
    final params = <(String, String)>[];
    for (final segment in segments.skip(1)) {
      final eq = segment.indexOf('=');
      if (eq < 0) continue;
      final key = segment.substring(0, eq).trim().toUpperCase();
      var raw = segment.substring(eq + 1).trim();
      if (raw.length >= 2 && raw.startsWith('"') && raw.endsWith('"')) {
        raw = raw.substring(1, raw.length - 1);
      }
      params.add((key, raw));
    }
    return _Property(name, params, value);
  }
}

int? _field(String input, int offset, int width) {
  if (offset + width > input.length) return null;
  return int.tryParse(input.substring(offset, offset + width));
}

int daysFromCivil(int year, int month, int day) {
  final y = month <= 2 ? year - 1 : year;
  final era = (y >= 0 ? y : y - 399) ~/ 400;
  final yearOfEra = y - era * 400;
  final shiftedMonth = (month + 9) % 12;
  final dayOfYear = (153 * shiftedMonth + 2) ~/ 5 + day - 1;
  final dayOfEra =
      yearOfEra * 365 + yearOfEra ~/ 4 - yearOfEra ~/ 100 + dayOfYear;
  return era * 146097 + dayOfEra - 719468;
}

String _pad(int value, int width) => value.toString().padLeft(width, '0');

CalendarTime? _parseTime(_Property property) {
  final raw = property.value.trim();
  final tzidRaw = property.param('TZID');
  final tzid = (tzidRaw != null && tzidRaw.isNotEmpty) ? tzidRaw : null;
  if (raw.length == 8 && raw.runes.every((r) => r >= 0x30 && r <= 0x39)) {
    final year = _field(raw, 0, 4);
    final month = _field(raw, 4, 2);
    final day = _field(raw, 6, 2);
    if (year == null || month == null || day == null) return null;
    return CalendarTime(
      utcEpoch: null,
      tzid: tzid,
      local: '${_pad(year, 4)}-${_pad(month, 2)}-${_pad(day, 2)}',
      dateOnly: true,
    );
  }
  var body = raw;
  var utc = false;
  if (body.endsWith('Z') || body.endsWith('z')) {
    body = body.substring(0, body.length - 1);
    utc = true;
  }
  var tIndex = body.indexOf('T');
  if (tIndex < 0) tIndex = body.indexOf('t');
  if (tIndex < 0) return null;
  final date = body.substring(0, tIndex);
  final time = body.substring(tIndex + 1);
  if (date.length != 8 || time.length < 6) return null;
  final year = _field(date, 0, 4);
  final month = _field(date, 4, 2);
  final day = _field(date, 6, 2);
  final hour = _field(time, 0, 2);
  final minute = _field(time, 2, 2);
  final second = _field(time, 4, 2);
  if (year == null ||
      month == null ||
      day == null ||
      hour == null ||
      minute == null ||
      second == null) {
    return null;
  }
  final utcEpoch = utc
      ? daysFromCivil(year, month, day) * 86400 +
          hour * 3600 +
          minute * 60 +
          second
      : null;
  return CalendarTime(
    utcEpoch: utcEpoch,
    tzid: tzid,
    local:
        '${_pad(year, 4)}-${_pad(month, 2)}-${_pad(day, 2)}T${_pad(hour, 2)}:${_pad(minute, 2)}:${_pad(second, 2)}',
    dateOnly: false,
  );
}

/// Parse the first VEVENT in an iCalendar payload; null when
/// the payload holds no event.
CalendarInvite? parseInvite(String content) {
  final lines = _unfold(content);
  String? method;
  var insideEvent = false;
  var sawEvent = false;
  final invite = CalendarInvite();
  for (final line in lines) {
    final property = _Property.parse(line);
    if (property == null) continue;
    if (property.name == 'BEGIN' && !insideEvent) {
      if (property.value.toLowerCase() == 'vevent') {
        insideEvent = true;
        sawEvent = true;
      }
      continue;
    }
    if (property.name == 'END' && insideEvent) {
      if (property.value.toLowerCase() == 'vevent') break;
      continue;
    }
    if (property.name == 'METHOD' && !insideEvent) {
      method = property.value.trim().toUpperCase();
      continue;
    }
    if (!insideEvent) continue;
    switch (property.name) {
      case 'UID':
        invite.uid = _unescape(property.value.trim());
      case 'SUMMARY':
        invite.summary = _unescape(property.value.trim());
      case 'LOCATION':
        invite.location = _unescape(property.value.trim());
      case 'DESCRIPTION':
        invite.description = _unescape(property.value.trim());
      case 'STATUS':
        invite.status = property.value.trim().toUpperCase();
      case 'SEQUENCE':
        invite.sequence = int.tryParse(property.value.trim());
      case 'RRULE':
        invite.recurrence = property.value.trim();
      case 'DTSTART':
        invite.start = _parseTime(property);
      case 'DTEND':
        invite.end = _parseTime(property);
      case 'ORGANIZER':
        final address = _stripMailto(property.value.trim());
        if (address.isNotEmpty) invite.organizerEmail = address;
        final cn = property.param('CN');
        invite.organizerName = (cn != null && cn.isNotEmpty) ? cn : null;
    }
  }
  if (!sawEvent) return null;
  invite.method = method;
  return invite;
}
