import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

const maximumBackgroundImageBytes = 10 * 1024 * 1024;

enum BackgroundImageFit { cover, contain, repeat }

enum BackgroundImagePreferenceStatus {
  loading,
  ready,
  saving,
  loadError,
  saveError,
}

@immutable
class BackgroundImageSettings {
  const BackgroundImageSettings({
    required this.path,
    required this.filename,
    this.fit = BackgroundImageFit.cover,
    this.opacity = 0.35,
  });

  final String path;
  final String filename;
  final BackgroundImageFit fit;
  final double opacity;

  BackgroundImageSettings copyWith({
    BackgroundImageFit? fit,
    double? opacity,
  }) => BackgroundImageSettings(
    path: path,
    filename: filename,
    fit: fit ?? this.fit,
    opacity: _clampOpacity(opacity ?? this.opacity),
  );

  Map<String, Object?> toJson() => {
    'path': path,
    'filename': filename,
    'fit': fit.name,
    'opacity': opacity,
  };

  static BackgroundImageSettings? fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value['path'] is! String ||
        value['filename'] is! String ||
        value['opacity'] is! num) {
      return null;
    }
    final fitName = value['fit'];
    final fit = BackgroundImageFit.values
        .where((candidate) => candidate.name == fitName)
        .firstOrNull;
    return BackgroundImageSettings(
      path: value['path'] as String,
      filename: value['filename'] as String,
      fit: fit ?? BackgroundImageFit.cover,
      opacity: _clampOpacity((value['opacity'] as num).toDouble()),
    );
  }
}

double _clampOpacity(double value) =>
    value.isFinite ? value.clamp(0.05, 1.0).toDouble() : 0.35;

class BackgroundImagePreferences extends ChangeNotifier {
  BackgroundImagePreferences({
    required this.profileDirectory,
    SharedPreferencesAsync? storage,
  }) : _storage = storage ?? SharedPreferencesAsync() {
    _loading = _load();
  }

  final Future<String> Function() profileDirectory;
  final SharedPreferencesAsync _storage;
  late Future<void> _loading;
  String? _profile;
  String? _key;
  BackgroundImageSettings? _image;
  var _status = BackgroundImagePreferenceStatus.loading;
  var _disposed = false;

  BackgroundImageSettings? get image => _image;
  BackgroundImagePreferenceStatus get status => _status;
  bool get busy =>
      _status == BackgroundImagePreferenceStatus.loading ||
      _status == BackgroundImagePreferenceStatus.saving;
  Future<void> get ready => _loading;

  Future<String> _canonicalProfile() async =>
      Directory(await profileDirectory()).resolveSymbolicLinks();

  Future<void> _load() async {
    _status = BackgroundImagePreferenceStatus.loading;
    notifyListeners();
    try {
      final profile = await _canonicalProfile();
      if (_disposed) return;
      final key = 'pebble-background-image:${Uri.encodeComponent(profile)}';
      final stored = await _storage.getString(key);
      if (_disposed) return;
      _profile = profile;
      _key = key;
      BackgroundImageSettings? parsed;
      if (stored != null) {
        try {
          parsed = BackgroundImageSettings.fromJson(jsonDecode(stored));
        } catch (_) {
          parsed = null;
        }
      }
      _image = parsed != null && await _isStoredImage(profile, parsed.path)
          ? parsed
          : null;
      _status = BackgroundImagePreferenceStatus.ready;
    } catch (_) {
      if (_disposed) return;
      _image = null;
      _status = BackgroundImagePreferenceStatus.loadError;
    }
    if (!_disposed) notifyListeners();
  }

  Future<bool> isCurrentProfile(String profile) async {
    if (_disposed) return false;
    try {
      return await _canonicalProfile() == profile &&
          !_disposed &&
          _profile == profile;
    } catch (_) {
      return false;
    }
  }

  Future<void> setImage({
    required String profileDirectory,
    required String path,
    required String filename,
  }) async {
    if (_disposed ||
        busy ||
        _profile != await Directory(profileDirectory).resolveSymbolicLinks()) {
      throw StateError('Appearance settings are unavailable');
    }
    if (!await _isStoredImage(_profile!, path)) {
      throw StateError('Background image is unavailable');
    }
    final current = _image;
    _image = BackgroundImageSettings(
      path: path,
      filename: filename,
      fit: current?.fit ?? BackgroundImageFit.cover,
      opacity: current?.opacity ?? 0.35,
    );
    await _save();
  }

  Future<void> setFit(BackgroundImageFit fit) async {
    if (_disposed || busy || _image == null) return;
    _image = _image!.copyWith(fit: fit);
    await _save();
  }

  void previewOpacity(double opacity) {
    if (_disposed || _image == null) return;
    _image = _image!.copyWith(opacity: opacity);
    notifyListeners();
  }

  Future<void> savePreviewedOpacity() async {
    if (_disposed || busy || _image == null) return;
    await _save();
  }

  Future<void> clearImage(String profileDirectory) async {
    if (_disposed ||
        busy ||
        _profile != await Directory(profileDirectory).resolveSymbolicLinks()) {
      throw StateError('Appearance settings are unavailable');
    }
    _image = null;
    await _save();
  }

  Future<void> retry() async {
    if (_disposed || busy) return;
    if (_status == BackgroundImagePreferenceStatus.loadError) {
      _loading = _load();
      await _loading;
    } else if (_status == BackgroundImagePreferenceStatus.saveError) {
      await _save();
    }
  }

  Future<void> _save() async {
    final key = _key;
    if (key == null) {
      _status = BackgroundImagePreferenceStatus.saveError;
      if (!_disposed) notifyListeners();
      return;
    }
    _status = BackgroundImagePreferenceStatus.saving;
    notifyListeners();
    try {
      final image = _image;
      if (image == null) {
        await _storage.remove(key);
      } else {
        await _storage.setString(key, jsonEncode(image.toJson()));
      }
      if (_disposed) return;
      _status = BackgroundImagePreferenceStatus.ready;
    } catch (_) {
      if (_disposed) return;
      _status = BackgroundImagePreferenceStatus.saveError;
    }
    if (!_disposed) notifyListeners();
  }

  Future<bool> _isStoredImage(String profile, String path) async {
    try {
      final absolute = Platform.isWindows
          ? RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path) || path.startsWith(r'\\')
          : path.startsWith('/');
      if (!absolute) return false;
      final root = await Directory(profile).resolveSymbolicLinks();
      final backgrounds = await Directory(
        '$root${Platform.pathSeparator}backgrounds',
      ).resolveSymbolicLinks();
      final expected = '$root${Platform.pathSeparator}backgrounds';
      if (backgrounds != expected) return false;
      final resolved = await File(path).resolveSymbolicLinks();
      if (!resolved.startsWith('$backgrounds${Platform.pathSeparator}')) {
        return false;
      }
      final file = File(resolved);
      return await file.exists() &&
          await file.length() <= maximumBackgroundImageBytes;
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
