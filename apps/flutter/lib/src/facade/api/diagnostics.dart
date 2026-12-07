// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core.

import '../../core/platform_services.dart' as core_platform;

/// Only app-generated names in the process temporary directory; no profile or user path input.
Future<int> pruneExpiredTemporaryExports() async =>
    core_platform.pruneExpiredTemporaryExports();

Future<AppLogSnapshot> readAppLog({
  required String profileDir,
  BigInt? maxBytes,
}) async {
  final snapshot = core_platform.readAppLog(
    profileDir,
    maxBytes: maxBytes?.toInt(),
  );
  return AppLogSnapshot(
    path: snapshot.path,
    content: snapshot.content,
    truncated: snapshot.truncated,
  );
}

class AppLogSnapshot {
  final String path;
  final String content;
  final bool truncated;

  const AppLogSnapshot({
    required this.path,
    required this.content,
    required this.truncated,
  });

  @override
  int get hashCode => path.hashCode ^ content.hashCode ^ truncated.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AppLogSnapshot &&
          runtimeType == other.runtimeType &&
          path == other.path &&
          content == other.content &&
          truncated == other.truncated;
}
