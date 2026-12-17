// Optional host-side capture for integration_test/mobile_visual_preview_test.dart.
// Set PEBBLE_PREVIEW_DIRECTORY and --dart-define=PEBBLE_CAPTURE_PREVIEWS=true.
import 'dart:io';

import 'package:integration_test/integration_test_driver_extended.dart';

Future<void> main() async {
  final output = Platform.environment['PEBBLE_PREVIEW_DIRECTORY'];
  if (output == null || output.trim().isEmpty) {
    throw ArgumentError('Set PEBBLE_PREVIEW_DIRECTORY to an output folder.');
  }
  final dir = await Directory(output).create(recursive: true);
  await integrationDriver(
    onScreenshot: (name, bytes, [args]) async {
      if (!RegExp(r'^[0-9]{2}-[a-z]+$').hasMatch(name)) return false;
      await File('${dir.path}/$name.png').writeAsBytes(bytes);
      return true;
    },
  );
}
