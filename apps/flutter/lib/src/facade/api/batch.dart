// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import '../platform_types.dart';
enum MailBatchAction { read, unread, star, unstar, archive, delete }

class MailBatchResult {
  final List<String> completed;
  final List<String> queued;
  final List<String> failed;
  final int unreadCount;

  const MailBatchResult({
    required this.completed,
    required this.queued,
    required this.failed,
    required this.unreadCount,
  });

  @override
  int get hashCode =>
      completed.hashCode ^
      queued.hashCode ^
      failed.hashCode ^
      unreadCount.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailBatchResult &&
          runtimeType == other.runtimeType &&
          completed == other.completed &&
          queued == other.queued &&
          failed == other.failed &&
          unreadCount == other.unreadCount;
}

class MailSelection {
  final String accountId;
  final String? folderId;
  final String messageId;

  const MailSelection({
    required this.accountId,
    this.folderId,
    required this.messageId,
  });

  @override
  int get hashCode =>
      accountId.hashCode ^ folderId.hashCode ^ messageId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailSelection &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          folderId == other.folderId &&
          messageId == other.messageId;
}
