import 'dart:typed_data';
import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'rust_api.dart';

const attachmentExportChannel = MethodChannel('com.vitta.pebble/attachments');
const maximumAttachmentExportBytes = 25 * 1024 * 1024;

bool get supportsAttachmentSave =>
    Platform.isIOS ||
    Platform.isMacOS ||
    Platform.isAndroid ||
    Platform.isWindows ||
    Platform.isLinux;
bool get supportsAttachmentShare =>
    Platform.isIOS || Platform.isMacOS || Platform.isAndroid;
bool get supportsAttachmentOpen =>
    supportsAttachmentShare || Platform.isWindows || Platform.isLinux;

const _attachmentOpenLifetime = Duration(minutes: 15);

String _desktopAttachmentFilename(String filename) {
  final dot = filename.lastIndexOf('.');
  final rawStem = filename.substring(0, dot);
  final stem = Platform.isWindows
      ? rawStem.replaceAll(RegExp(r'[<>:"|?*\x00-\x1f]'), '_')
      : rawStem;
  final clippedStem = String.fromCharCodes(stem.runes.take(50));
  final safeStem = Platform.isWindows ? 'attachment-$clippedStem' : clippedStem;
  return '$safeStem${filename.substring(dot)}';
}

Future<void> _removeTemporaryAttachmentDirectory(Directory directory) async {
  try {
    await directory.delete(recursive: true);
  } on FileSystemException {
    // The receiving application may still have the file open on Windows.
  }
}

Future<bool> _openDesktopAttachment(
  AttachmentExport attachment, {
  required bool Function() isCurrent,
}) async {
  final directory = await Directory.systemTemp.createTemp(
    'pebble-attachment-open-',
  );
  var handedOff = false;
  try {
    final filename = _desktopAttachmentFilename(attachment.filename);
    final file = File('${directory.path}${Platform.pathSeparator}$filename');
    await file.writeAsBytes(attachment.bytes, flush: true);
    if (!isCurrent()) return false;
    if (!await launchUrl(
      Uri.file(file.path),
      mode: LaunchMode.externalApplication,
    )) {
      return false;
    }
    handedOff = true;
    unawaited(
      Future<void>.delayed(
        _attachmentOpenLifetime,
        () => _removeTemporaryAttachmentDirectory(directory),
      ),
    );
    return isCurrent();
  } finally {
    if (!handedOff) await _removeTemporaryAttachmentDirectory(directory);
  }
}

bool canOpenAttachmentFilename(String filename) =>
    filename.lastIndexOf('.') > 0 &&
    !filename.startsWith('.') &&
    !RegExp(r'[\x00-\x1f\x7f/\\]').hasMatch(filename) &&
    const {
      'pdf',
      'txt',
      'md',
      'csv',
      'json',
      'png',
      'jpg',
      'jpeg',
      'gif',
      'webp',
      'heic',
      'heif',
      'tif',
      'tiff',
      'bmp',
    }.contains(filename.split('.').last.toLowerCase());

typedef LoadAttachmentBytes = Future<Uint8List?> Function({
  required String accountId,
  String? folderId,
  required String messageId,
  required String attachmentId,
});

typedef ExportAttachment = Future<bool> Function({
  required String accountId,
  String? folderId,
  required String messageId,
  required String attachmentId,
  required bool Function() isCurrent,
});

Future<bool> exportAttachmentToSystem(
  AttachmentExport attachment, {
  required String profileDirectory,
  bool share = false,
  bool Function()? isCurrent,
}) async {
  if (!(share ? supportsAttachmentShare : supportsAttachmentSave)) {
    throw UnsupportedError('Attachment export is unavailable');
  }
  if (attachment.bytes.length > maximumAttachmentExportBytes) {
    throw StateError('Attachment exceeds the export limit');
  }
  if (isCurrent?.call() == false) return false;
  if (Platform.isWindows || Platform.isLinux) {
    final location = await getSaveLocation(suggestedName: attachment.filename);
    if (location == null || isCurrent?.call() == false) return false;
    await saveDocumentFromProfile(
      profileDir: profileDirectory,
      destination: location.path,
      bytes: attachment.bytes,
    );
    return isCurrent?.call() ?? true;
  }
  final payload = {'filename': attachment.filename, 'bytes': attachment.bytes};
  if (share && Platform.isAndroid) {
    final token = await attachmentExportChannel.invokeMethod<String>(
      'prepareAttachmentShare',
      payload,
    );
    if (token == null) return false;
    return await attachmentExportChannel.invokeMethod<bool>(
          'finishAttachmentShare',
          {'token': token, 'present': isCurrent?.call() ?? true},
        ) ??
        false;
  }
  return await attachmentExportChannel.invokeMethod<bool>(
        share ? 'shareAttachment' : 'saveAttachment',
        {
          ...payload,
          if (!share && !Platform.isAndroid)
            'profileDirectory': profileDirectory,
        },
      ) ??
      false;
}

Future<bool> openAttachmentToSystem(
  AttachmentExport attachment, {
  required bool Function() isCurrent,
}) async {
  if (!supportsAttachmentOpen ||
      !canOpenAttachmentFilename(attachment.filename) ||
      attachment.bytes.length > maximumAttachmentExportBytes) {
    throw StateError('Opening this attachment is unavailable');
  }
  if (!isCurrent()) return false;
  if (Platform.isWindows || Platform.isLinux) {
    return _openDesktopAttachment(attachment, isCurrent: isCurrent);
  }
  final payload = {'filename': attachment.filename, 'bytes': attachment.bytes};
  final bool opened;
  if (Platform.isAndroid) {
    final token = await attachmentExportChannel.invokeMethod<String>(
      'prepareAttachmentOpen',
      payload,
    );
    if (token == null) return false;
    opened =
        await attachmentExportChannel.invokeMethod<bool>(
          'finishAttachmentOpen',
          {'token': token, 'present': isCurrent()},
        ) ??
        false;
  } else {
    opened =
        await attachmentExportChannel.invokeMethod<bool>(
          'openAttachment',
          payload,
        ) ??
        false;
  }
  return isCurrent() && opened;
}
