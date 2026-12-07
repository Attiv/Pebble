import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/legacy_compose_preferences.dart';

void main() {
  Map<String, Object?> valid() => {
    'format': legacyComposeExportFormat,
    'version': 1,
    'templates': [
      {
        'name': '中文',
        'subject': 'Subject',
        'bodyHtml': '<p><strong>Hi</strong></p>',
      },
    ],
    'signatures': {'work': '', 'other': 'Literal <b>text</b>'},
  };
  List<int> encode(Object value) => utf8.encode(jsonEncode(value));

  test('imports only the versioned content and preserves explicit empty signatures', () {
    final saved = parseLegacyComposePreferences(encode(valid()));
    expect(saved.templates.single.bodyHtml, '<p><strong>Hi</strong></p>');
    expect(saved.signatures['work'], '');
    expect(saved.signatures['other'], 'Literal <b>text</b>');
    expect(() => saved.signatures['work'] = 'changed', throwsUnsupportedError);
  });

  test('invalid types, bounds and header injection fail closed', () {
    for (final value in [
      valid()..['version'] = 1.0,
      valid()..['format'] = 'other',
      valid()..['extra'] = true,
      valid()..['signatures'] = {'work': 1},
      valid()..['signatures'] = {'work': '中' * (64 * 1024)},
      valid()
        ..['templates'] = [
          {
            'name': 'Name',
            'subject': 'Bad\r\nBcc: injected',
            'bodyHtml': '<p>Text</p>',
          },
        ],
    ]) {
      expect(
        () => parseLegacyComposePreferences(encode(value)),
        throwsFormatException,
      );
    }
    expect(() => parseLegacyComposePreferences([0xff]), throwsFormatException);
    expect(
      () => parseLegacyComposePreferences(
        List.filled(legacyComposeMaximumBytes + 1, 32),
      ),
      throwsFormatException,
    );
  });
}
