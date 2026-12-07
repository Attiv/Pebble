import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/shortcut_bindings.dart';

import 'support/theme_preferences_fixture.dart';

List<int> export(Map<String, String> bindings) => utf8.encode(
  jsonEncode({
    'format': shortcutExportFormat,
    'version': 1,
    'bindings': bindings,
  }),
);

void main() {
  test('parser normalizes modifiers and lists unconnected actions without pretending to migrate them', () {
    final parsed = parseShortcutExport(
      export({
        'reply': 'Shift+Ctrl+z',
        'forward': '',
        'future-action': 'Ctrl+Shift+S',
      }),
    );
    expect(parsed.bindings, {
      MailShortcut.reply: 'Ctrl+Shift+Z',
      MailShortcut.forward: '',
    });
    expect(parsed.unsupported, ['future-action']);
  });

  test('parser rejects conflicting defaults, reserved keys, malformed values and oversized files', () {
    for (final bindings in [
      {'reply': 'F'},
      {'reply': 'Escape'},
      {'reply': 'Ctrl+Ctrl+R'},
      {'reply': 'Ctrl+Shift'},
      {'reply': 'Ctrl+Escape'},
      {'reply': 'Meta+R'},
      {'reply': 'Ctrl+Tab'},
      {'reply': 'R\n'},
      {'reply': 'x' * 65},
      {'bad\nname': 'R'},
    ]) {
      expect(
        () => parseShortcutExport(export(bindings)),
        throwsFormatException,
        reason: '$bindings',
      );
    }
    expect(
      () =>
          parseShortcutExport(List.filled(shortcutImportMaximumBytes + 1, 32)),
      throwsFormatException,
    );
    expect(
      () => parseShortcutExport(
        utf8.encode(
          '{"format":"$shortcutExportFormat","version":2,"bindings":{}}',
        ),
      ),
      throwsFormatException,
    );
    expect(
      () => parseShortcutExport(
        utf8.encode(
          '{"format":"$shortcutExportFormat","version":1,"bindings":{"reply":42}}',
        ),
      ),
      throwsFormatException,
    );
  });

  testWidgets(
    'preferences isolate namespaces and retain intentional unbind and reset across reloads',
    (tester) async {
      final storage = MemoryThemeStorage();
      var namespace = 'profile-a';
      final preferences = ShortcutPreferences(
        namespace: () async => namespace,
        storage: storage,
      );
      await tester.pump();
      expect(preferences.binding(MailShortcut.reply), 'R');
      expect(storage.writes, isEmpty);
      await preferences.set(MailShortcut.reply, 'Ctrl+Z');
      await preferences.set(MailShortcut.forward, '');
      await preferences.reload();
      expect(preferences.binding(MailShortcut.reply), 'Ctrl+Z');
      expect(preferences.binding(MailShortcut.forward), '');
      namespace = 'profile-b';
      await preferences.reload();
      expect(preferences.binding(MailShortcut.reply), 'R');
      expect(preferences.hasSaved, isFalse);
      await preferences.reset();
      await expectLater(
        preferences.importBindings({MailShortcut.reply: 'X'}),
        throwsStateError,
      );
      namespace = 'profile-a';
      await preferences.reload();
      expect(preferences.binding(MailShortcut.reply), 'Ctrl+Z');
      preferences.dispose();
    },
  );

  testWidgets(
    'failed writes keep the current binding and existing saved document',
    (tester) async {
      final storage = MemoryThemeStorage();
      final preferences = ShortcutPreferences(
        namespace: () async => 'fixture',
        storage: storage,
      );
      await tester.pump();
      await preferences.set(MailShortcut.reply, 'Ctrl+Z');
      final saved = Map.of(storage.values);
      storage.errors['write'] = StateError('fixture failure');
      await expectLater(
        preferences.set(MailShortcut.reply, 'X'),
        throwsStateError,
      );
      expect(preferences.binding(MailShortcut.reply), 'Ctrl+Z');
      expect(storage.values, saved);
      expect(preferences.failed, isTrue);
      preferences.dispose();
    },
  );

  testWidgets(
    'corrupted saved settings block import but allow an explicit reset',
    (tester) async {
      final storage = MemoryThemeStorage()
        ..values['pebble-shortcuts:fixture'] = 'corrupt';
      final preferences = ShortcutPreferences(
        namespace: () async => 'fixture',
        storage: storage,
      );
      await tester.pump();
      expect(preferences.failed, isTrue);
      expect(preferences.hasSaved, isTrue);
      expect(storage.values['pebble-shortcuts:fixture'], 'corrupt');
      await expectLater(
        preferences.importBindings({MailShortcut.reply: 'X'}),
        throwsStateError,
      );
      await preferences.reset();
      expect(preferences.failed, isFalse);
      expect(preferences.binding(MailShortcut.reply), 'R');
      preferences.dispose();
    },
  );

  testWidgets(
    'namespace replacement during persistence never applies an old profile binding to the new profile',
    (tester) async {
      var namespace = 'old';
      final storage = MemoryThemeStorage();
      final preferences = ShortcutPreferences(
        namespace: () async => namespace,
        storage: storage,
      );
      await tester.pump();
      storage.gates['write'] = Completer<void>();
      final save = preferences.set(MailShortcut.reply, 'X');
      final failed = expectLater(save, throwsStateError);
      await tester.pump();
      namespace = 'new';
      storage.gates['write']!.complete();
      await failed;
      expect(preferences.binding(MailShortcut.reply), 'R');
      expect(storage.values.keys, ['pebble-shortcuts:old']);
      await preferences.reload();
      expect(preferences.hasSaved, isFalse);
      preferences.dispose();
    },
  );

  testWidgets(
    'legacy import is absent-only even if another instance saves after the page loads',
    (tester) async {
      final storage = MemoryThemeStorage();
      final preferences = ShortcutPreferences(
        namespace: () async => 'fixture',
        storage: storage,
      );
      await tester.pump();
      storage.values['pebble-shortcuts:fixture'] = utf8.decode(
        export({'reply': 'Ctrl+Z'}),
      );
      await expectLater(
        preferences.importBindings({MailShortcut.reply: 'X'}),
        throwsStateError,
      );
      expect(storage.writes, isEmpty);
      await preferences.reload();
      expect(preferences.binding(MailShortcut.reply), 'Ctrl+Z');
      preferences.dispose();
    },
  );
}
