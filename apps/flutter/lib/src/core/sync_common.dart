import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'models.dart';
import 'store_write.dart';
import 'thread.dart';

/// A message stored by a sync worker, delivered to the session layer.
class StoredMessageEvent {
  const StoredMessageEvent({
    required this.message,
    required this.folderIds,
    required this.notify,
    required this.reconciliation,
  });

  final MailMessage message;
  final List<String> folderIds;
  final bool notify;
  final bool reconciliation;
}

/// A sync failure surfaced to the session layer.
class SyncErrorEvent {
  const SyncErrorEvent({required this.kind, required this.message});

  final String kind;
  final String message;
}

/// Exponential backoff with jitter; port of pebble-mail/src/backoff.rs
/// (base 15s, cap 300s, circuit opens at 5 consecutive failures).
class SyncBackoff {
  int _consecutiveFailures = 0;

  static const _baseDelay = Duration(seconds: 15);
  static const _maxDelay = Duration(seconds: 300);
  static const _circuitThreshold = 5;

  int get failureCount => _consecutiveFailures;
  bool get isCircuitOpen => _consecutiveFailures >= _circuitThreshold;

  Duration recordFailure() {
    _consecutiveFailures++;
    return currentDelay;
  }

  void recordSuccess() {
    _consecutiveFailures = 0;
  }

  Duration get currentDelay {
    if (_consecutiveFailures == 0) return Duration.zero;
    final exp = min(_consecutiveFailures - 1, 10);
    var secs = _baseDelay.inSeconds * pow(2, exp).toDouble();
    secs = min(secs, _maxDelay.inSeconds.toDouble());
    final jitter = 0.75 + Random().nextDouble() * 0.5;
    return Duration(milliseconds: (secs * jitter * 1000).round());
  }
}

/// Attachment metadata (parser AttachmentMeta).
class AttachmentMeta {
  const AttachmentMeta({
    required this.filename,
    required this.mimeType,
    required this.size,
    this.contentId,
    required this.isInline,
  });

  final String filename;
  final String mimeType;
  final int size;
  final String? contentId;
  final bool isInline;
}

/// Attachment metadata plus raw bytes (parser AttachmentData).
class AttachmentData {
  const AttachmentData({required this.meta, required this.data});

  final AttachmentMeta meta;
  final Uint8List data;
}

bool remoteMessageRequiresFetch(bool alreadyExists, bool hasIncompleteAttachments) =>
    !alreadyExists || hasIncompleteAttachments;

const _windowsReserved = {
  'CON', 'PRN', 'AUX', 'NUL',
  'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
  'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
};

/// sanitize_filename from pebble-mail/src/sync.rs.
String sanitizeFilename(String name) {
  final base = name.split(RegExp(r'[/\\]')).last;
  if (base == '..' || base == '.') return 'unnamed_attachment';
  var cleaned = base;
  while (cleaned.contains('..')) {
    cleaned = cleaned.replaceAll('..', '.');
  }
  final sanitized = String.fromCharCodes(
    cleaned.runes.where((r) => !(r < 0x20 || r == 0x7f)).map(
      (r) => switch (String.fromCharCode(r)) {
        '<' || '>' || ':' || '"' || '|' || '?' || '*' => 0x5f,
        _ => r,
      },
    ),
  );
  final trimmed = sanitized.trim().replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
  if (trimmed.isEmpty) return 'unnamed_attachment';
  final stem = trimmed.split('.').first;
  if (_windowsReserved.contains(stem.trim().toUpperCase())) {
    return 'unnamed_attachment';
  }
  return trimmed;
}

/// stage_message_attachments: write attachment bytes under
/// <attachmentsRoot>/<messageId>/ with sanitized, collision-suffixed
/// names, and return the store records. On failure, files written so far
/// are removed.
List<MailAttachmentRecord> stageMessageAttachments(
  String attachmentsRoot,
  String messageId,
  List<AttachmentData> attachments,
) {
  if (attachments.isEmpty) return const [];
  if (messageId.contains('/') || messageId.contains('\\') || messageId.isEmpty) {
    throw StateError('Unsafe message attachment directory');
  }
  final root = Directory(attachmentsRoot)..createSync(recursive: true);
  final attDir = Directory('${root.path}/$messageId')..createSync(recursive: true);

  final written = <File>[];
  final staged = <MailAttachmentRecord>[];
  try {
    for (final attData in attachments) {
      final safe = sanitizeFilename(attData.meta.filename);
      var file = File('${attDir.path}/$safe');
      var counter = 1;
      while (file.existsSync()) {
        final dot = safe.lastIndexOf('.');
        final stem = dot > 0 ? safe.substring(0, dot) : safe;
        final ext = dot > 0 ? safe.substring(dot) : '';
        file = File('${attDir.path}/${stem}_$counter$ext');
        counter++;
      }
      file.writeAsBytesSync(attData.data, flush: true);
      written.add(file);
      staged.add(
        MailAttachmentRecord(
          id: newId(),
          messageId: messageId,
          filename: attData.meta.filename,
          mimeType: attData.meta.mimeType,
          size: attData.meta.size,
          localPath: file.path,
          contentId: attData.meta.contentId,
          isInline: attData.meta.isInline,
        ),
      );
    }
  } catch (_) {
    for (final f in written) {
      try {
        f.deleteSync();
      } catch (_) {}
    }
    rethrow;
  }
  return staged;
}

/// store_new_message_with_attachments_atomically: stage files, then
/// commit the bundle; if the commit fails, remove the staged files.
void storeNewMessageWithAttachmentsAtomically(
  PebbleStoreWriter store,
  String attachmentsRoot,
  MailMessage message,
  List<String> folderIds,
  List<AttachmentData> attachmentData,
) {
  final staged = stageMessageAttachments(attachmentsRoot, message.id, attachmentData);
  try {
    store.replaceSyncedMessage(message, folderIds, staged);
  } catch (_) {
    for (final a in staged) {
      final path = a.localPath;
      if (path != null) {
        try {
          File(path).deleteSync();
        } catch (_) {}
      }
    }
    rethrow;
  }
}
