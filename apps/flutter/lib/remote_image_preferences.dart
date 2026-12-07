import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum RemoteImagePreferenceStatus {
  loading,
  ready,
  saving,
  saved,
  loadError,
  saveError,
}

/// Whether remote images load automatically for every message
/// (the load-once privacy mode applied by default). Trackers are
/// still stripped; only the per-message confirmation goes away.
class RemoteImagePreferences extends ChangeNotifier {
  RemoteImagePreferences({
    required this.profileDirectory,
    SharedPreferencesAsync? storage,
  }) : _storage = storage ?? SharedPreferencesAsync() {
    _load();
  }

  final Future<String> Function() profileDirectory;
  final SharedPreferencesAsync _storage;
  String? _key;
  var _disposed = false;
  var _alwaysLoad = false;
  var _status = RemoteImagePreferenceStatus.loading;

  bool get alwaysLoad => _alwaysLoad;
  RemoteImagePreferenceStatus get status => _status;
  bool get busy =>
      _status == RemoteImagePreferenceStatus.loading ||
      _status == RemoteImagePreferenceStatus.saving;

  Future<void> _load() async {
    _status = RemoteImagePreferenceStatus.loading;
    notifyListeners();
    try {
      final profile = await profileDirectory();
      if (_disposed) return;
      final canonical = await Directory(profile).resolveSymbolicLinks();
      if (_disposed) return;
      final key = 'pebble-remote-images:${Uri.encodeComponent(canonical)}';
      final stored = await _storage.getBool(key);
      if (_disposed) return;
      _key = key;
      _alwaysLoad = stored ?? false;
      _status = RemoteImagePreferenceStatus.ready;
    } catch (_) {
      if (_disposed) return;
      _status = RemoteImagePreferenceStatus.loadError;
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> setAlwaysLoad(bool value) async {
    if (_disposed || busy || value == _alwaysLoad) return;
    _alwaysLoad = value;
    final key = _key;
    if (key == null) {
      notifyListeners();
      return;
    }
    _status = RemoteImagePreferenceStatus.saving;
    notifyListeners();
    try {
      await _storage.setBool(key, value);
      if (_disposed) return;
      _status = RemoteImagePreferenceStatus.saved;
    } catch (_) {
      if (_disposed) return;
      _status = RemoteImagePreferenceStatus.saveError;
    }
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
