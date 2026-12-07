import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:file_selector/file_selector.dart' show XTypeGroup;
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/background_image_preferences.dart';
import 'package:pebble/background_image_settings_page.dart';
import 'package:pebble/rust_api.dart';

import 'support/background_image_preferences_fixture.dart';

const _png = <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1];

void main() {
  late Directory profile;
  late MemoryBackgroundImageStorage storage;
  late BackgroundImagePreferences preferences;
  late String currentDirectory;
  late int imports;
  late Completer<({String name, Uint8List bytes})?>? pendingPick;

  setUp(() async {
    profile = await Directory.systemTemp.createTemp('pebble-background-ui-');
    profile = Directory(await profile.resolveSymbolicLinks());
    currentDirectory = profile.path;
    storage = MemoryBackgroundImageStorage();
    preferences = BackgroundImagePreferences(
      profileDirectory: () async => currentDirectory,
      storage: storage,
    );
    await preferences.ready;
    imports = 0;
    pendingPick = null;
  });

  tearDown(() async {
    preferences.dispose();
    await profile.delete(recursive: true);
  });

  Widget page({
    Future<({String name, Uint8List bytes})?> Function({
      required int maximumBytes,
      List<XTypeGroup> types,
    })?
    pick,
  }) => CupertinoApp(
    home: BackgroundImageSettingsPage(
      preferences: preferences,
      loadDirectory: () async => currentDirectory,
      pickImage:
          pick ??
          ({required maximumBytes, types = const <XTypeGroup>[]}) async =>
              (name: 'selected.png', bytes: Uint8List.fromList(_png)),
      importImage: ({required profileDir, required bytes}) async {
        imports++;
        final directory = await Directory(
          '$profileDir${Platform.pathSeparator}backgrounds',
        ).create(recursive: true);
        final path =
            '${directory.path}${Platform.pathSeparator}background-fixture.png';
        await File(path).writeAsBytes(bytes);
        return ImportedBackgroundImage(
          path: path,
          filename: 'background-fixture.png',
          size: bytes.length,
        );
      },
      deleteImage: ({required profileDir, required path}) async {
        final expected =
            '$profileDir${Platform.pathSeparator}backgrounds${Platform.pathSeparator}';
        if (!path.startsWith(expected)) throw StateError('invalid path');
        final file = File(path);
        if (await file.exists()) await file.delete();
      },
    ),
  );

  Future<void> waitForOperation(WidgetTester tester) async {
    Future<void> complete() async {
      do {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        await tester.pump();
      } while (tester
              .widget<CupertinoButton>(
                find.byKey(const ValueKey('choose-background-image')),
              )
              .onPressed ==
          null);
    }

    await complete().timeout(const Duration(seconds: 5));
  }

  testWidgets('imports and removes only a confirmed profile image', (
    tester,
  ) async {
    await tester.pumpWidget(page());
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('choose-background-image')));
      await waitForOperation(tester);
    });
    await tester.pumpAndSettle();
    expect(imports, 1);
    expect(preferences.image?.filename, 'background-fixture.png');
    expect(find.text('background-fixture.png'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('remove-background-image')));
    await tester.pumpAndSettle();
    expect(preferences.image, isNotNull);
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Remove'));
      await waitForOperation(tester);
    });
    await tester.pumpAndSettle();
    expect(preferences.image, isNull);
    expect(find.text('No background image'), findsOneWidget);
  });

  testWidgets('profile change while picking suppresses the import', (
    tester,
  ) async {
    pendingPick = Completer<({String name, Uint8List bytes})?>();
    await tester.pumpWidget(
      page(
        pick: ({required maximumBytes, types = const <XTypeGroup>[]}) =>
            pendingPick!.future,
      ),
    );
    await tester.tap(find.byKey(const ValueKey('choose-background-image')));
    await tester.pump();
    currentDirectory = '${profile.path}-other';
    await tester.runAsync(() async {
      pendingPick!.complete((
        name: 'image.png',
        bytes: Uint8List.fromList(_png),
      ));
      await waitForOperation(tester);
    });
    await tester.pumpAndSettle();
    expect(imports, 0);
    expect(preferences.image, isNull);
  });
}
