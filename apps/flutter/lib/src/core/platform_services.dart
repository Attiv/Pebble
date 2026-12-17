/// Platform services; port of apps/flutter/rust/src/api/{health,
/// diagnostics, appearance}.rs over crates/pebble-mail/src/{health,
/// diagnostics, appearance, temporary_exports}.rs.
///
/// Covers the profile health check, the GitHub release update check,
/// expired temporary-export pruning, the app-log tail reader and the
/// profile background-image import/delete pair. All functions keep the
/// Rust error strings; failures surface as [StateError].
///
/// Deviations: the semver comparison is a local implementation of the
/// semver spec (the Rust side used the semver crate); path
/// canonicalization uses [File.resolveSymbolicLinks] instead of
/// std::fs::canonicalize; the release URL is returned as Dart's Uri
/// serialization rather than the Rust url crate's; the update check
/// disables redirects through the http package's Request flag
/// (package:http has no client-wide redirect policy).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'store.dart';
import 'thread.dart';

// ---------------------------------------------------------------------------
// Shared profile-store opening (api.rs open_profile_store)
// ---------------------------------------------------------------------------

String _cleanProfileDir(String raw) {
  var value = raw.trim();
  while (value.startsWith('\uFEFF')) {
    value = value.substring(1);
  }
  return value;
}

bool _isAbsolutePath(String path) {
  if (path.startsWith('/')) return true;
  if (path.startsWith('\\\\')) return true; // UNC
  return path.length >= 3 &&
      _isAsciiAlpha(path.codeUnitAt(0)) &&
      path.codeUnitAt(1) == 0x3A && // ':'
      (path.codeUnitAt(2) == 0x5C || path.codeUnitAt(2) == 0x2F);
}

bool _isAsciiAlpha(int unit) =>
    (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A);

bool _isControl(int rune) => rune < 0x20 || (rune >= 0x7F && rune <= 0x9F);

String _joinPath(String base, String child) =>
    '$base${Platform.pathSeparator}$child';

String _dbPath(String profileDir) =>
    _joinPath(_joinPath(profileDir, 'db'), 'pebble.db');

/// Distinct from a failed open of an existing or unsupported database.
class ProfileDatabaseMissing extends StateError {
  ProfileDatabaseMissing() : super('Existing profile database is unavailable');
}

/// Opens the profile store read-only with the bridge's validation
/// boundary: the directory must be a non-empty absolute path and the
/// database file must already exist.
PebbleStore openProfileStoreReadOnly(String profileDir) {
  final trimmed = _cleanProfileDir(profileDir);
  if (trimmed.isEmpty) {
    throw StateError('Profile directory path is empty');
  }
  if (!_isAbsolutePath(trimmed)) {
    throw StateError('Profile directory path must be absolute');
  }
  final dbPath = _dbPath(trimmed);
  if (!File(dbPath).existsSync()) {
    throw ProfileDatabaseMissing();
  }
  try {
    return PebbleStore.openReadOnly(dbPath);
  } catch (_) {
    throw StateError('Existing profile database could not be opened');
  }
}

// ---------------------------------------------------------------------------
// Health + update check (health.rs)
// ---------------------------------------------------------------------------

/// The build-time source version (Rust read PEBBLE_FLUTTER_VERSION;
/// keep in sync with the pubspec version).
const String pebbleFlutterVersion = '0.1.10';

String flutterSourceVersion() => pebbleFlutterVersion;

String checkProfileHealth(String profileDir) {
  final store = openProfileStoreReadOnly(profileDir);
  try {
    final accounts = store.listAccounts();
    return 'Pebble is healthy. ${accounts.length} account(s) configured.';
  } catch (_) {
    throw StateError(
        'The existing profile could not be read. Check access and retry.');
  } finally {
    store.close();
  }
}

class ReleaseUpdate {
  const ReleaseUpdate({
    required this.latestVersion,
    required this.releaseUrl,
    required this.isNewer,
  });

  final String latestVersion;
  final String releaseUrl;
  final bool isNewer;
}

const String pebbleReleasesUrl = 'https://github.com/QingJ01/Pebble/releases';
const int _maxReleaseBytes = 1024 * 1024;

