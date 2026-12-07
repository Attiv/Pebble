import 'dart:convert';

const legacyDesktopBehaviorExportFormat = 'pebble.desktop-behavior-preference';
const legacyDesktopBehaviorExportVersion = 3;
const legacyDesktopPreferenceImportMaximumBytes = 4096;

({bool keepRunningInBackground, bool? startHiddenToTray, bool? launchAtStartup})
parseLegacyDesktopBehavior(List<int> bytes) {
  if (bytes.length > legacyDesktopPreferenceImportMaximumBytes) {
    throw const FormatException('Desktop preference export is too large');
  }
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map<String, dynamic> ||
      decoded['format'] != legacyDesktopBehaviorExportFormat ||
      decoded['version'] is! int ||
      decoded['keepRunningInBackground'] is! bool) {
    throw const FormatException('Unsupported desktop preference export');
  }
  final version = decoded['version'];
  if (version == 1 && decoded.length == 3) {
    return (
      keepRunningInBackground: decoded['keepRunningInBackground'] as bool,
      startHiddenToTray: null,
      launchAtStartup: null,
    );
  }
  if (version == 2 &&
      decoded.length == 4 &&
      decoded['startHiddenToTray'] is bool) {
    return (
      keepRunningInBackground: decoded['keepRunningInBackground'] as bool,
      startHiddenToTray: decoded['startHiddenToTray'] as bool,
      launchAtStartup: null,
    );
  }
  if (version == legacyDesktopBehaviorExportVersion &&
      decoded.length == 5 &&
      decoded['startHiddenToTray'] is bool &&
      decoded['launchAtStartup'] is bool) {
    return (
      keepRunningInBackground: decoded['keepRunningInBackground'] as bool,
      startHiddenToTray: decoded['startHiddenToTray'] as bool,
      launchAtStartup: decoded['launchAtStartup'] as bool,
    );
  }
  throw const FormatException('Unsupported desktop preference export');
}
