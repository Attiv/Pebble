// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import '../platform_types.dart';
class AccountSyncFolders {
  final String accountId;
  final List<ImapSyncFolder> folders;
  final List<String> selectedRemoteIds;
  final int unreadCount;

  const AccountSyncFolders({
    required this.accountId,
    required this.folders,
    required this.selectedRemoteIds,
    required this.unreadCount,
  });

  @override
  int get hashCode =>
      accountId.hashCode ^
      folders.hashCode ^
      selectedRemoteIds.hashCode ^
      unreadCount.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AccountSyncFolders &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          folders == other.folders &&
          selectedRemoteIds == other.selectedRemoteIds &&
          unreadCount == other.unreadCount;
}

class AccountXOAuth2Status {
  final String accountId;
  final bool imapUsesToken;
  final bool smtpUsesToken;
  final bool hasRefreshToken;
  final bool hasClientSecret;
  final String? tenant;
  final String? clientId;
  final PlatformInt64? expiresAt;

  const AccountXOAuth2Status({
    required this.accountId,
    required this.imapUsesToken,
    required this.smtpUsesToken,
    required this.hasRefreshToken,
    required this.hasClientSecret,
    this.tenant,
    this.clientId,
    this.expiresAt,
  });

  @override
  int get hashCode =>
      accountId.hashCode ^
      imapUsesToken.hashCode ^
      smtpUsesToken.hashCode ^
      hasRefreshToken.hashCode ^
      hasClientSecret.hashCode ^
      tenant.hashCode ^
      clientId.hashCode ^
      expiresAt.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AccountXOAuth2Status &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          imapUsesToken == other.imapUsesToken &&
          smtpUsesToken == other.smtpUsesToken &&
          hasRefreshToken == other.hasRefreshToken &&
          hasClientSecret == other.hasClientSecret &&
          tenant == other.tenant &&
          clientId == other.clientId &&
          expiresAt == other.expiresAt;
}

class ImapSyncFolder {
  final String remoteId;
  final String name;
  final bool isInbox;

  const ImapSyncFolder({
    required this.remoteId,
    required this.name,
    required this.isInbox,
  });

  @override
  int get hashCode => remoteId.hashCode ^ name.hashCode ^ isInbox.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ImapSyncFolder &&
          runtimeType == other.runtimeType &&
          remoteId == other.remoteId &&
          name == other.name &&
          isInbox == other.isInbox;
}
