// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core.

import 'dart:typed_data';

import '../../core/platform_services.dart' as core_platform;

Future<ImportedBackgroundImage> importBackgroundImageFromProfile({
  required String profileDir,
  required List<int> bytes,
}) async {
  final image = core_platform.importBackgroundImageFromProfile(
    profileDir,
    Uint8List.fromList(bytes),
  );
  return ImportedBackgroundImage(
    path: image.path,
    filename: image.filename,
    size: image.size,
  );
}

Future<void> deleteBackgroundImageFromProfile({
  required String profileDir,
  required String path,
}) async {
  core_platform.deleteBackgroundImageFromProfile(profileDir, path);
}

class ImportedBackgroundImage {
  final String path;
  final String filename;
  final int size;

  const ImportedBackgroundImage({
    required this.path,
    required this.filename,
    required this.size,
  });

  @override
  int get hashCode => path.hashCode ^ filename.hashCode ^ size.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ImportedBackgroundImage &&
          runtimeType == other.runtimeType &&
          path == other.path &&
          filename == other.filename &&
          size == other.size;
}
