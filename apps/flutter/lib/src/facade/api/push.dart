// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import '../platform_types.dart';
class PushSettings {
  final bool enabled;
  final String serverUrl;
  final String deviceId;
  final String? platform;
  final bool registered;
  final bool hasPushToken;
  final PlatformInt64? lastSyncedAt;

  const PushSettings({
    required this.enabled,
    required this.serverUrl,
    required this.deviceId,
    this.platform,
    required this.registered,
    required this.hasPushToken,
    this.lastSyncedAt,
  });

  @override
  int get hashCode =>
      enabled.hashCode ^
      serverUrl.hashCode ^
      deviceId.hashCode ^
      platform.hashCode ^
      registered.hashCode ^
      hasPushToken.hashCode ^
      lastSyncedAt.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PushSettings &&
          runtimeType == other.runtimeType &&
          enabled == other.enabled &&
          serverUrl == other.serverUrl &&
          deviceId == other.deviceId &&
          platform == other.platform &&
          registered == other.registered &&
          hasPushToken == other.hasPushToken &&
          lastSyncedAt == other.lastSyncedAt;
}

class PushWatchSync {
  final int syncedCount;
  final int failedCount;

  const PushWatchSync({required this.syncedCount, required this.failedCount});

  @override
  int get hashCode => syncedCount.hashCode ^ failedCount.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PushWatchSync &&
          runtimeType == other.runtimeType &&
          syncedCount == other.syncedCount &&
          failedCount == other.failedCount;
}
