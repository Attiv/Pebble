// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import '../platform_types.dart';
import 'organizing.dart';

class MailRule {
  final String id;
  final String name;
  final int priority;
  final String conditions;
  final String actions;
  final bool isEnabled;
  final PlatformInt64 createdAt;
  final PlatformInt64 updatedAt;

  const MailRule({
    required this.id,
    required this.name,
    required this.priority,
    required this.conditions,
    required this.actions,
    required this.isEnabled,
    required this.createdAt,
    required this.updatedAt,
  });

  @override
  int get hashCode =>
      id.hashCode ^
      name.hashCode ^
      priority.hashCode ^
      conditions.hashCode ^
      actions.hashCode ^
      isEnabled.hashCode ^
      createdAt.hashCode ^
      updatedAt.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailRule &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          name == other.name &&
          priority == other.priority &&
          conditions == other.conditions &&
          actions == other.actions &&
          isEnabled == other.isEnabled &&
          createdAt == other.createdAt &&
          updatedAt == other.updatedAt;
}

class PendingOperation {
  final String id;
  final String accountId;
  final String messageId;
  final String operation;
  final String status;
  final PlatformInt64 attempts;
  final PlatformInt64? nextRetryAt;

  const PendingOperation({
    required this.id,
    required this.accountId,
    required this.messageId,
    required this.operation,
    required this.status,
    required this.attempts,
    this.nextRetryAt,
  });

  @override
  int get hashCode =>
      id.hashCode ^
      accountId.hashCode ^
      messageId.hashCode ^
      operation.hashCode ^
      status.hashCode ^
      attempts.hashCode ^
      nextRetryAt.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PendingOperation &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          accountId == other.accountId &&
          messageId == other.messageId &&
          operation == other.operation &&
          status == other.status &&
          attempts == other.attempts &&
          nextRetryAt == other.nextRetryAt;
}

class ProfileSettings {
  final String? proxyHost;
  final int? proxyPort;
  final List<MailRule> rules;
  final List<SenderTrustEntry> trustedSenders;
  final List<PendingOperation> pending;
  final PlatformInt64 pendingCount;
  final PlatformInt64 inProgressCount;
  final PlatformInt64 failedCount;

  const ProfileSettings({
    this.proxyHost,
    this.proxyPort,
    required this.rules,
    required this.trustedSenders,
    required this.pending,
    required this.pendingCount,
    required this.inProgressCount,
    required this.failedCount,
  });

  @override
  int get hashCode =>
      proxyHost.hashCode ^
      proxyPort.hashCode ^
      rules.hashCode ^
      trustedSenders.hashCode ^
      pending.hashCode ^
      pendingCount.hashCode ^
      inProgressCount.hashCode ^
      failedCount.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProfileSettings &&
          runtimeType == other.runtimeType &&
          proxyHost == other.proxyHost &&
          proxyPort == other.proxyPort &&
          rules == other.rules &&
          trustedSenders == other.trustedSenders &&
          pending == other.pending &&
          pendingCount == other.pendingCount &&
          inProgressCount == other.inProgressCount &&
          failedCount == other.failedCount;
}
