import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/message_reading_theme.dart';
import 'package:pebble/reading_theme_preferences.dart';

import 'support/theme_preferences_fixture.dart';

Future<void> settled(ReadingThemePreferences preferences) async {
  if (!preferences.busy) return;
  final completion = Completer<void>();
  void changed() {
    if (!preferences.busy && !completion.isCompleted) completion.complete();
  }

  preferences.addListener(changed);
  await completion.future.timeout(const Duration(seconds: 5));
  preferences.removeListener(changed);
}

void main() {
  late Directory directory;
  late MemoryThemeStorage storage;

  Future<ReadingThemePreferences> create({String? path}) async {
    final preferences = ReadingThemePreferences(
      profileDirectory: () async => path ?? directory.path,
      storage: storage,
    );
    addTearDown(preferences.dispose);
    await settled(preferences);
    return preferences;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('pebble-theme-test-');
    storage = MemoryThemeStorage();
  });

  tearDown(() => directory.delete(recursive: true));

  test('missing preference defaults to Card without writing profile or preferences', () async {
    final preferences = await create();
    expect(preferences.theme, MessageReadingTheme.card);
    expect(preferences.status, ReadingThemePreferenceStatus.ready);
    expect(storage.writes, isEmpty);
    expect(await directory.list().toList(), isEmpty);
  });

  test(
    'all eight stable identifiers survive a new preferences instance',
    () async {
      for (final theme in MessageReadingTheme.values) {
        final preferences = await create();
        await preferences.select(
          theme == MessageReadingTheme.card
              ? MessageReadingTheme.letter
              : theme,
        );
        await preferences.select(theme);
        final reopened = await create();
        expect(reopened.theme, theme);
        expect(storage.values.values.single, theme.name);
      }
      expect(await directory.list().toList(), isEmpty);
    },
  );

  test('unknown values fall back without overwriting stored content', () async {
    final preferences = await create();
    await preferences.select(MessageReadingTheme.letter);
    storage.values[storage.values.keys.single] = 'unknown-future-theme';
    final reopened = await create();
    expect(reopened.theme, MessageReadingTheme.card);
    expect(storage.values.values.single, 'unknown-future-theme');
    expect(storage.writes, hasLength(1));
  });

  test(
    'profiles stay isolated and symlink aliases use the canonical profile',
    () async {
      final first = await create();
      await first.select(MessageReadingTheme.console);
      final other = await Directory('${directory.path}/other').create();
      final second = await create(path: other.path);
      expect(second.theme, MessageReadingTheme.card);
      await second.select(MessageReadingTheme.telegram);
      expect((await create()).theme, MessageReadingTheme.console);
      final alias = await Link('${directory.path}/alias')
          .create(directory.path);
      expect(
        (await create(path: alias.path)).theme,
        MessageReadingTheme.console,
      );
      expect(storage.values, hasLength(2));
    },
  );

  test(
    'resolution failure never falls back to an unscoped preference',
    () async {
      final preferences = ReadingThemePreferences(
        profileDirectory: () async =>
            throw StateError('/private/profile/secret'),
        storage: storage,
      );
      addTearDown(preferences.dispose);
      await settled(preferences);
      expect(preferences.status, ReadingThemePreferenceStatus.loadError);
      await preferences.select(MessageReadingTheme.letter);
      expect(preferences.theme, MessageReadingTheme.letter);
      expect(storage.reads, isEmpty);
      expect(storage.writes, isEmpty);
    },
  );

  test(
    'read failure supports local selection and an explicit reload retry',
    () async {
      storage.errors['read'] = StateError('private native details');
      final preferences = await create();
      expect(preferences.status, ReadingThemePreferenceStatus.loadError);
      await preferences.select(MessageReadingTheme.letter);
      expect(preferences.theme, MessageReadingTheme.letter);
      expect(storage.writes, isEmpty);
      storage.errors.remove('read');
      await preferences.retry();
      expect(preferences.status, ReadingThemePreferenceStatus.ready);
      expect(preferences.theme, MessageReadingTheme.card);
      await preferences.select(MessageReadingTheme.wechat);
      expect(storage.values.values.single, 'wechat');
    },
  );

  test(
    'write errors preserve the local selection and retry only the same key',
    () async {
      final preferences = await create();
      storage.errors['write'] = StateError('private native details');
      await preferences.select(MessageReadingTheme.letter);
      expect(preferences.status, ReadingThemePreferenceStatus.saveError);
      expect(preferences.theme, MessageReadingTheme.letter);
      expect(storage.values, isEmpty);
      storage.errors.remove('write');
      await preferences.retry();
      expect(preferences.status, ReadingThemePreferenceStatus.saved);
      expect(storage.values.values.single, 'letter');
      expect(storage.reads, hasLength(1));
      expect(storage.writes, hasLength(2));
    },
  );

  test('pending writes reject duplicates and concurrent changes', () async {
    final preferences = await create();
    storage.gates['write'] = Completer<void>();
    final pending = preferences.select(MessageReadingTheme.letter);
    expect(preferences.busy, isTrue);
    await preferences.select(MessageReadingTheme.console);
    await preferences.select(MessageReadingTheme.letter);
    await preferences.retry();
    expect(storage.writes, hasLength(1));
    expect(preferences.theme, MessageReadingTheme.letter);
    storage.gates['write']!.complete();
    await pending;
    await preferences.select(MessageReadingTheme.letter);
    expect(storage.writes, hasLength(1));
  });

  test(
    'disposal prevents notifications and mutations from an unfinished load',
    () async {
      final profile = Completer<String>();
      final preferences = ReadingThemePreferences(
        profileDirectory: () => profile.future,
        storage: storage,
      );
      var changes = 0;
      preferences.addListener(() => changes++);
      preferences.dispose();
      profile.complete(directory.path);
      await Future<void>.delayed(Duration.zero);
      await preferences.select(MessageReadingTheme.letter);
      await preferences.retry();
      expect(changes, 0);
      expect(storage.reads, isEmpty);
      expect(storage.writes, isEmpty);
    },
  );

  test(
    'disposal ignores a write completion without deleting stored preferences',
    () async {
      final preferences = ReadingThemePreferences(
        profileDirectory: () async => directory.path,
        storage: storage,
      );
      await settled(preferences);
      storage.gates['write'] = Completer<void>();
      final pending = preferences.select(MessageReadingTheme.imessage);
      var changes = 0;
      preferences.addListener(() => changes++);
      preferences.dispose();
      storage.gates['write']!.complete();
      await pending;
      expect(changes, 0);
      expect(storage.values.values.single, 'imessage');
    },
  );
}
