import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_editing_settings.dart';
import 'package:pebble/main.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/shell_commands.dart';
import 'package:pebble/ui_theme_preferences.dart';

import 'backup_page_test.dart' show BackupActions;
import 'test_lifecycle.dart';

Future<void> _chord(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  LogicalKeyboardKey modifier = LogicalKeyboardKey.metaLeft,
  bool shift = false,
}) async {
  await tester.sendKeyDownEvent(modifier);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(key);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(modifier);
  await tester.pumpAndSettle();
}

void _platform(TargetPlatform platform) {
  debugDefaultTargetPlatformOverride = platform;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
}

void main() {
  const account = AccountSummary(
    id: 'fixture',
    email: 'studio@example.invalid',
    displayName: 'Studio',
    provider: 'imap',
  );
  const empty = MessagePage(messages: [], hasMore: false);
  for (final width in [450.0, 1150.0]) {
    testWidgets('macOS ⌘. selects real Settings from search at width $width', (
      tester,
    ) async {
      _platform(TargetPlatform.macOS);
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        PebbleApp(
          loadAccounts: () async => [account],
          loadSyncAccounts: () async =>
              (directory: '/fixture/pebble', accounts: [account]),
          loadFolders: (_) async => [],
          loadMessages: ({accountId, folderId, required offset}) async => empty,
          searchMessages: ({required accountId, required query}) async => empty,
        ),
      );
      await tester.pumpAndSettle();
      await _chord(tester, LogicalKeyboardKey.keyF, shift: true);
      final search = find.byKey(const ValueKey('mail-search-query'));
      final field = tester.widget<CupertinoSearchTextField>(search);
      expect(field.focusNode!.hasFocus, isTrue);
      await tester.enterText(search, 'Atlas');
      await tester.pump();
      final navigator = Navigator.of(
        tester.element(search),
        rootNavigator: true,
      );
      final before = navigator.canPop();
      await _chord(tester, LogicalKeyboardKey.period);
      expect(find.byType(MailEditingSettings), findsOneWidget);
      expect(navigator.canPop(), before);
      final first = tester.state(find.byType(MailEditingSettings));
      await _chord(tester, LogicalKeyboardKey.period);
      expect(tester.state(find.byType(MailEditingSettings)), same(first));
      expect(navigator.canPop(), before);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(search, findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('wide settings keep the directory and guard an edited subpage', (
    t,
  ) async {
    _platform(TargetPlatform.macOS);
    t.view.physicalSize = const Size(1290, 850);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final actions = BackupActions();
    addTearDown(actions.dispose);
    final prefs = UiThemePreferences();
    await t.pumpWidget(
      PebbleApp(
        uiThemePreferences: prefs,
        syncActions: actions,
        loadAccounts: () async => [account],
        loadFolders: (_) async => [],
        loadMessages: ({accountId, folderId, required offset}) async => empty,
      ),
    );
    await t.pumpAndSettle();
    await _chord(t, LogicalKeyboardKey.period);
    Finder key(String name) => find.byKey(ValueKey(name));
    Future<void> tap(String name) async {
      await t.ensureVisible(key(name));
      await t.tap(key(name));
      await t.pumpAndSettle();
    }

    await tap('open-backup-settings');
    expect(key('settings-chapter-display'), findsOneWidget);
    await tap('section-webdav');
    await t.enterText(key('backup-webdav-url'), 'https://fixture.invalid');
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.text('Discard unsaved input?'), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(find.text('https://fixture.invalid'), findsOneWidget);
    await t.enterText(
      key('backup-webdav-url'),
      'https://dav.example.invalid/folder/',
    );
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(key('open-backup-settings'), findsOneWidget);
    await t.enterText(key('settings-filter'), '语言');
    await t.pumpAndSettle();
    expect(key('settings-chapter-accounts'), findsNothing);
    await tap('settings-chapter-display');
    expect(key('ui-language-picker'), findsOneWidget);
    expect(actions.requests, isEmpty);
  });

  testWidgets('native Settings, persisted language and one Escape per level', (
    t,
  ) async {
    _platform(TargetPlatform.macOS);
    t.view.physicalSize = const Size(490, 840);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final prefs = UiThemePreferences();
    await t.pumpWidget(
      PebbleApp(
        uiThemePreferences: prefs,
        loadAccounts: () async => [account],
        loadFolders: (_) async => [],
        loadMessages: ({accountId, folderId, required offset}) async => empty,
      ),
    );
    await t.pumpAndSettle();
    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
      'com.vitta.pebble/window',
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('openSettings'),
      ),
      (_) {},
    );
    await t.pumpAndSettle();
    Future<void> tap(String key) async {
      final button = find.byKey(ValueKey(key));
      await t.ensureVisible(button);
      await t.tap(button);
      await t.pumpAndSettle();
    }

    await tap('settings-chapter-display');
    await tap('ui-language-picker');
    await tap('language-chinese');
    expect(find.text('语言'), findsOneWidget);
    final restored = UiThemePreferences();
    await t.pumpAndSettle();
    expect(restored.language, UiLanguage.chinese);
    await tap('ui-language-picker');
    await tap('language-english');
    expect(find.text('Language'), findsOneWidget);
    await tap('ui-language-picker');
    await tap('language-system');
    expect(prefs.language, UiLanguage.system);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('settings-chapter-display')),
      findsOneWidget,
    );
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(find.byType(MailEditingSettings), findsNothing);
  }, skip: !Platform.isMacOS);

  testWidgets(
    'macOS period preserves composing text, other modifiers, repeats and covered routes',
    (t) async {
      _platform(TargetPlatform.macOS);
      final text = TextEditingController(text: 'Atlas');
      final commands = <ShellCommand>[];
      final nav = GlobalKey<NavigatorState>();
      await t.pumpWidget(
        CupertinoApp(
          navigatorKey: nav,
          home: ShellKeyboardShortcuts(
            onCommand: commands.add,
            child: CupertinoPageScaffold(
              child: CupertinoTextField(controller: text, autofocus: true),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      text.value = text.value.copyWith(
        composing: const TextRange(start: 0, end: 3),
      );
      await _chord(t, LogicalKeyboardKey.period);
      expect(commands, isEmpty);
      text.clearComposing();
      await _chord(
        t,
        LogicalKeyboardKey.period,
        modifier: LogicalKeyboardKey.controlLeft,
      );
      await _chord(t, LogicalKeyboardKey.period, shift: true);
      await t.sendKeyEvent(LogicalKeyboardKey.period);
      expect(commands, isEmpty);
      await t.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await t.sendKeyDownEvent(LogicalKeyboardKey.period);
      await t.sendKeyRepeatEvent(LogicalKeyboardKey.period);
      await t.sendKeyUpEvent(LogicalKeyboardKey.period);
      await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      expect(commands, [ShellCommand.settings]);
      expect(text.text, 'Atlas');
      showCupertinoDialog<void>(
        context: nav.currentContext!,
        builder: (_) => const CupertinoAlertDialog(title: Text('Modal')),
      );
      await t.pumpAndSettle();
      await _chord(t, LogicalKeyboardKey.period);
      expect(find.text('Modal'), findsOneWidget);
      expect(commands, [ShellCommand.settings]);
      nav.currentState!.pop();
      await t.pumpAndSettle();
      t.binding.setTestLifecycleState(AppLifecycleState.inactive);
      await _chord(t, LogicalKeyboardKey.period);
      expect(commands, [ShellCommand.settings]);
      t.binding.setTestLifecycleState(AppLifecycleState.resumed);
      await t.pumpWidget(const SizedBox.shrink());
      text.dispose();
    },
  );
  for (final platform in [
    TargetPlatform.windows,
    TargetPlatform.linux,
    TargetPlatform.iOS,
    TargetPlatform.android,
  ]) {
    testWidgets('$platform does not install the Mac ⌘. alias', (t) async {
      _platform(platform);
      final commands = <ShellCommand>[];
      await t.pumpWidget(
        CupertinoApp(
          home: ShellKeyboardShortcuts(
            onCommand: commands.add,
            child: const Text('Mailbox'),
          ),
        ),
      );
      await t.pumpAndSettle();
      await _chord(t, LogicalKeyboardKey.period);
      await _chord(
        t,
        LogicalKeyboardKey.period,
        modifier: LogicalKeyboardKey.controlLeft,
      );
      expect(commands, isEmpty);
    });
  }
}
