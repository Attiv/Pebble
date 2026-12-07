// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import '../platform_types.dart';
// Rust type: RustOpaqueMoi<flutter_rust_bridge::for_generated::RustAutoOpaqueInner<TrashCleanupSnapshot>>
class TrashCleanupSnapshot {
  TrashCleanupSnapshot(this.payload);

  final Object payload;
}

class TrashCleanupPreview {
  final String accountId;
  final String folderId;
  final int messageCount;
  final TrashCleanupSnapshot snapshot;

  const TrashCleanupPreview({
    required this.accountId,
    required this.folderId,
    required this.messageCount,
    required this.snapshot,
  });

  @override
  int get hashCode =>
      accountId.hashCode ^
      folderId.hashCode ^
      messageCount.hashCode ^
      snapshot.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TrashCleanupPreview &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          folderId == other.folderId &&
          messageCount == other.messageCount &&
          snapshot == other.snapshot;
}

class TrashCleanupResult {
  final int deleted;
  final int queued;
  final int failed;
  final int skipped;
  final int unreadCount;

  const TrashCleanupResult({
    required this.deleted,
    required this.queued,
    required this.failed,
    required this.skipped,
    required this.unreadCount,
  });

  @override
  int get hashCode =>
      deleted.hashCode ^
      queued.hashCode ^
      failed.hashCode ^
      skipped.hashCode ^
      unreadCount.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TrashCleanupResult &&
          runtimeType == other.runtimeType &&
          deleted == other.deleted &&
          queued == other.queued &&
          failed == other.failed &&
          skipped == other.skipped &&
          unreadCount == other.unreadCount;
}
