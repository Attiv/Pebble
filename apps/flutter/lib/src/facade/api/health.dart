// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core.

import '../ios_profile_read.dart';
import '../../core/platform_services.dart' as core_platform;

Future<String> flutterSourceVersion() async =>
    core_platform.flutterSourceVersion();

Future<String> checkProfileHealth({required String profileDir}) async =>
    runProfileRead(profileDir, () => core_platform.checkProfileHealth(profileDir));

Future<ReleaseUpdate> checkFlutterUpdate() async {
  final update = await core_platform.checkFlutterUpdate();
  return ReleaseUpdate(
    latestVersion: update.latestVersion,
    releaseUrl: update.releaseUrl,
    isNewer: update.isNewer,
  );
}

class ReleaseUpdate {
  final String latestVersion;
  final String releaseUrl;
  final bool isNewer;

  const ReleaseUpdate({
    required this.latestVersion,
    required this.releaseUrl,
    required this.isNewer,
  });

  @override
  int get hashCode =>
      latestVersion.hashCode ^ releaseUrl.hashCode ^ isNewer.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ReleaseUpdate &&
          runtimeType == other.runtimeType &&
          latestVersion == other.latestVersion &&
          releaseUrl == other.releaseUrl &&
          isNewer == other.isNewer;
}
