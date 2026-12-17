import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'pebble_tokens.dart';

enum UiLanguage {
  system(null),
  chinese(Locale('zh')),
  english(Locale('en'));

  const UiLanguage(this.locale);
  final Locale? locale;

  String label(bool zh) => switch (this) {
    system => zh ? '跟随系统' : 'System default',
    chinese => '简体中文',
    english => 'English',
  };
}

/// Device-wide appearance and language, independent of mailbox profiles.
class UiThemePreferences extends ChangeNotifier {
  UiThemePreferences({SharedPreferencesAsync? storage})
    : _storage = storage ?? SharedPreferencesAsync() {
    unawaited(_load());
  }

  static const _key = 'pebble-ui-palette';
  static const _languageKey = 'pebble-ui-language';

  final SharedPreferencesAsync _storage;
  PebblePalette _palette = PebblePalette.native;
  UiLanguage _language = UiLanguage.system;
  bool _busy = false;

  PebblePalette get palette => _palette;
  UiLanguage get language => _language;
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
    try {
      final code = await _storage.getString(_languageKey);
      if (!_busy && _language == UiLanguage.system) {
        _language = UiLanguage.values.firstWhere(
          (item) => item.locale?.languageCode == code,
          orElse: () => UiLanguage.system,
        );
      }
    } catch (_) {
      // Fall back to the system locale if preferences are unavailable.
    }
    notifyListeners();
  }

  Future<bool> setLanguage(UiLanguage value) async {
    if (value == _language) return true;
    if (_busy) return false;
    _busy = true;
    notifyListeners();
    try {
      final code = value.locale?.languageCode;
      if (code == null) {
        await _storage.remove(_languageKey);
      } else {
        await _storage.setString(_languageKey, code);
      }
      _language = value;
      return true;
    } catch (_) {
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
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