class _SemVer {
  const _SemVer(this.major, this.minor, this.patch, this.pre);

  final int major;
  final int minor;
  final int patch;
  final List<String> pre;
}

_SemVer? _tryParseSemVer(String input) {
  var rest = input;
  final plus = rest.indexOf('+');
  if (plus >= 0) {
    final build = rest.substring(plus + 1);
    rest = rest.substring(0, plus);
    if (build.isEmpty ||
        build.split('.').any((id) => id.isEmpty || !_isSemVerIdChars(id))) {
      return null;
    }
  }
  var pre = const <String>[];
  final dash = rest.indexOf('-');
  if (dash >= 0) {
    final preText = rest.substring(dash + 1);
    rest = rest.substring(0, dash);
    if (preText.isEmpty) return null;
    final ids = preText.split('.');
    for (final id in ids) {
      if (id.isEmpty || !_isSemVerIdChars(id)) return null;
      if (_isNumericId(id) && id.length > 1 && id.startsWith('0')) return null;
    }
    pre = ids;
  }
  final core = rest.split('.');
  if (core.length != 3) return null;
  final numbers = <int>[];
  for (final part in core) {
    if (!_isNumericId(part)) return null;
    if (part.length > 1 && part.startsWith('0')) return null;
    final value = int.tryParse(part);
    if (value == null) return null;
    numbers.add(value);
  }
  return _SemVer(numbers[0], numbers[1], numbers[2], pre);
}

bool _isSemVerIdChars(String id) =>
    id.runes.every((r) =>
        (r >= 0x30 && r <= 0x39) ||
        (r >= 0x41 && r <= 0x5A) ||
        (r >= 0x61 && r <= 0x7A) ||
        r == 0x2D);

bool _isNumericId(String id) =>
    id.isNotEmpty && id.runes.every((r) => r >= 0x30 && r <= 0x39);

int _compareSemVer(_SemVer a, _SemVer b) {
  if (a.major != b.major) return a.major.compareTo(b.major);
  if (a.minor != b.minor) return a.minor.compareTo(b.minor);
  if (a.patch != b.patch) return a.patch.compareTo(b.patch);
  if (a.pre.isEmpty && b.pre.isEmpty) return 0;
  if (a.pre.isEmpty) return 1;
  if (b.pre.isEmpty) return -1;
  final shared = a.pre.length < b.pre.length ? a.pre.length : b.pre.length;
  for (var i = 0; i < shared; i++) {
    final x = a.pre[i];
    final y = b.pre[i];
    if (x == y) continue;
    final xNumeric = _isNumericId(x);
    final yNumeric = _isNumericId(y);
    if (xNumeric && yNumeric) return int.parse(x).compareTo(int.parse(y));
    if (xNumeric) return -1;
    if (yNumeric) return 1;
    return x.compareTo(y);
  }
  return a.pre.length.compareTo(b.pre.length);
}

/// Parses and validates a GitHub latest-release payload (release_info).
ReleaseUpdate parseReleaseInfo(
    Map<String, dynamic> data, String currentVersion) {
  final tag = data['tag_name'];
  if (tag is! String) {
    throw StateError('Missing tag_name in response');
  }
  if (tag.isEmpty || tag.length > 128 || tag.runes.any(_isControl)) {
    throw StateError('Invalid release version');
  }
  var latest = tag;
  while (latest.startsWith('v')) {
    latest = latest.substring(1);
  }
  final htmlUrl = data['html_url'];
  final releaseUrl = htmlUrl is String ? htmlUrl : pebbleReleasesUrl;
  final uri = Uri.tryParse(releaseUrl);
  final authority = uri?.authority ?? '';
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host != 'github.com' ||
      uri.userInfo.isNotEmpty ||
      authority.contains(':') ||
      !(uri.path == '/QingJ01/Pebble/releases' ||
          uri.path.startsWith('/QingJ01/Pebble/releases/')) ||
      uri.hasQuery ||
      uri.hasFragment) {
    throw StateError('Invalid release URL');
  }
  final parsedLatest = _tryParseSemVer(latest);
  final parsedCurrent = _tryParseSemVer(currentVersion);
  final isNewer = (parsedLatest != null && parsedCurrent != null)
      ? _compareSemVer(parsedLatest, parsedCurrent) > 0
      : latest != currentVersion;
  return ReleaseUpdate(
    latestVersion: latest,
    releaseUrl: uri.toString(),
    isNewer: isNewer,
  );
}

