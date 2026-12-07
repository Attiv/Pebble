import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/shell_commands.dart';
import 'package:pebble/shortcut_bindings.dart';
import 'package:pebble/shortcut_settings_page.dart';

import 'support/theme_preferences_fixture.dart';

void main() {
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  testWidgets(
    'custom command keys replace defaults and preserve text input and repeat guards',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final preferences = ShortcutPreferences(
        namespace: () async => 'fixture',
        storage: MemoryThemeStorage(),
      );
      await tester.pump();
      await preferences.set(MailShortcut.compose, 'X');
      final calls = <ShellCommand>[];
      final text = TextEditingController();
      Widget app({bool editing = false}) => ShortcutScope(
        preferences: preferences,
        child: CupertinoApp(
          home: ShellKeyboardShortcuts(
            onCommand: calls.add,
            child: CupertinoPageScaffold(
              child: editing
                  ? CupertinoTextField(controller: text, autofocus: true)
                  : const Text('Inbox'),
            ),
          ),
        ),
      );
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyX);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyX);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyX);
      expect(calls, [ShellCommand.compose]);
      await tester.pumpWidget(app(editing: true));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CupertinoTextField));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      expect(calls, [ShellCommand.compose]);
      await tester.pumpWidget(const SizedBox());
      text.dispose();
      preferences.dispose();
    },
  );

  test('every legacy default binding resolves to a Flutter action', () {
    final parsed = parseShortcutExport(
      utf8.encode(
        jsonEncode({
          'format': shortcutExportFormat,
          'version': 1,
          'bindings': {
            'command-palette': 'Ctrl+K',
            'close-modal': 'Escape',
            'next-message': 'J',
            'prev-message': 'K',
            'open-message': 'Enter',
            'toggle-star': 'S',
            'archive-message': 'E',
            'compose-new': 'C',
            'reply': 'R',
            'reply-all': 'A',
            'forward': 'F',
            'focus-search': '/',
            'toggle-view-inbox': 'Ctrl+Shift+I',
            'toggle-view-kanban': 'Ctrl+Shift+K',
            'open-search': 'Ctrl+Shift+F',
            'open-cloud-settings': 'Ctrl+Shift+B',
            'toggle-notifications': 'Ctrl+Shift+N',
            'translate-selection': 'T',
            'toggle-bilingual': 'Ctrl+Shift+T',
            'summarize-message': 'Ctrl+Shift+S',
          },
        }),
      ),
    );
    expect(parsed.unsupported, isEmpty);
    expect(parsed.bindings[MailShortcut.notifications], 'Ctrl+Shift+N');
    expect(parsed.bindings[MailShortcut.translateSelection], 'T');
    expect(parsed.bindings[MailShortcut.bilingual], 'Ctrl+Shift+T');
    expect(parsed.bindings[MailShortcut.summarize], 'Ctrl+Shift+S');
  });

  testWidgets('shell dispatches the notifications toggle shortcut', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final preferences = ShortcutPreferences(
      namespace: () async => 'fixture',
      storage: MemoryThemeStorage(),
    );
    await tester.pump();
    final calls = <ShellCommand>[];
    await tester.pumpWidget(
      ShortcutScope(
        preferences: preferences,
        child: CupertinoApp(
          home: ShellKeyboardShortcuts(
            onCommand: calls.add,
            child: const CupertinoPageScaffold(child: Text('Inbox')),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(calls, [ShellCommand.notifications]);
    await tester.pumpWidget(const SizedBox());
    preferences.dispose();
  });

  testWidgets(
    'recording reports conflicts, ignores bare modifiers and saves a new shortcut',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final preferences = ShortcutPreferences(
        namespace: () async => 'fixture',
        storage: MemoryThemeStorage(),
      );
      await tester.pump();
      await tester.pumpWidget(
        CupertinoApp(home: ShortcutSettingsPage(preferences: preferences)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Commands'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
      await tester.pump();
      expect(find.textContaining('Conflicts with Reply'), findsOneWidget);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(find.byType(CupertinoAlertDialog), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(preferences.binding(MailShortcut.palette), 'Ctrl+P');
      expect(find.text('Shortcuts saved.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      preferences.dispose();
    },
  );

  testWidgets(
    'cancelled recording leaves saved bindings and failed saves retry without claiming success',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final storage = MemoryThemeStorage();
      final preferences = ShortcutPreferences(
        namespace: () async => 'fixture',
        storage: storage,
      );
      await tester.pump();
      await tester.pumpWidget(
        CupertinoApp(home: ShortcutSettingsPage(preferences: preferences)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Commands'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(storage.writes, isEmpty);
      storage.errors['write'] = StateError('fixture storage failure');
      await tester.tap(find.text('Commands'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      await tester.pumpAndSettle();
      expect(preferences.binding(MailShortcut.palette), 'Ctrl+K');
      expect(find.textContaining('Shortcuts were not saved'), findsOneWidget);
      storage.errors.clear();
      await tester.tap(find.text('Commands'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      await tester.pumpAndSettle();
      expect(preferences.binding(MailShortcut.palette), 'X');
      await tester.pumpWidget(const SizedBox());
      preferences.dispose();
    },
  );
}
