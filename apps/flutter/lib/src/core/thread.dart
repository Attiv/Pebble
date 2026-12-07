import 'dart:math';

import 'models.dart';

/// UUID v4, matching pebble-core's new_id().
String newId() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int start, int end) => bytes
      .sublist(start, end)
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
}

/// Strip common reply/forward prefixes from a subject line, recursively.
/// Handles Re:, Fwd:, Fw:, 回复：, 转发： (case-insensitive). Port of
/// pebble-mail/src/thread.rs.
String normalizeSubject(String subject) {
  var s = subject.trim();
  const prefixes = ['re:', 'fwd:', 'fw:', '回复:', '转发:'];
  while (true) {
    final lower = s.toLowerCase();
    var matched = false;
    for (final prefix in prefixes) {
      if (lower.startsWith(prefix)) {
        // Advance by the prefix's character count in the original string,
        // mirroring the Rust char-based slicing.
        final runes = s.runes.toList();
        final count = prefix.runes.length;
        s = String.fromCharCodes(
          runes.sublist(count > runes.length ? runes.length : count),
        ).trim();
        matched = true;
        break;
      }
    }
    if (!matched) break;
  }
  return s;
}

final _whitespace = RegExp(r'\s+');

List<String> _splitWhitespace(String value) =>
    value.split(_whitespace).where((part) => part.isNotEmpty).toList();

/// Compute the thread ID for a message. [existingThreads] maps
/// message_id_header → thread_id for messages already in the store.
///
/// 1. Check in_reply_to against existing message_id_headers.
/// 2. Check references_header IDs, last to first.
/// 3. Fall back to the message's own message_id_header.
/// 4. Generate a new UUID.
String computeThreadId(MailMessage message, Map<String, String> existingThreads) {
  String? lookup(String mid) => existingThreads[mid.trim()];

  final inReplyTo = message.inReplyTo;
  if (inReplyTo != null) {
    for (final id in _splitWhitespace(inReplyTo)) {
      final tid = lookup(id);
      if (tid != null) return tid;
    }
  }

  final references = message.referencesHeader;
  if (references != null) {
    final ids = _splitWhitespace(references);
    for (final id in ids.reversed) {
      final tid = lookup(id);
      if (tid != null) return tid;
    }
  }

  final own = message.messageIdHeader;
  if (own != null) return own;

  return newId();
}
