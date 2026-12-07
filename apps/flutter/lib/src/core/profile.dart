import 'dart:convert';
import 'dart:io';

/// Dart port of crates/pebble-core/src/profile.rs (resolution rules and
/// storage namespace). The writer lease (.pebble-client.lock) is a P3
/// concern; P1 only resolves paths and reads the profile id.
const profileEnvVar = 'PEBBLE_PROFILE_DIR';
const profilePointerFilename = 'pebble-profile.txt';
const portableProfileDirname = 'pebble-profile';
const _profileIdFilename = 'profile-id';

String _stripBom(String value) =>
    value.startsWith('\uFEFF') ? value.substring(1) : value;

String _resolveProfilePath(String rawPath, String baseDir) {
  final trimmed = _stripBom(rawPath.trim());
  if (trimmed.isEmpty) {
    throw StateError('Profile directory path is empty');
  }
  if (File(trimmed).isAbsolute) return trimmed;
  return '$baseDir${Platform.pathSeparator}$trimmed';
}

/// Resolution order (must match the Rust implementation exactly):
/// 1. PEBBLE_PROFILE_DIR environment value (relative to the exe directory)
/// 2. first line of `pebble-profile.txt` next to the executable
/// 3. `pebble-profile/` directory next to the executable
/// 4. the platform fallback app-data directory
String resolveProfileDataDir({
  required String exeDir,
  required String fallbackAppData,
  String? envProfileDir,
}) {
  if (envProfileDir != null && _stripBom(envProfileDir.trim()).isNotEmpty) {
    return _resolveProfilePath(envProfileDir, exeDir);
  }
  final pointer = File('$exeDir${Platform.pathSeparator}$profilePointerFilename');
  if (pointer.existsSync()) {
    final content = pointer.readAsStringSync();
    final firstLine = content.split('\n').first;
    if (_stripBom(firstLine.trim()).isNotEmpty) {
      return _resolveProfilePath(firstLine, exeDir);
    }
  }
  final portable = Directory('$exeDir${Platform.pathSeparator}$portableProfileDirname');
  if (portable.existsSync()) {
    return portable.path;
  }
  return fallbackAppData;
}

/// FNV-1a 64-bit over the normalized profile id, formatted as 16 hex chars.
String profileStorageNamespace(String profileId) {
  final normalized = profileId.replaceAll('\\', '/').toLowerCase();
  // Dart ints are signed 64-bit with wrap-around arithmetic, which matches
  // the Rust u64 FNV-1a bit for bit; toUnsigned recovers the printed form.
  var hash = 0xcbf29ce484222325;
  for (final byte in utf8.encode(normalized)) {
    hash ^= byte;
    hash *= 0x100000001b3;
  }
  return BigInt.from(hash).toUnsigned(64).toRadixString(16).padLeft(16, '0');
}

class ProfilePaths {
  ProfilePaths._(this.appDataDir, this.storageNamespace);

  /// Loads the profile id, creating it when missing. Fails when the id file
  /// exists but cannot be read, instead of silently merging settings for
  /// profiles that share a path.
  factory ProfilePaths.load(String appDataDir, {required String Function() newId}) {
    final idFile = File('$appDataDir${Platform.pathSeparator}$_profileIdFilename');
    String id;
    if (idFile.existsSync()) {
      final existing = _stripBom(idFile.readAsStringSync().trim());
      if (existing.isNotEmpty) {
        id = existing;
      } else {
        id = newId();
        idFile.writeAsStringSync(id);
      }
    } else {
      id = newId();
      idFile.writeAsStringSync(id);
    }
    return ProfilePaths._(appDataDir, profileStorageNamespace(id));
  }

  final String appDataDir;
  final String storageNamespace;

  String get databasePath =>
      '$appDataDir${Platform.pathSeparator}db${Platform.pathSeparator}pebble.db';
}
