import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class DesktopBackgroundMode extends ChangeNotifier {
  DesktopBackgroundMode({
    MethodChannel? channel,
    SharedPreferencesAsync? storage,
    bool? supported,
  }) : _channel = channel ?? const MethodChannel('com.vitta.pebble/window'),
       // Preserve the public storage injection name.
       // ignore: prefer_initializing_formals
       _storage = storage,
       supported =
           supported ??
           (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  static const _key = 'pebble-close-to-background';
  static const _startupKey = 'pebble-start-hidden-to-tray';

  final MethodChannel _channel;
  SharedPreferencesAsync? _storage;
  SharedPreferencesAsync get _preferences =>
      _storage ??= SharedPreferencesAsync();
  final bool supported;
  var enabled = false;
  var startHiddenToTray = false;
  var ready = false;
  var busy = false;
  var _startupHidden = false;
  var _startupCompleted = false;
  Future<void>? _initialization;

  Future<void> initialize() =>
      ready ? SynchronousFuture<void>(null) : _initialization ??= _load();

  Future<void> _load() async {
    if (!supported) {
      ready = true;
      return;
    }
    var startupAllowed = true;
    try {
      enabled = await _preferences.getBool(_key) ?? Platform.isMacOS;
      if (await _channel.invokeMethod<bool>(
            'setKeepRunningInBackground',
            enabled,
          ) !=
          true) {
        enabled = false;
        startupAllowed = false;
      }
    } catch (_) {
      enabled = false;
      startupAllowed = false;
    }
    try {
      startHiddenToTray = await _preferences.getBool(_startupKey) ?? false;
      _startupHidden = startHiddenToTray && startupAllowed;
    } catch (_) {
      startHiddenToTray = false;
    }
    ready = true;
    notifyListeners();
  }

  Future<void> completeStartup({bool showWindow = false}) async {
    if (!supported || _startupCompleted) return;
    _startupCompleted = true;
    await initialize();
    try {
      await _channel.invokeMethod<bool>(
        'completeStartupVisibility',
        _startupHidden && !showWindow,
      );
    } catch (_) {
      // Native startup timeouts show the window if this handshake cannot finish.
    }
  }

  Future<void> setStartHiddenToTray(bool value) async {
    if (!supported || busy || !ready) return;
    busy = true;
    notifyListeners();
    try {
      if (value &&
          await _channel.invokeMethod<bool>('canStartHiddenToTray') != true) {
        throw StateError('System tray unavailable');
      }
      await _preferences.setBool(_startupKey, value);
      startHiddenToTray = value;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> setEnabled(bool value) async {
    if (!supported || busy || !ready) return;
    busy = true;
    notifyListeners();
    try {
      await _saveCloseBehavior(value);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> _saveCloseBehavior(bool value) async {
    final previous = enabled;
    final applied = await _channel.invokeMethod<bool>(
      'setKeepRunningInBackground',
      value,
    );
    if (applied != true) throw StateError('Background mode unavailable');
    enabled = value;
    try {
      await _preferences.setBool(_key, value);
    } catch (_) {
      try {
        if (await _channel.invokeMethod<bool>(
              'setKeepRunningInBackground',
              previous,
            ) ==
            true) {
          enabled = previous;
        }
      } catch (_) {
        // Keep the last acknowledged native state if rollback is unavailable.
      }
      rethrow;
    }
  }

  Future<bool> importLegacyPreferenceIfAbsent(
    bool value, {
    bool? startHidden,
    bool Function()? isCurrent,
  }) async {
    if (!supported || !ready || busy) {
      throw StateError('Background mode unavailable');
    }
    busy = true;
    notifyListeners();
    try {
      final savedClose = await _preferences.getBool(_key);
      final savedStartup = startHidden == null
          ? null
          : await _preferences.getBool(_startupKey);
      if (isCurrent?.call() == false) throw StateError('Settings changed');
      final importStartup = startHidden != null && savedStartup == null;
      if (importStartup &&
          startHidden == true &&
          await _channel.invokeMethod<bool>('canStartHiddenToTray') != true) {
        throw StateError('System tray unavailable');
      }
      if (isCurrent?.call() == false) throw StateError('Settings changed');
      var imported = false;
      if (savedClose == null) {
        await _saveCloseBehavior(value);
        imported = true;
      }
      if (startHidden != null && savedStartup == null) {
        if (isCurrent?.call() == false) throw StateError('Settings changed');
        await _preferences.setBool(_startupKey, startHidden);
        startHiddenToTray = startHidden;
        imported = true;
      }
      return imported;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> setTrayMenuLabels({
    required String show,
    required String hide,
    required String quit,
  }) async {
    if (!supported) return;
    try {
      await _channel.invokeMethod<void>('setTrayMenuLabels', {
        'show': show,
        'hide': hide,
        'quit': quit,
      });
    } catch (_) {
      // Menu localization is cosmetic and must not affect mail behavior.
    }
  }

  Future<void> setTrayAttention(bool active) async {
    if (!supported) return;
    try {
      await _channel.invokeMethod<void>('setTrayAttention', active);
    } catch (_) {
      // Tray attention must not affect mail synchronization or notifications.
    }
  }
}

final desktopBackgroundMode = DesktopBackgroundMode();
