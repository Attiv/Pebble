import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/legacy_desktop_preferences.dart';

void main() {
  List<int> document(Map<String, Object?> fields) =>
      utf8.encode(jsonEncode(fields));
  Map<String, Object?> valid() => {
    'format': legacyDesktopBehaviorExportFormat,
    'version': 2,
    'keepRunningInBackground': false,
    'startHiddenToTray': true,
  };

  test('v1 import leaves startup preference unspecified', () {
    final parsed = parseLegacyDesktopBehavior(
      document({
        'format': legacyDesktopBehaviorExportFormat,
        'version': 1,
        'keepRunningInBackground': true,
      }),
    );
    expect(parsed.keepRunningInBackground, isTrue);
    expect(parsed.startHiddenToTray, isNull);
    expect(parsed.launchAtStartup, isNull);
  });

  test('v3 carries the launch-at-startup choice', () {
    for (final autostart in [false, true]) {
      final parsed = parseLegacyDesktopBehavior(
        document({
          'format': legacyDesktopBehaviorExportFormat,
          'version': legacyDesktopBehaviorExportVersion,
          'keepRunningInBackground': true,
          'startHiddenToTray': false,
          'launchAtStartup': autostart,
        }),
      );
      expect(parsed.keepRunningInBackground, isTrue);
      expect(parsed.startHiddenToTray, isFalse);
      expect(parsed.launchAtStartup, autostart);
    }
  });

  test('v2 round-trips independent explicit false and true preferences', () {
    for (final close in [false, true]) {
      for (final hidden in [false, true]) {
        final parsed = parseLegacyDesktopBehavior(
          document(
            valid()
              ..['keepRunningInBackground'] = close
              ..['startHiddenToTray'] = hidden,
          ),
        );
        expect(parsed.keepRunningInBackground, close);
        expect(parsed.startHiddenToTray, hidden);
        expect(parsed.launchAtStartup, isNull);
      }
    }
  });

  test('unknown versions, extra fields and non-booleans fail closed', () {
    for (final invalid in [
      <String, Object?>{},
      valid()..['version'] = 3,
      valid()
        ..['version'] = 3
        ..['launchAtStartup'] = 'true',
      valid()..['version'] = 2.0,
      valid()..['startHiddenToTray'] = 'true',
      valid()..['keepRunningInBackground'] = 1,
      valid()..['format'] = 'other',
      valid()..['extra'] = true,
      valid()..remove('startHiddenToTray'),
      valid()..['version'] = 1,
    ]) {
      expect(
        () => parseLegacyDesktopBehavior(document(invalid)),
        throwsFormatException,
      );
    }
    expect(() => parseLegacyDesktopBehavior([0xff]), throwsFormatException);
    expect(
      () => parseLegacyDesktopBehavior(utf8.encode('[]')),
      throwsFormatException,
    );
    expect(
      () => parseLegacyDesktopBehavior(
        List<int>.filled(legacyDesktopPreferenceImportMaximumBytes + 1, 32),
      ),
      throwsFormatException,
    );
  });
}
