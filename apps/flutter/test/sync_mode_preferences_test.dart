import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/sync_mode_preferences.dart';

import 'support/theme_preferences_fixture.dart';

void main() {
  late Directory directory;
  late MemoryThemeStorage storage;
  late SyncModePreferences preferences;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('pebble-sync-mode-');
    storage = MemoryThemeStorage();
    preferences = SyncModePreferences(storage: storage);
  });
  tearDown(() => directory.delete(recursive: true));

  test(
    'missing mode defaults to balanced without writing preferences or profile',
    () async {
      expect(await preferences.load(directory.path), RealtimeMode.balanced);
      expect(storage.writes, isEmpty);
      expect(await directory.list().toList(), isEmpty);
    },
  );

  test(
    'all stable mode identifiers survive a fresh preference instance',
    () async {
      for (final mode in RealtimeMode.values) {
        await preferences.save(directory.path, mode, isCurrent: () => true);
        expect(
          await SyncModePreferences(storage: storage).load(directory.path),
          mode,
        );
        expect(storage.values.values.single, mode.name);
      }
      expect(await directory.list().toList(), isEmpty);
    },
  );

  test('profiles stay isolated while symbolic-link aliases share the canonical key', () async {
    final other = await Directory('${directory.path}/other').create();
    final alias = await Link('${directory.path}/alias').create(directory.path);
    await preferences.save(
      directory.path,
      RealtimeMode.battery,
      isCurrent: () => true,
    );
    expect(await preferences.load(alias.path), RealtimeMode.battery);
    expect(await preferences.load(other.path), RealtimeMode.balanced);
    await preferences.save(
      other.path,
      RealtimeMode.manual,
      isCurrent: () => true,
    );
    expect(await preferences.load(directory.path), RealtimeMode.battery);
    expect(await preferences.load(other.path), RealtimeMode.manual);
    expect(storage.values, hasLength(2));
  });

  test(
    'invalid or future mode values fail without replacing saved data',
    () async {
      await preferences.save(
        directory.path,
        RealtimeMode.manual,
        isCurrent: () => true,
      );
      final key = storage.values.keys.single;
      for (final invalid in <Object>['future-mode', 15, '']) {
        storage.values[key] = invalid;
        await expectLater(preferences.load(directory.path), throwsA(anything));
        expect(storage.values[key], invalid);
      }
      expect(storage.writes, hasLength(1));
    },
  );

  test('legacy export accepts only the exact versioned mode document', () {
    for (final mode in RealtimeMode.values) {
      expect(
        parseLegacySyncModeExport(
          ' {"format":"$legacySyncModeExportFormat","version":$legacySyncModeExportVersion,"mode":"${mode.name}"} '
              .codeUnits,
        ),
        mode,
      );
    }
    for (final invalid in [
      '{}',
      '{"format":"$legacySyncModeExportFormat","version":2,"mode":"manual"}',
      '{"format":"$legacySyncModeExportFormat","version":$legacySyncModeExportVersion,"mode":"future"}',
      '{"format":"$legacySyncModeExportFormat","version":$legacySyncModeExportVersion,"mode":"manual","extra":true}',
    ]) {
      expect(
        () => parseLegacySyncModeExport(invalid.codeUnits),
        throwsFormatException,
      );
    }
    expect(
      () => parseLegacySyncModeExport(
        List<int>.filled(legacySyncModeImportMaximumBytes + 1, 32),
      ),
      throwsFormatException,
    );
    expect(
      parseLegacySyncModeExport(
        '{"format":"$legacySyncModeExportFormat","version":$legacySyncModeExportVersion,"mode":"manual"}'
            .codeUnits,
      ),
      RealtimeMode.manual,
    );
  });

  test('legacy import writes only when the profile mode is absent', () async {
    expect(
      await preferences.importIfAbsent(
        directory.path,
        RealtimeMode.battery,
        isCurrent: () => true,
      ),
      isTrue,
    );
    expect(storage.values.values.single, 'battery');
    expect(
      await preferences.importIfAbsent(
        directory.path,
        RealtimeMode.manual,
        isCurrent: () => true,
      ),
      isFalse,
    );
    expect(storage.values.values.single, 'battery');
    expect(storage.writes, hasLength(1));
    await expectLater(
      preferences.importIfAbsent(
        directory.path,
        RealtimeMode.manual,
        isCurrent: () => false,
      ),
      throwsStateError,
    );
    expect(storage.values.values.single, 'battery');
  });

  test(
    'missing, blank and file paths never fall back to unscoped storage',
    () async {
      final file = await File('${directory.path}/file').writeAsString('keep');
      for (final path in ['', '   ', '${directory.path}/missing', file.path]) {
        await expectLater(preferences.load(path), throwsA(anything));
        await expectLater(
          preferences.save(path, RealtimeMode.realtime, isCurrent: () => true),
          throwsA(anything),
        );
      }
      expect(storage.reads, isEmpty);
      expect(storage.writes, isEmpty);
      expect(await file.readAsString(), 'keep');
    },
  );

  test('read and write failures preserve the previous saved mode', () async {
    await preferences.save(
      directory.path,
      RealtimeMode.manual,
      isCurrent: () => true,
    );
    storage.errors['write'] = StateError('PRIVATE_PREFERENCE_DETAILS');
    await expectLater(
      preferences.save(
        directory.path,
        RealtimeMode.battery,
        isCurrent: () => true,
      ),
      throwsStateError,
    );
    storage.errors.clear();
    expect(await preferences.load(directory.path), RealtimeMode.manual);
    storage.errors['read'] = StateError('PRIVATE_PREFERENCE_DETAILS');
    await expectLater(preferences.load(directory.path), throwsStateError);
  });

  test(
    'revoked scope prevents preference dispatch after resolving the profile',
    () async {
      await expectLater(
        preferences.save(
          directory.path,
          RealtimeMode.battery,
          isCurrent: () => false,
        ),
        throwsStateError,
      );
      expect(storage.writes, isEmpty);
    },
  );
}
