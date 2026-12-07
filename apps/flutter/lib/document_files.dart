import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';

import 'attachment_export.dart';
import 'mail_actions.dart';
import 'rust_api.dart';

Future<({String name, Uint8List bytes})?> pickDocument({
  required int maximumBytes,
  List<XTypeGroup> types = const [],
}) async {
  final selected = await openFile(acceptedTypeGroups: types);
  if (selected == null) return null;
  if (await selected.length() > maximumBytes) {
    throw StateError('File exceeds the import limit');
  }
  final builder = BytesBuilder(copy: false);
  await for (final chunk in selected.openRead()) {
    if (builder.length + chunk.length > maximumBytes) {
      throw StateError('File exceeds the import limit');
    }
    builder.add(chunk);
  }
  return (name: selected.name, bytes: builder.takeBytes());
}

Future<bool> saveDocument({
  required String name,
  required Uint8List bytes,
  required String directory,
  required ProfileMailActions actions,
  required bool Function() isCurrent,
}) async {
  if (!isCurrent()) return false;
  if (Platform.isIOS || Platform.isAndroid || Platform.isMacOS) {
    return exportAttachmentToSystem(
      AttachmentExport(filename: name, bytes: bytes),
      profileDirectory: directory,
      isCurrent: isCurrent,
    );
  }
  final location = await getSaveLocation(suggestedName: name);
  if (location == null || !isCurrent()) return false;
  await actions.exportDocument(
    directory: directory,
    destination: location.path,
    bytes: bytes,
    isCurrent: isCurrent,
  );
  return isCurrent();
}
