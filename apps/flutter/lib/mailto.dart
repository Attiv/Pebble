import 'rust_api.dart';

typedef OpenMailtoDraft = Future<void> Function(
  ComposeDraft draft,
  bool Function() isCurrent,
);

/// Mirrors the existing client fields, preserving literal plus aliases and decoding once.
ComposeDraft? parseMailtoDraft(String value) {
  if (value.length > 64 * 1024 ||
      !value.toLowerCase().startsWith('mailto:') ||
      RegExp(r'[\x00-\x20\x7f\\\u202a-\u202e\u2066-\u2069]').hasMatch(value)) {
    return null;
  }
  try {
    final raw = value.substring(7);
    if (raw.startsWith('//') || raw.contains('#')) return null;
    final queryStart = raw.indexOf('?');
    final path = queryStart < 0 ? raw : raw.substring(0, queryStart);
    final query = queryStart < 0 ? '' : raw.substring(queryStart + 1);
    final headers = <String, List<String>>{};
    for (final part in query.split('&')) {
      if (part.isEmpty) continue;
      final equal = part.indexOf('=');
      final name = Uri.decodeComponent(
        equal < 0 ? part : part.substring(0, equal),
      ).trim().toLowerCase();
      if (!{'to', 'cc', 'bcc', 'subject', 'body'}.contains(name)) continue;
      final field = Uri.decodeComponent(
        equal < 0 ? '' : part.substring(equal + 1),
      );
      (headers[name] ??= []).add(field);
    }
    List<String> addresses(List<String> fields) {
      final seen = <String>{};
      return fields
          .expand((field) => field.split(RegExp('[,;]')))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty && seen.add(s.toLowerCase()))
          .toList(growable: false);
    }

    final to = addresses([Uri.decodeComponent(path), ...?headers['to']]);
    final cc = addresses(headers['cc'] ?? []);
    final bcc = addresses(headers['bcc'] ?? []);
    final subject = headers['subject']?.first ?? '';
    final body = headers['body']?.first ?? '';
    final headerControls = RegExp(
      r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]',
    );
    if (to.length + cc.length + bcc.length > 1000 ||
        subject.length > 16384 ||
        [subject, ...to, ...cc, ...bcc].any(headerControls.hasMatch) ||
        RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]').hasMatch(body) ||
        [...to, ...cc, ...bcc].any(
          (s) =>
              s.contains('\\') ||
              s.contains('/') ||
              !RegExp(r'^[^\s@<>]+@[^\s@<>]+$').hasMatch(s),
        )) {
      return null;
    }
    return ComposeDraft(
      to: List.unmodifiable(to),
      cc: List.unmodifiable(cc),
      bcc: List.unmodifiable(bcc),
      subject: subject,
      bodyText: body,
      attachments: const [],
    );
  } on FormatException {
    return null;
  } on ArgumentError {
    return null;
  }
}
