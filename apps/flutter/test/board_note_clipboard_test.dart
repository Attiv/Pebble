import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/board_note_editor.dart';
import 'package:pebble/mail_actions.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('pebble/test-note-clipboard');
  late FakeWritableProfile profile;
  late ProfileMailActions actions;
  late ValueNotifier<bool> current;
  var reads = 0;
  String? copied;
  var fail = false;
  Completer<Map<String, dynamic>?>? pending;
  final paste = find.byKey(const ValueKey('paste-board-note'));
  final input = find.byKey(const ValueKey('board-note-text'));
  final save = find.byKey(const ValueKey('save-board-note'));

  setUp(() async {
    profile = FakeWritableProfile();
    current = ValueNotifier(true);
    reads = 0;
    copied = '  <b>literal</b>\n中文  ';
    fail = false;
    pending = null;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'authorizeProfileEditing' ? true : null,
    );
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.getData') return null;
      reads++;
      if (fail) throw PlatformException(code: 'SECRET');
      if (pending != null) return pending!.future;
      return copied == null ? null : {'text': copied};
    });
    actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => '/fixture',
      openProfile: ({required profileDir}) async => profile,
    );
    expect(await actions.authorize(expectedDirectory: '/fixture'), isTrue);
    addTearDown(() {
      actions.dispose();
      current.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });
  });

  Future<void> open(
    WidgetTester tester, {
    bool zh = false,
    double scale = 1,
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        locale: Locale(zh ? 'zh' : 'en'),
        supportedLocales: const [Locale('en'), Locale('zh')],
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        theme: const CupertinoThemeData(brightness: Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Builder(
          builder: (context) => CupertinoButton(
            onPressed: () => showCupertinoModalPopup<bool>(
              context: context,
              barrierDismissible: false,
              builder: (_) => BoardNoteEditor(
                directory: '/fixture',
                accountId: 'work',
                folderId: 'archive',
                messageId: 'message',
                subject: 'Subject',
                current: current,
                isCurrent: () => current.value,
                actions: actions,
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  Future<void> append(WidgetTester tester) async {
    await tester.ensureVisible(paste);
    await tester.pump();
    await tester.pump();
    await tester.tap(paste);
    await tester.pumpAndSettle();
  }

  String value(WidgetTester tester) =>
      tester.widget<CupertinoTextField>(input).controller!.text;

  testWidgets(
    'clipboard is explicit, literal, appended and saved only on request',
    (tester) async {
      await open(tester);
      expect(reads, 0);
      await append(tester);
      expect(reads, 1);
      expect(value(tester), 'Saved note\n\n$copied');
      expect(profile.noteWrites, isEmpty);
      await tester.ensureVisible(save);
      await tester.pump();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(profile.noteWrites, [
        ('work', 'archive', 'message', 'Saved note\n\n$copied'),
      ]);
      expect(profile.boardCalls, isEmpty);
    },
  );

  testWidgets('empty saved note gets no extra separator', (tester) async {
    profile.boardNote = null;
    await open(tester);
    await append(tester);
    expect(value(tester), copied);
  });

  for (final empty in <String?>[null, '', ' \n\t ']) {
    testWidgets('empty clipboard $empty preserves the draft', (tester) async {
      copied = empty;
      await open(tester);
      await append(tester);
      expect(value(tester), 'Saved note');
      expect(find.text('No text on the clipboard.'), findsOneWidget);
      expect(profile.noteWrites, isEmpty);
    });
  }

  testWidgets('clipboard errors are redacted and retry keeps unsaved edits', (
    tester,
  ) async {
    await open(tester);
    await tester.enterText(input, 'unsaved');
    await tester.pump();
    fail = true;
    await append(tester);
    expect(value(tester), 'unsaved');
    expect(find.textContaining('SECRET'), findsNothing);
    expect(
      find.text('Could not read the clipboard. Please retry.'),
      findsOneWidget,
    );
    fail = false;
    await append(tester);
    expect(value(tester), 'unsaved\n\n$copied');
  });

  testWidgets('pending read serializes input, save and duplicate taps', (
    tester,
  ) async {
    pending = Completer<Map<String, dynamic>?>();
    await open(tester);
    await append(tester);
    expect(reads, 1);
    expect(tester.widget<CupertinoTextField>(input).enabled, isFalse);
    expect(tester.widget<CupertinoButton>(paste).onPressed, isNull);
    expect(tester.widget<CupertinoButton>(save).onPressed, isNull);
    pending!.complete({'text': 'quote'});
    await tester.pumpAndSettle();
    expect(value(tester), 'Saved note\n\nquote');
    expect(tester.widget<CupertinoTextField>(input).enabled, isTrue);
  });

  for (final invalidate in ['scope', 'writer', 'dispose']) {
    testWidgets('$invalidate rejects a late clipboard reply', (tester) async {
      pending = Completer<Map<String, dynamic>?>();
      await open(tester);
      await append(tester);
      if (invalidate == 'scope') current.value = false;
      if (invalidate == 'writer') actions.close();
      if (invalidate == 'dispose') await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      pending!.complete({'text': 'obsolete quote'});
      await tester.pumpAndSettle();
      expect(find.textContaining('obsolete quote'), findsNothing);
      expect(profile.noteWrites, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('cancel remains available while the clipboard is pending', (
    tester,
  ) async {
    pending = Completer<Map<String, dynamic>?>();
    await open(tester);
    await append(tester);
    final cancel = find.byKey(const ValueKey('cancel-board-note'));
    await tester.ensureVisible(cancel);
    await tester.pump();
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(input, findsNothing);
    pending!.complete({'text': 'obsolete quote'});
    await tester.pumpAndSettle();
    expect(profile.noteWrites, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('appended text participates in dirty discard', (tester) async {
    await open(tester);
    await append(tester);
    final cancel = find.byKey(const ValueKey('cancel-board-note'));
    await tester.ensureVisible(cancel);
    await tester.pump();
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(find.text('Discard note changes?'), findsOneWidget);
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(profile.noteWrites, isEmpty);
    expect(input, findsNothing);
  });

  testWidgets('Chinese dark large text keeps append and save reachable', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await open(tester, zh: true, scale: 3.2);
    await append(tester);
    expect(value(tester), 'Saved note\n\n$copied');
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.pump();
    expect(save.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
