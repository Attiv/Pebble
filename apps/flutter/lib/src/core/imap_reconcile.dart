import 'store_write.dart';

/// Flag and deletion reconciliation math, ported from
/// pebble-mail/src/reconcile.rs.

/// Compute flag differences between local and remote state.
///
/// [local] rows carry (id, remoteId, isRead, isStarred, updatedAt);
/// [remote] rows are (uid, isRead, isStarred) from an IMAP FETCH FLAGS.
/// Returns changes to apply; only entries where at least one flag
/// differs are included. Messages modified within the last 60 seconds
/// are skipped to avoid overwriting pending local flag changes
/// (fire-and-forget writeback race).
List<({String id, bool? isRead, bool? isStarred})> computeFlagDiff(
  List<FolderRemoteMessageState> local,
  List<(int, bool, bool)> remote, {
  required int now,
}) {
  final remoteMap = <int, (bool, bool)>{
    for (final (uid, read, starred) in remote) uid: (read, starred),
  };
  final changes = <({String id, bool? isRead, bool? isStarred})>[];
  for (final entry in local) {
    if (now - entry.updatedAt < 60) continue;
    final uid = int.tryParse(entry.remoteId);
    if (uid == null) continue;
    final remoteFlags = remoteMap[uid];
    if (remoteFlags == null) continue;
    final (remoteRead, remoteStarred) = remoteFlags;
    final readChange = entry.isRead != remoteRead ? remoteRead : null;
    final starredChange = entry.isStarred != remoteStarred
        ? remoteStarred
        : null;
    if (readChange != null || starredChange != null) {
      changes.add((id: entry.id, isRead: readChange, isStarred: starredChange));
    }
  }
  return changes;
}

/// Detect messages that exist locally but have been deleted on the
/// server. Returns the local message ids to soft-delete.
List<String> detectDeletions(
  List<FolderRemoteMessageState> local,
  List<int> serverUids,
) {
  final serverSet = serverUids.toSet();
  final deleted = <String>[];
  for (final entry in local) {
    final uid = int.tryParse(entry.remoteId);
    if (uid == null) continue;
    if (!serverSet.contains(uid)) deleted.add(entry.id);
  }
  return deleted;
}

/// Whether reconciliation can be skipped based on MODSEQ (RFC 4551
/// CONDSTORE): the stored modseq must be known and unchanged.
bool canSkipReconcile(int storedModseq, int serverModseq) =>
    storedModseq > 0 && storedModseq == serverModseq;
