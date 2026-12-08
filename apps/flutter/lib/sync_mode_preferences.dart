import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

enum RealtimeMode { realtime, balanced, battery, manual }

enum SyncModePreferenceStatus {
  ready,
  loading,
  saving,
  saved,
  loadError,
  saveError,
}

const legacySyncModeExportFormat = 'pebble.sync-mode-preference';
const legacySyncModeExportVersion = 1;
const legacySyncModeImportMaximumBytes = 4096;

RealtimeMode parseLegacySyncModeExport(List<int> bytes) {
  if (bytes.length > legacySyncModeImportMaximumBytes) {
    throw const FormatException('Sync mode export is too large');
  }
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map<String, dynamic> ||
      decoded.length != 3 ||
      decoded['format'] != legacySyncModeExportFormat ||
      decoded['version'] != legacySyncModeExportVersion) {
    throw const FormatException('Unsupported sync mode export');
  }
  final modeName = decoded['mode'];
  for (final mode in RealtimeMode.values) {
    if (mode.name == modeName) return mode;
  }
  throw const FormatException('Invalid sync mode export');
}

class SyncModePreferences {
  SyncModePreferences({SharedPreferencesAsync? storage})
    : _storage = storage ?? SharedPreferencesAsync();

  final SharedPreferencesAsync _storage;

  Future<String> _key(
    String profileDirectory, [
    String prefix = 'pebble-sync-mode',
  ]) async {
    if (profileDirectory.trim().isEmpty) {
      throw StateError('Profile unavailable');
    }
    final canonical = await Directory(profileDirectory).resolveSymbolicLinks();
    if (!await Directory(canonical).exists()) {
      throw StateError('Profile unavailable');
    }
    return '$prefix:${Uri.encodeComponent(canonical)}';
  }

  /// 读取通知偏好；`null` 表示此资料库从未做过选择（2026-12-08）。
  Future<bool?> loadNotificationsPreference(String profileDirectory) async {
    return _storage.getBool(
      await _key(profileDirectory, 'pebble-notifications'),
    );
  }

  Future<bool> loadNotificationsEnabled(String profileDirectory) async {
    return await loadNotificationsPreference(profileDirectory) ?? false;
  }

  Future<void> saveNotificationsEnabled(
    String profileDirectory,
    bool enabled,
  ) async {
    await _storage.setBool(
      await _key(profileDirectory, 'pebble-notifications'),
      enabled,
    );
  }

  Future<RealtimeMode> load(String profileDirectory) async {
    final stored = await _storage.getString(await _key(profileDirectory));
    if (stored == null) return RealtimeMode.balanced;
    final mode = RealtimeMode.values
        .where((mode) => mode.name == stored)
        .firstOrNull;
    if (mode == null) throw StateError('Saved sync mode is unavailable');
    return mode;
  }

  Future<void> save(
    String profileDirectory,
    RealtimeMode mode, {
    required bool Function() isCurrent,
  }) async {
    final key = await _key(profileDirectory);
    if (!isCurrent()) throw StateError('The editing session changed');
    await _storage.setString(key, mode.name);
  }

  Future<bool> importIfAbsent(
    String profileDirectory,
    RealtimeMode mode, {
    required bool Function() isCurrent,
  }) async {
    final key = await _key(profileDirectory);
    if (!isCurrent()) throw StateError('The editing session changed');
    if (await _storage.getString(key) != null) return false;
    if (!isCurrent()) throw StateError('The editing session changed');
    await _storage.setString(key, mode.name);
    return true;
  }
}
