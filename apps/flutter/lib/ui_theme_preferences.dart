import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'pebble_tokens.dart';

/// App-wide UI palette choice (A native / B warm), persisted in
/// SharedPreferences. The app root listens to this and applies
/// [PebbleColors.palette] before rebuilding the tree.
class UiThemePreferences extends ChangeNotifier {
  UiThemePreferences({SharedPreferencesAsync? storage})
    : _storage = storage ?? SharedPreferencesAsync() {
    unawaited(_load());
  }

  static const _key = 'pebble-ui-palette';

  final SharedPreferencesAsync _storage;
  PebblePalette _palette = PebblePalette.native;
  bool _busy = false;

  PebblePalette get palette => _palette;
  bool get busy => _busy;

  Future<void> _load() async {
    try {
      final value = await _storage.getString(_key);
      if (value == PebblePalette.warm.name) {
        _palette = PebblePalette.warm;
      }
    } catch (_) {
      // The native palette remains when storage is unavailable.
    }
    notifyListeners();
  }

  Future<void> setPalette(PebblePalette value) async {
    if (_busy || value == _palette) return;
    _busy = true;
    notifyListeners();
    try {
      await _storage.setString(_key, value.name);
      _palette = value;
    } catch (_) {
      // The current palette stays when the save fails.
    } finally {
      _busy = false;
      notifyListeners();
    }
  }
}
