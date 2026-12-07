import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/background_image_preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemoryStorage implements SharedPreferencesAsync {
  final values = <String, String>{};
  final writes = <(String, String)>[];
  final reads = <String>[];
  final removals = <String>[];

  @override
  Future<String?> getString(String key) async {
    reads.add(key);
    return values[key];
  }

  @override
  Future<void> setString(String key, String value) async {
    writes.add((key, value));
    values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    removals.add(key);
    values.remove(key);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory profile;
  late Directory otherProfile;
  late _MemoryStorage storage;
  late String imagePath;

  Future<BackgroundImagePreferences> create({String? profilePath}) async {
    final preferences = BackgroundImagePreferences(
      profileDirectory: () async => profilePath ?? profile.path,
      storage: storage,
    );
    addTearDown(preferences.dispose);
    await preferences.ready;
    return preferences;
  }

  setUp(() async {
    profile = await Directory.systemTemp.createTemp('pebble-background-');
    otherProfile = await Directory('${profile.path}-other').create();
    final backgrounds = await Directory(
      '${profile.path}${Platform.pathSeparator}backgrounds',
    ).create();
    imagePath = '${backgrounds.path}${Platform.pathSeparator}fixture.png';
    await File(
      imagePath,
    ).writeAsBytes(const [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1]);
    storage = _MemoryStorage();
  });

  tearDown(() async {
    await profile.delete(recursive: true);
    await otherProfile.delete(recursive: true);
  });

  test(
    'stores fit and opacity per canonical profile and reloads them',
    () async {
      final preferences = await create();
      expect(preferences.image, isNull);
      expect(storage.writes, isEmpty);

      await preferences.setImage(
        profileDirectory: profile.path,
        path: imagePath,
        filename: 'background-fixture.png',
      );
      await preferences.setFit(BackgroundImageFit.contain);
      preferences.previewOpacity(0.72);
      await preferences.savePreviewedOpacity();

      final reloaded = await create();
      expect(reloaded.image?.path, imagePath);
      expect(reloaded.image?.fit, BackgroundImageFit.contain);
      expect(reloaded.image?.opacity, 0.72);
      expect((await create(profilePath: otherProfile.path)).image, isNull);
    },
  );

  test('rejects files outside the profile background folder', () async {
    final outside = '${profile.path}${Platform.pathSeparator}outside.png';
    await File(outside).writeAsBytes(const [0x89, 0x50, 0x4e, 0x47]);
    final preferences = await create();
    await expectLater(
      preferences.setImage(
        profileDirectory: profile.path,
        path: outside,
        filename: 'outside.png',
      ),
      throwsStateError,
    );
    expect(preferences.image, isNull);
    expect(storage.writes, isEmpty);
  });

  test('removes only the profile-scoped image preference', () async {
    final preferences = await create();
    await preferences.setImage(
      profileDirectory: profile.path,
      path: imagePath,
      filename: 'background-fixture.png',
    );
    final key = storage.values.keys.single;
    await preferences.clearImage(profile.path);
    expect(preferences.image, isNull);
    expect(storage.values, isEmpty);
    expect(storage.removals, [key]);
  });

  test('sanitizes unknown fit names and clamps stored opacity', () {
    final image = BackgroundImageSettings.fromJson({
      'path': imagePath,
      'filename': 'fixture.png',
      'fit': 'future-fit',
      'opacity': 4,
    });
    expect(image?.fit, BackgroundImageFit.cover);
    expect(image?.opacity, 1);
    expect(BackgroundImageSettings.fromJson({'path': '../outside'}), isNull);
  });
}
