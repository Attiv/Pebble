/// Attachment file staging and safe copying; port of
/// crates/pebble-mail/src/attachments.rs plus
/// pebble-core/src/filename.rs (sanitize_stored_filename, which
/// differs from the sync-side sanitizeFilename in sync_common.dart:
/// reserved stems and unusable names become `attachment`, not
/// `unnamed_attachment`).
library;

import 'dart:io';

import 'models.dart';
import 'thread.dart';

class AttachmentIoError implements Exception {
  AttachmentIoError(this.message);
  final String message;
  @override
  String toString() => message;
}

class AttachmentValidationError implements Exception {
  AttachmentValidationError(this.message);
  final String message;
  @override
  String toString() => message;
}

const _windowsReservedNames = {
  'CON', 'PRN', 'AUX', 'NUL',
  'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
  'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
};

bool isWindowsReservedName(String name) =>
    _windowsReservedNames.contains(name.toUpperCase());

String _fileStem(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0) return name;
  return name.substring(0, dot);
}

/// sanitize_stored_filename (pebble-core filename.rs).
String sanitizeStoredFilename(String name) {
  var base = name.split(RegExp(r'[/\\]')).last;
  if (base == '.' || base == '..') return 'attachment';
  while (base.contains('..')) {
    base = base.replaceAll('..', '.');
  }
  final cleaned = base
      .split('')
      .map((c) => '<>:"|?*'.contains(c) ? '_' : c)
      .where((c) => c.codeUnitAt(0) >= 0x20 && c.codeUnitAt(0) != 0x7f)
      .join();
  var trimmed = cleaned.trim();
  trimmed = trimmed.replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
  if (trimmed.isEmpty) return 'attachment';
  if (isWindowsReservedName(_fileStem(trimmed))) return 'attachment';
  return trimmed;
}

/// unique_save_path: `name`, then `stem (1).ext`, `stem (2).ext`, ...
String uniqueSavePath(String savePath, int attempt) {
  if (attempt == 0) return savePath;
  final file = File(savePath);
  final parent = file.parent.path;
  final base = savePath.split(RegExp(r'[/\\]')).last;
  final dot = base.lastIndexOf('.');
  final stem = dot > 0 ? base.substring(0, dot) : base;
  final extension = dot > 0 ? base.substring(dot) : '';
  return '$parent/$stem ($attempt)$extension';
}

/// create_unique_target: create_new refuses to follow or replace an
/// existing target, including a planted symlink.
(String, RandomAccessFile) createUniqueTarget(String savePath) {
  const maxAttempts = 1000;
  for (var attempt = 0; attempt < maxAttempts; attempt++) {
    final candidate = uniqueSavePath(savePath, attempt);
    try {
      // create(exclusive) is the atomic O_EXCL step; opening the
      // just-created empty file for writing cannot replace anything.
      File(candidate).createSync(exclusive: true);
      final raf = File(candidate).openSync(mode: FileMode.write);
      return (candidate, raf);
    } on FileSystemException catch (e) {
      if (e.osError?.errorCode == 17 || // EEXIST (unix)
          e.osError?.errorCode == 80 || // ERROR_FILE_EXISTS (windows)
          e.osError?.errorCode == 183) {
        continue;
      }
      throw AttachmentIoError('Failed to create target file: $e');
    }
  }
  throw AttachmentValidationError(
    'Could not choose an unused filename for attachment download',
  );
}

/// copy_attachment_file_safely: chunked copy with progress, fsync at
/// the end; a failed copy removes the partial target.
String copyAttachmentFileSafely(
  String source,
  String savePath,
  void Function(int copied, int total) onProgress,
) {
  final srcFile = File(source);
  final RandomAccessFile src;
  try {
    src = srcFile.openSync();
  } catch (e) {
    throw AttachmentIoError('Failed to open source: $e');
  }
  final int totalBytes;
  try {
    totalBytes = src.lengthSync();
  } catch (e) {
    src.closeSync();
    throw AttachmentIoError('Failed to read file metadata: $e');
  }
  final (actualPath, dst) = createUniqueTarget(savePath);
  var copied = 0;
  try {
    final buffer = List<int>.filled(8192, 0);
    while (true) {
      final read = src.readIntoSync(buffer);
      if (read == 0) break;
      dst.writeFromSync(buffer, 0, read);
      copied += read;
      onProgress(copied, totalBytes);
    }
    dst.flushSync();
  } catch (e) {
    try {
      dst.closeSync();
    } catch (_) {}
    try {
      File(actualPath).deleteSync();
    } catch (_) {}
    src.closeSync();
    throw AttachmentIoError('Copy failed: $e');
  }
  dst.closeSync();
  src.closeSync();
  return actualPath;
}