Future<ReleaseUpdate> checkFlutterUpdate({
  http.Client? client,
  String currentVersion = pebbleFlutterVersion,
}) async {
  final ownClient = client == null;
  final effective = client ?? http.Client();
  try {
    return await _checkFlutterUpdate(effective, currentVersion);
  } catch (_) {
    throw StateError(
        'Update information is unavailable. Check the connection and retry.');
  } finally {
    if (ownClient) effective.close();
  }
}

Future<ReleaseUpdate> _checkFlutterUpdate(
    http.Client client, String currentVersion) async {
  if (currentVersion.isEmpty ||
      currentVersion.length > 128 ||
      currentVersion.runes.any(_isControl)) {
    throw StateError('Invalid current version');
  }
  final request = http.Request(
    'GET',
    Uri.parse('https://api.github.com/repos/QingJ01/Pebble/releases/latest'),
  );
  request.headers['User-Agent'] = 'Pebble-Email-Client';
  request.headers['Accept'] = 'application/vnd.github.v3+json';
  request.followRedirects = false;
  final response =
      await client.send(request).timeout(const Duration(seconds: 20));
  if (response.statusCode < 200 || response.statusCode >= 300) {
    throw StateError('GitHub API returned status ${response.statusCode}');
  }
  final contentLength = response.contentLength;
  if (contentLength != null && contentLength > _maxReleaseBytes) {
    throw StateError('Release response is too large');
  }
  final builder = BytesBuilder(copy: false);
  await for (final chunk in response.stream) {
    if (chunk.length > _maxReleaseBytes - builder.length) {
      throw StateError('Release response is too large');
    }
    builder.add(chunk);
  }
  final decoded = jsonDecode(utf8.decode(builder.takeBytes()));
  if (decoded is! Map<String, dynamic>) {
    throw StateError('Failed to parse response');
  }
  return parseReleaseInfo(decoded, currentVersion);
}

// ---------------------------------------------------------------------------
// Temporary export pruning (temporary_exports.rs)
// ---------------------------------------------------------------------------

const Duration _exportRetention = Duration(hours: 1);

bool _isUuid(String value) {
  if (value.length != 36) return false;
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (i == 8 || i == 13 || i == 18 || i == 23) {
      if (unit != 0x2D) return false;
    } else if (!((unit >= 0x30 && unit <= 0x39) ||
        (unit >= 0x41 && unit <= 0x46) ||
        (unit >= 0x61 && unit <= 0x66))) {
      return false;
    }
  }
  return true;
}

bool _isGeneratedDirectory(String name) {
  for (final prefix in const [
    'pebble-export-',
    'pebble-share-',
    'pebble-open-',
    'pebble-calendar-',
  ]) {
    if (name.startsWith(prefix) && _isUuid(name.substring(prefix.length))) {
      return true;
    }
  }
  const attachPrefix = 'pebble-attachment-open-';
  if (name.startsWith(attachPrefix)) {
    final suffix = name.substring(attachPrefix.length);
    return suffix.length >= 6 &&
        suffix.length <= 64 &&
        suffix.runes.every((r) =>
            (r >= 0x30 && r <= 0x39) ||
            (r >= 0x41 && r <= 0x5A) ||
            (r >= 0x61 && r <= 0x7A));
  }
  return false;
}

String _basename(String path) {
  var end = path.length;
  while (end > 1 && path.codeUnitAt(end - 1) == 0x2F) {
    end--;
  }
  final trimmed = path.substring(0, end);
  final slash = trimmed.lastIndexOf('/');
  final backslash = trimmed.lastIndexOf('\\');
  final cut = slash > backslash ? slash : backslash;
  return cut >= 0 ? trimmed.substring(cut + 1) : trimmed;
}

bool _isExpired(FileStat stat, DateTime now) {
  if (stat.type == FileSystemEntityType.notFound) return false;
  return now.difference(stat.modified) >= _exportRetention;
}

