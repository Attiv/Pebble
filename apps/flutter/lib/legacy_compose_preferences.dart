import 'dart:convert';

const legacyComposeExportFormat = 'pebble.legacy-compose-preferences';
const legacyComposeMaximumBytes = 2 * 1024 * 1024;

typedef LegacyComposePreferences = ({
  List<({String name, String subject, String bodyHtml})> templates,
  Map<String, String> signatures,
});

LegacyComposePreferences parseLegacyComposePreferences(List<int> bytes) {
  if (bytes.length > legacyComposeMaximumBytes) {
    throw const FormatException('Compose preference export is too large');
  }
  final value = jsonDecode(utf8.decode(bytes));
  if (value is! Map<String, dynamic> ||
      value.length != 4 ||
      value['format'] != legacyComposeExportFormat ||
      value['version'] != 1 ||
      value['version'] is! int ||
      value['templates'] is! List ||
      value['signatures'] is! Map<String, dynamic>) {
    throw const FormatException('Unsupported compose preference export');
  }
  final templates = value['templates'] as List;
  final signatures = value['signatures'] as Map<String, dynamic>;
  if (templates.length > 100 || signatures.length > 100) {
    throw const FormatException('Too many compose preferences');
  }
  bool bounded(Object? text, int maximum, {bool controls = true}) =>
      text is String &&
      utf8.encode(text).length <= maximum &&
      (controls ||
          !text.runes.any((c) => c < 32 || c == 127 || (c >= 128 && c <= 159)));
  final parsed = <({String name, String subject, String bodyHtml})>[];
  for (final template in templates) {
    if (template is! Map<String, dynamic> ||
        template.length != 3 ||
        !bounded(template['name'], 1024, controls: false) ||
        (template['name'] as String).trim().isEmpty ||
        (template['name'] as String).runes.length > 256 ||
        !bounded(template['subject'], 16384, controls: false) ||
        !bounded(template['bodyHtml'], 1024 * 1024)) {
      throw const FormatException('Invalid legacy template');
    }
    parsed.add((
      name: template['name'] as String,
      subject: template['subject'] as String,
      bodyHtml: template['bodyHtml'] as String,
    ));
  }
  for (final entry in signatures.entries) {
    if (entry.key.isEmpty ||
        !bounded(entry.key, 512, controls: false) ||
        !bounded(entry.value, 64 * 1024)) {
      throw const FormatException('Invalid legacy signature');
    }
  }
  return (
    templates: List.unmodifiable(parsed),
    signatures: Map.unmodifiable(signatures.cast<String, String>()),
  );
}
