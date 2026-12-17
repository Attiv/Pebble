// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import '../platform_types.dart';
// Rust type: RustOpaqueMoi<flutter_rust_bridge::for_generated::RustAutoOpaqueInner<BackupRestoreSnapshot>>
class BackupRestoreSnapshot {
  BackupRestoreSnapshot(this.payload);

  final Object payload;
}

class BackupPreferences {
  final String url;
  final String username;
  final bool hasPassword;
  final bool includesCredentials;
  final int intervalMinutes;
  final bool enabled;

  const BackupPreferences({
    required this.url,
    required this.username,
    required this.hasPassword,
    required this.includesCredentials,
    required this.intervalMinutes,
    required this.enabled,
  });

  @override
  int get hashCode =>
      url.hashCode ^
      username.hashCode ^
      hasPassword.hashCode ^
      includesCredentials.hashCode ^
      intervalMinutes.hashCode ^
      enabled.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BackupPreferences &&
          runtimeType == other.runtimeType &&
          url == other.url &&
          username == other.username &&
          hasPassword == other.hasPassword &&
          includesCredentials == other.includesCredentials &&
          intervalMinutes == other.intervalMinutes &&
          enabled == other.enabled;
}

class BackupRestorePreview {
  final BackupSummary summary;
  final BackupRestoreSnapshot snapshot;

  const BackupRestorePreview({required this.summary, required this.snapshot});

  @override
  int get hashCode => summary.hashCode ^ snapshot.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BackupRestorePreview &&
          runtimeType == other.runtimeType &&
          summary == other.summary &&
          snapshot == other.snapshot;
}

class BackupSummary {
  final int version;
  final PlatformInt64 exportedAt;
  final int accountCount;
  final int ruleCount;
  final int kanbanCardCount;
  final int kanbanNoteCount;
  final int contactCount;
  final bool hasTranslateConfig;
  final bool hasEncryptedSecrets;
  final BigInt secretAccountCount;
  final bool hasTranslateSecret;
  final int sizeBytes;

  const BackupSummary({
    required this.version,
    required this.exportedAt,
    required this.accountCount,
    required this.ruleCount,
    required this.kanbanCardCount,
    required this.kanbanNoteCount,
    required this.contactCount,
    required this.hasTranslateConfig,
    required this.hasEncryptedSecrets,
    required this.secretAccountCount,
    required this.hasTranslateSecret,
    required this.sizeBytes,
  });

  @override
  int get hashCode =>
      version.hashCode ^
      exportedAt.hashCode ^
      accountCount.hashCode ^
      ruleCount.hashCode ^
      kanbanCardCount.hashCode ^
      kanbanNoteCount.hashCode ^
      contactCount.hashCode ^
      hasTranslateConfig.hashCode ^
      hasEncryptedSecrets.hashCode ^
      secretAccountCount.hashCode ^
      hasTranslateSecret.hashCode ^
      sizeBytes.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BackupSummary &&
          runtimeType == other.runtimeType &&
          version == other.version &&
          exportedAt == other.exportedAt &&
          accountCount == other.accountCount &&
          ruleCount == other.ruleCount &&
          kanbanCardCount == other.kanbanCardCount &&
          kanbanNoteCount == other.kanbanNoteCount &&
          contactCount == other.contactCount &&
          hasTranslateConfig == other.hasTranslateConfig &&
          hasEncryptedSecrets == other.hasEncryptedSecrets &&
          secretAccountCount == other.secretAccountCount &&
          hasTranslateSecret == other.hasTranslateSecret &&
          sizeBytes == other.sizeBytes;
}

class WebDavRequest {
  final String url;
  final String username;
  final String? password;

  const WebDavRequest({
    required this.url,
    required this.username,
    this.password,
  });

  @override
  int get hashCode => url.hashCode ^ username.hashCode ^ password.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WebDavRequest &&
          runtimeType == other.runtimeType &&
          url == other.url &&
          username == other.username &&
          password == other.password;
}

/// Post-commit local configuration, not a claim that a provider accepted a token.
typedef BackupAccountReadiness = ({List<String> configuredAccountIds, int needsSignIn});