/// Removes expired app-generated copies from the system temporary
/// directory. Bounded and non-recursive; unknown contents and links
/// are always retained. Returns the number of removed entries.
int pruneExpiredTemporaryExports({String? rootPath, DateTime? now}) {
  final root = rootPath ?? Directory.systemTemp.path;
  final effectiveNow = now ?? DateTime.now();
  if (FileSystemEntity.typeSync(root, followLinks: false) !=
      FileSystemEntityType.directory) {
    return 0;
  }
  final List<FileSystemEntity> entries;
  try {
    entries = Directory(root).listSync(followLinks: false).take(4096).toList();
  } catch (_) {
    return 0;
  }
  var removed = 0;
  for (final entry in entries) {
    if (entry is Link) continue;
    final stat = FileStat.statSync(entry.path);
    if (!_isExpired(stat, effectiveNow)) continue;
    final name = _basename(entry.path);
    if (entry is File) {
      const invitePrefix = 'pebble-invite-';
      if (name.startsWith(invitePrefix) &&
          name.endsWith('.ics') &&
          _isUuid(name.substring(
              invitePrefix.length, name.length - '.ics'.length))) {
        try {
          entry.deleteSync();
          removed += 1;
        } catch (_) {}
      }
      continue;
    }
    if (entry is! Directory || !_isGeneratedDirectory(name)) continue;
    final List<FileSystemEntity> children;
    try {
      children = entry.listSync(followLinks: false).take(2).toList();
    } catch (_) {
      continue;
    }
    if (children.isEmpty) {
      try {
        entry.deleteSync();
        removed += 1;
      } catch (_) {}
    } else if (children.length == 1) {
      final child = children.single;
      if (child is Link || child is! File) continue;
      final childStat = FileStat.statSync(child.path);
      if (!_isExpired(childStat, effectiveNow)) continue;
      try {
        child.deleteSync();
        removed += 1;
        try {
          entry.deleteSync();
        } catch (_) {}
      } catch (_) {}
    }
  }
  return removed;
}

// ---------------------------------------------------------------------------
// App log (diagnostics.rs)
// ---------------------------------------------------------------------------

const int defaultLogMaxBytes = 64 * 1024;
const int maxLogMaxBytes = 1024 * 1024;

class AppLogSnapshot {
  const AppLogSnapshot({
    required this.path,
    required this.content,
    required this.truncated,
  });

  final String path;
  final String content;
  final bool truncated;
}

AppLogSnapshot readAppLog(String profileDir, {int? maxBytes}) {
  final trimmed = _cleanProfileDir(profileDir);
  if (trimmed.isEmpty ||
      !_isAbsolutePath(trimmed) ||
      !Directory(trimmed).existsSync()) {
    throw StateError('Application data directory is unavailable');
  }
  // Keep the profile validation boundary before reading diagnostics.
  openProfileStoreReadOnly(trimmed).close();
  final path = _joinPath(_joinPath(trimmed, 'logs'), 'pebble.log');
  final file = File(path);
  if (!file.existsSync()) {
    return AppLogSnapshot(path: path, content: '', truncated: false);
  }
  final limit = (maxBytes ?? defaultLogMaxBytes).clamp(1, maxLogMaxBytes);
  try {
    final length = file.lengthSync();
    final truncated = length > limit;
    final bytes = file.readAsBytesSync();
    final tail =
        truncated ? bytes.sublist(length - limit) : bytes;
    return AppLogSnapshot(
      path: path,
      content: utf8.decode(tail, allowMalformed: true),
      truncated: truncated,
    );
  } catch (_) {
    throw StateError('Application log could not be read');
  }
}

// ---------------------------------------------------------------------------
// Background images (appearance.rs)
// ---------------------------------------------------------------------------

const int maxBackgroundImageBytes = 10 * 1024 * 1024;

class ImportedBackgroundImage {
  const ImportedBackgroundImage({
    required this.path,
    required this.filename,
    required this.size,
  });

  final String path;
  final String filename;
  final int size;
}

