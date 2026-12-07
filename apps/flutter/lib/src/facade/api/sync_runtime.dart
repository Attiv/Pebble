// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import '../platform_types.dart';
// Rust type: RustOpaqueMoi<flutter_rust_bridge::for_generated::RustAutoOpaqueInner<MailSyncWorker>>
class MailSyncWorker {
  MailSyncWorker({this.onRequestStop, this.onDispose});

  final void Function()? onRequestStop;
  final void Function()? onDispose;

  void requestStop() => onRequestStop?.call();

  void dispose() => onDispose?.call();
}

class MailSyncEvent {
  final MailSyncPhase phase;
  final int? processed;
  final int? unreadCount;
  final int? newMailCount;

  const MailSyncEvent({
    required this.phase,
    this.processed,
    this.unreadCount,
    this.newMailCount,
  });

  @override
  int get hashCode =>
      phase.hashCode ^
      processed.hashCode ^
      unreadCount.hashCode ^
      newMailCount.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailSyncEvent &&
          runtimeType == other.runtimeType &&
          phase == other.phase &&
          processed == other.processed &&
          unreadCount == other.unreadCount &&
          newMailCount == other.newMailCount;
}

enum MailSyncPhase {
  waiting,
  preparing,
  fetching,
  processing,
  completed,
  failed,
  stopped,
  imapIdle,
  imapPolling,
}
