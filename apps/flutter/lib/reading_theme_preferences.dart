import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'message_reading_theme.dart';

enum ReadingThemePreferenceStatus {
  loading,
  ready,
  saving,
  saved,
  loadError,
  saveError,
}

class ReadingThemePreferences extends ChangeNotifier {
  ReadingThemePreferences({
    required this.profileDirectory,
    SharedPreferencesAsync? storage,
  }) : _storage = storage ?? SharedPreferencesAsync() {
    _load();
  }

  final Future<String> Function() profileDirectory;
  final SharedPreferencesAsync _storage;
  String? _key;
  var _disposed = false;
  var _theme = MessageReadingTheme.card;
  var _status = ReadingThemePreferenceStatus.loading;

  MessageReadingTheme get theme => _theme;
  ReadingThemePreferenceStatus get status => _status;
  bool get busy =>
      _status == ReadingThemePreferenceStatus.loading ||
      _status == ReadingThemePreferenceStatus.saving;

  Future<void> _load() async {
    _status = ReadingThemePreferenceStatus.loading;
    notifyListeners();
    try {
      final profile = await profileDirectory();
      if (_disposed) return;
      final canonical = await Directory(profile).resolveSymbolicLinks();
      if (_disposed) return;
      final key = 'pebble-message-theme:${Uri.encodeComponent(canonical)}';
      final stored = await _storage.getString(key);
      if (_disposed) return;
      _key = key;
      _theme =
          MessageReadingTheme.values
              .where((theme) => theme.name == stored)
              .firstOrNull ??
          MessageReadingTheme.card;
      _status = ReadingThemePreferenceStatus.ready;
    } catch (_) {
      if (_disposed) return;
      _status = ReadingThemePreferenceStatus.loadError;
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> select(MessageReadingTheme theme) async {
    if (_disposed ||
        busy ||
        (theme == _theme &&
            _status != ReadingThemePreferenceStatus.saveError)) {
      return;
    }
    _theme = theme;
    final key = _key;
    if (key == null) {
      notifyListeners();
      return;
    }
    _status = ReadingThemePreferenceStatus.saving;
    notifyListeners();
    try {
      await _storage.setString(key, theme.name);
      if (_disposed) return;
      _status = ReadingThemePreferenceStatus.saved;
    } catch (_) {
      if (_disposed) return;
      _status = ReadingThemePreferenceStatus.saveError;
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> retry() async {
    if (_disposed || busy) return;
    if (_status == ReadingThemePreferenceStatus.loadError) {
      await _load();
    } else if (_status == ReadingThemePreferenceStatus.saveError) {
      await select(_theme);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