String? _imageExtension(Uint8List bytes) {
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A) {
    return 'png';
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return 'jpg';
  }
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 && // G
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x38 && // 8
      (bytes[4] == 0x37 || bytes[4] == 0x39) && // 7 / 9
      bytes[5] == 0x61) {
    return 'gif';
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 && // R
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x46 && // F
      bytes[8] == 0x57 && // W
      bytes[9] == 0x45 && // E
      bytes[10] == 0x42 && // B
      bytes[11] == 0x50) {
    return 'webp';
  }
  return null;
}

String _canonicalProfileDir(String profileDir) {
  if (!_isAbsolutePath(profileDir)) {
    throw StateError('Profile directory must be absolute');
  }
  final String canonical;
  try {
    canonical = Directory(profileDir).resolveSymbolicLinksSync();
  } catch (_) {
    throw StateError('Profile directory is unavailable');
  }
  if (!Directory(canonical).existsSync()) {
    throw StateError('Profile directory is unavailable');
  }
  return canonical;
}

String _parentDir(String path) {
  final slash = path.lastIndexOf('/');
  final backslash = path.lastIndexOf('\\');
  final cut = slash > backslash ? slash : backslash;
  if (cut < 0) return '';
  if (cut == 0) return path.substring(0, 1);
  return path.substring(0, cut);
}

String _backgroundImagesDir(String profileDir, {required bool create}) {
  final root = _canonicalProfileDir(profileDir);
  final requested = _joinPath(root, 'backgrounds');
  if (create) {
    try {
      Directory(requested).createSync(recursive: true);
    } catch (_) {
      throw StateError('Background image directory could not be created');
    }
  } else if (!Directory(requested).existsSync() &&
      FileSystemEntity.typeSync(requested, followLinks: false) ==
          FileSystemEntityType.notFound) {
    return requested;
  }
  final String canonical;
  try {
    canonical = Directory(requested).resolveSymbolicLinksSync();
  } catch (_) {
    throw StateError('Background image directory is unavailable');
  }
  if (canonical != requested || _parentDir(canonical) != root) {
    throw StateError('Background image directory is outside the profile');
  }
  return canonical;
}

ImportedBackgroundImage importBackgroundImageFromProfile(
    String profileDir, Uint8List bytes) {
  openProfileStoreReadOnly(profileDir).close();
  if (bytes.isEmpty) {
    throw StateError('Background image file is empty');
  }
  if (bytes.length > maxBackgroundImageBytes) {
    throw StateError(
        'Background image is too large (max ${maxBackgroundImageBytes ~/ 1024 ~/ 1024} MB)');
  }
  final extension = _imageExtension(bytes);
  if (extension == null) {
    throw StateError('Background image must be PNG, JPEG, GIF, or WebP');
  }
  final directory = _backgroundImagesDir(profileDir, create: true);
  final filename = 'background-${newId()}.$extension';
  final path = _joinPath(directory, filename);
  final file = File(path);
  try {
    file.createSync(exclusive: true);
  } catch (_) {
    throw StateError('Background image could not be created');
  }
  try {
    file.writeAsBytesSync(bytes, flush: true);
  } catch (_) {
    throw StateError('Background image could not be saved');
  }
  return ImportedBackgroundImage(
    path: path,
    filename: filename,
    size: bytes.length,
  );
}

void deleteBackgroundImageFromProfile(String profileDir, String path) {
  openProfileStoreReadOnly(profileDir).close();
  final directory = _backgroundImagesDir(profileDir, create: false);
  if (!_isAbsolutePath(path)) {
    throw StateError('Background image path must be absolute');
  }
  if (FileSystemEntity.typeSync(path, followLinks: false) ==
      FileSystemEntityType.notFound) {
    return; // Rust: canonicalize NotFound is a successful no-op.
  }
  final String canonicalTarget;
  try {
    canonicalTarget = File(path).resolveSymbolicLinksSync();
  } catch (_) {
    throw StateError('Background image path is unavailable');
  }
  if (canonicalTarget != directory &&
      !canonicalTarget.startsWith('$directory${Platform.pathSeparator}')) {
    throw StateError(
        "Background image path is outside Pebble's background directory");
  }
  if (File(canonicalTarget).existsSync()) {
    try {
      File(canonicalTarget).deleteSync();
    } catch (_) {
      throw StateError('Background image could not be deleted');
    }
  }
}
