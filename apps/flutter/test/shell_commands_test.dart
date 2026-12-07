import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/shell_commands.dart';

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  Future<void> chord(
    WidgetTester tester,
    LogicalKeyboardKey key, {
    bool meta = false,
    bool shift = false,
  }) async {
    final modifier = meta
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(modifier);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(key);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(modifier);
    await tester.pump();
  }

  Future<void> showKeys(
    WidgetTester tester,
    List<ShellCommand> calls, {
    TextEditingController? controller,
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        home: ShellKeyboardShortcuts(
          onCommand: calls.add,
          child: CupertinoPageScaffold(
            child: controller == null
                ? const Text('Mailbox')
                : CupertinoTextField(controller: controller, autofocus: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets(
      '$platform accepts legacy Ctrl/Command combinations without overlap',
      (tester) async {
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        debugDefaultTargetPlatformOverride = platform;
        final calls = <ShellCommand>[];
        await showKeys(tester, calls);
        await chord(tester, LogicalKeyboardKey.keyK);
        await chord(tester, LogicalKeyboardKey.keyK, meta: true);
        await chord(tester, LogicalKeyboardKey.keyK, shift: true);
        await chord(tester, LogicalKeyboardKey.keyI, meta: true, shift: true);
        await chord(tester, LogicalKeyboardKey.keyF, shift: true);
        await chord(tester, LogicalKeyboardKey.keyB, meta: true, shift: true);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyEvent(LogicalKeyboardKey.slash);
        expect(calls, [
          ShellCommand.palette,
          ShellCommand.palette,
          ShellCommand.board,
          ShellCommand.inbox,
          ShellCommand.search,
          ShellCommand.settings,
          ShellCommand.compose,
          ShellCommand.search,
        ]);
        expect(
          ShellCommand.palette.shortcut,
          platform == TargetPlatform.macOS ? '⌘+K' : 'Ctrl+K',
        );
      },
    );
  }

  testWidgets(
    'typing retains native editing keys and permits only the palette',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final calls = <ShellCommand>[];
      final text = TextEditingController(text: 'Unfinished query');
      addTearDown(text.dispose);
      await showKeys(tester, calls, controller: text);
      await tester.showKeyboard(find.byType(CupertinoTextField));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyEvent(LogicalKeyboardKey.slash);
      await chord(tester, LogicalKeyboardKey.keyI, shift: true);
      await chord(tester, LogicalKeyboardKey.keyF, shift: true);
      expect(calls, isEmpty);
      await chord(tester, LogicalKeyboardKey.keyK);
      expect(calls, [ShellCommand.palette]);
      expect(text.text, 'Unfinished query');
      text.value = const TextEditingValue(
        text: '中文',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      );
      await chord(tester, LogicalKeyboardKey.keyK);
      expect(calls, [ShellCommand.palette]);
      expect(text.text, '中文');
    },
  );

  testWidgets('held keys and alternate modifiers cannot repeatedly dispatch', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final calls = <ShellCommand>[];
    await showKeys(tester, calls);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    expect(calls, [ShellCommand.compose]);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('$platform does not install desktop commands', (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      debugDefaultTargetPlatformOverride = platform;
      final calls = <ShellCommand>[];
      await showKeys(tester, calls);
      await chord(tester, LogicalKeyboardKey.keyK);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      expect(calls, isEmpty);
    });
  }

  Future<void> showPalette(
    WidgetTester tester, {
    required ValueChanged<ShellCommand?> onResult,
    bool canCompose = true,
    Locale locale = const Locale('en'),
    TextScaler textScaler = TextScaler.noScaling,
  }) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    await tester.pumpWidget(
      CupertinoApp(
        locale: locale,
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        supportedLocales: const [Locale('en'), Locale('zh')],
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: textScaler),
          child: child!,
        ),
        home: Builder(
          builder: (context) => CupertinoPageScaffold(
            child: CupertinoButton(
              onPressed: () async => onResult(
                await Navigator.of(context).push<ShellCommand>(
                  CupertinoPageRoute(
                    builder: (_) => ShellCommandPalette(canCompose: canCompose),
                  ),
                ),
              ),
              child: const Text('Open commands'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open commands'));
    await tester.pumpAndSettle();
  }

  testWidgets('palette filters both languages and returns one real command', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final results = <ShellCommand?>[];
    await showPalette(tester, onResult: results.add);
    await tester.enterText(find.byKey(const ValueKey('command-query')), '联系人');
    await tester.pump();
    expect(find.byKey(const ValueKey('command-contacts')), findsOneWidget);
    expect(find.byKey(const ValueKey('command-inbox')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(results, [ShellCommand.contacts]);
  });

  testWidgets(
    'palette arrow selection and Enter execute the highlighted item',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final results = <ShellCommand?>[];
      await showPalette(tester, onResult: results.add);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(find.text('Selected: Go to Board'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(results, [ShellCommand.board]);
    },
  );

  testWidgets(
    'empty and disabled results cannot execute; Escape cancels once',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final results = <ShellCommand?>[];
      await showPalette(tester, onResult: results.add, canCompose: false);
      await tester.enterText(
        find.byKey(const ValueKey('command-query')),
        'compose',
      );
      await tester.pump();
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('command-compose')),
            )
            .onPressed,
        isNull,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(results, isEmpty);
      await tester.enterText(
        find.byKey(const ValueKey('command-query')),
        'no matching command',
      );
      await tester.pump();
      expect(find.text('No matching commands'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(results, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(results, [null]);
    },
  );

  testWidgets('palette does not submit or close during IME composition', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final results = <ShellCommand?>[];
    await showPalette(
      tester,
      onResult: results.add,
      locale: const Locale('zh'),
    );
    final field = tester.widget<CupertinoSearchTextField>(
      find.byKey(const ValueKey('command-query')),
    );
    field.controller!.value = const TextEditingValue(
      text: '收',
      selection: TextSelection.collapsed(offset: 1),
      composing: TextRange(start: 0, end: 1),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(results, isEmpty);
    expect(find.byType(ShellCommandPalette), findsOneWidget);
  });

  testWidgets(
    'narrow dark commands retain large-text controls and cancel focus',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      final results = <ShellCommand?>[];
      await showPalette(
        tester,
        onResult: results.add,
        locale: const Locale('zh'),
        textScaler: TextScaler.linear(2),
      );
      for (var index = 0; index < 8; index++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      expect(
        find.byKey(const ValueKey('command-snoozed')).hitTestable(),
        findsOneWidget,
      );
      await tester.enterText(find.byKey(const ValueKey('command-query')), '设置');
      await tester.pump();
      final command = find.byKey(const ValueKey('command-settings'));
      await tester.ensureVisible(command);
      expect(tester.takeException(), isNull);
      expect(command.hitTestable(), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('close-command-palette')));
      await tester.pumpAndSettle();
      expect(results, [null]);
      expect(find.text('Open commands'), findsOneWidget);
    },
  );
}