/// stage_local_attachment_records: copy each source file into
/// `<root>/<message_id>/<uuid>/<sanitized name>` and build its
/// record. Any failure cleans up everything staged so far.
List<MailAttachmentRecord> stageLocalAttachmentRecords(
  String attachmentsRoot,
  String messageId,
  List<String> sourcePaths,
) {
  if (sourcePaths.isEmpty) return const [];
  final messageDir = Directory('$attachmentsRoot/$messageId');
  try {
    messageDir.createSync(recursive: true);
  } catch (e) {
    throw AttachmentIoError(
      'Failed to create local attachment directory ${messageDir.path}: $e',
    );
  }
  final records = <MailAttachmentRecord>[];
  for (final source in sourcePaths) {
    final sourceFile = File(source);
    final FileStat stat;
    try {
      stat = sourceFile.statSync();
      if (stat.type == FileSystemEntityType.notFound) {
        throw FileSystemException('not found', source);
      }
    } catch (e) {
      cleanupStagedAttachmentRecords(records);
      throw AttachmentIoError('Attachment source file not available: $source ($e)');
    }
    if (stat.type != FileSystemEntityType.file) {
      cleanupStagedAttachmentRecords(records);
      throw AttachmentValidationError('Attachment source is not a file: $source');
    }
    final rawName = source.split(RegExp(r'[/\\]')).last;
    final filename = rawName.isEmpty ? 'attachment' : sanitizeStoredFilename(rawName);
    final attachmentDir = Directory('${messageDir.path}/${newId()}');
    try {
      attachmentDir.createSync(recursive: true);
    } catch (e) {
      cleanupStagedAttachmentRecords(records);
      throw AttachmentIoError(
        'Failed to create local attachment directory ${attachmentDir.path}: $e',
      );
    }
    final String stagedPath;
    try {
      stagedPath = copyAttachmentFileSafely(
        source,
        '${attachmentDir.path}/$filename',
        (_, _) {},
      );
    } catch (e) {
      try {
        attachmentDir.deleteSync(recursive: true);
      } catch (_) {}
      cleanupStagedAttachmentRecords(records);
      rethrow;
    }
    var size = 0;
    try {
      size = File(stagedPath).lengthSync();
    } catch (_) {}
    records.add(
      MailAttachmentRecord(
        id: newId(),
        messageId: messageId,
        filename: filename,
        mimeType: 'application/octet-stream',
        size: size,
        localPath: stagedPath,
        contentId: null,
        isInline: false,
      ),
    );
  }
  return records;
}

void cleanupStagedAttachmentRecords(List<MailAttachmentRecord> records) {
  for (final record in records) {
    final path = record.localPath;
    if (path == null) continue;
    try {
      File(path).deleteSync();
    } on FileSystemException catch (e) {
      if (e.osError?.errorCode != 2) {
        // NotFound is fine; other failures are only logged in Rust.
      }
    } catch (_) {}
    try {
      File(path).parent.deleteSync();
    } catch (_) {}
  }
}

/// export_document: write user-selected bytes outside the profile
/// via a temp file + rename, refusing profile-internal or symlink
/// targets.
void exportDocument(String profileDir, String destination, List<int> bytes) {
  if (bytes.length > 100 * 1024 * 1024 || !File(destination).isAbsolute) {
    throw AttachmentValidationError('Invalid document export');
  }
  final profile = Directory(profileDir);
  final String profilePath;
  try {
    profilePath = profile.resolveSymbolicLinksSync();
  } catch (_) {
    throw AttachmentValidationError('The profile is unavailable');
  }
  final destFile = File(destination);
  final parent = destFile.parent;
  final String parentPath;
  try {
    parentPath = parent.resolveSymbolicLinksSync();
  } catch (_) {
    throw AttachmentValidationError('The export folder is unavailable');
  }
  final fileName = destination.split(RegExp(r'[/\\]')).last;
  if (fileName.isEmpty) {
    throw AttachmentValidationError('Invalid export name');
  }
  final target = '$parentPath/$fileName';
  var targetIsBad = target.startsWith('$profilePath/') || target == profilePath;
  if (!targetIsBad) {
    final type = FileSystemEntity.typeSync(target, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      targetIsBad = true;
    } else if (FileSystemEntity.isLinkSync(target)) {
      targetIsBad = true;
    }
  }
  if (targetIsBad) {
    throw AttachmentValidationError(
      'Choose a regular file outside the Pebble profile',
    );
  }
  final temporary = '$parentPath/.pebble-export-${newId()}.tmp';
  try {
    File(temporary).createSync(exclusive: true);
    final raf = File(temporary).openSync(mode: FileMode.write);
    raf.writeFromSync(bytes);
    raf.flushSync();
    raf.closeSync();
    File(temporary).renameSync(target);
  } catch (e) {
    try {
      File(temporary).deleteSync();
    } catch (_) {}
    throw AttachmentIoError('The document could not be exported');
  }
}
