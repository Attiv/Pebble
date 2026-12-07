import 'dart:async';
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/board_note_editor.dart';
import 'package:pebble/board_note_import.dart';
import 'package:pebble/mail_actions.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

class _ImportProfile extends FakeWritableProfile {
  final imports = <(String, String?, String, String)>[];
  Completer<String>? pendingImport;
  var failImport = false;

  @override
  Future<String> mergeKanbanContextNote({
    required String accountId,
    String? folderId,
    required String messageId,
    required String note,
  }) async {
    imports.add((accountId, folderId, messageId, note));
    if (failImport) throw StateError('/private/profile/SECRET');
    final saved = pendingImport == null
        ? boardNote ?? note
        : await pendingImport!.future;
    boardNote = saved;
    return saved;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Uint8List bytes(Object? value) =>
      Uint8List.fromList(utf8.encode(jsonEncode(value)));

  test(
    'legacy JSON returns only the exact selected message note as literal text',
    () {
      const note = '  旧版\n<script>literal</script>  ';
      expect(
        parseLegacyBoardNote(
          bytes({'message': note, 'other': 'private sibling'}),
          'message',
        ),
        note,
      );
      expect(parseLegacyBoardNote(bytes({'message': ' '}), 'message'), ' ');
      expect(
        parseLegacyBoardNote(
          bytes({
            'version': 1,
            'kanban_context_notes': {
              'message': note,
              'other': 'private sibling',
            },
            'encrypted_secrets': {'unopened': 'ciphertext'},
          }),
          'message',
        ),
        note,
      );
    },
  );

  test(
    'legacy JSON rejects missing, empty, typed and ambiguous top-level data',
    () {
      for (final value in <Object?>[
        null,
        [],
        'text',
        {},
        {'other': 'note'},
        {'message': ''},
        {'message': 1},
        {'kanban_context_notes': []},
        {
          'message': {'body': 'note'},
        },
      ]) {
        expect(
          () => parseLegacyBoardNote(bytes(value), 'message'),
          throwsFormatException,
        );
      }
      expect(
        () => parseLegacyBoardNote(Uint8List.fromList([255]), 'message'),
        throwsFormatException,
      );
    },
  );

  test('file and note bounds are bytes including multibyte text', () {
    expect(
      () => parseLegacyBoardNote(
        Uint8List(maximumLegacyBoardNotesBytes + 1),
        'message',
      ),
      throwsFormatException,
    );
    expect(
      parseLegacyBoardNote(
        bytes({'message': 'a' * maximumImportedBoardNoteBytes}),
        'message',
      ).length,
      maximumImportedBoardNoteBytes,
    );
    expect(
      () => parseLegacyBoardNote(
        bytes({'message': '中' * (maximumImportedBoardNoteBytes ~/ 3 + 1)}),
        'message',
      ),
      throwsFormatException,
    );
  });

  const channel = MethodChannel('pebble/test-note-import');
  late _ImportProfile profile;
  late ProfileMailActions actions;
  late ValueNotifier<bool> current;
  var directory = '/fixture';
  var reads = 0;
  String? imported = '  旧版\n<script>literal</script>  ';
  var failRead = false;
  Completer<String?>? pendingRead;
  final importButton = find.byKey(const ValueKey('import-legacy-board-note'));
  final input = find.byKey(const ValueKey('board-note-text'));
  final save = find.byKey(const ValueKey('save-board-note'));

  setUp(() async {
    profile = _ImportProfile()..boardNote = null;
    current = ValueNotifier(true);
    directory = '/fixture';
    reads = 0;
    failRead = false;
    pendingRead = null;
    imported = '  旧版\n<script>literal</script>  ';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'authorizeProfileEditing' ? true : null,
    );
    actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => directory,
      openProfile: ({required profileDir}) async => profile,
    );
    expect(await actions.authorize(expectedDirectory: '/fixture'), isTrue);
    addTearDown(() {
      actions.dispose();
      current.dispose();
      messenger.setMockMethodCallHandler(channel, null);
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
                readLegacyNote: (messageId) {
                  reads++;
                  expect(messageId, 'message');
                  if (failRead) throw const FormatException('/private/SECRET');
                  return pendingRead?.future ?? Future.value(imported);
                },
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

  Future<void> pick(WidgetTester tester) async {
    await tester.ensureVisible(importButton);
    await tester.tap(importButton);
    await tester.pumpAndSettle();
  }

  String value(WidgetTester tester) =>
      tester.widget<CupertinoTextField>(input).controller!.text;

  testWidgets(
    'file picking and a bounded preview require explicit confirmation',
    (tester) async {
      imported = 'x' * 500;
      await open(tester);
      expect(reads, 0);
      await pick(tester);
      expect(reads, 1);
      expect(find.textContaining('x' * 400), findsOneWidget);
      expect(find.textContaining('x' * 401), findsNothing);
      expect(profile.imports, isEmpty);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(value(tester), isEmpty);
      expect(profile.imports, isEmpty);
    },
  );

  testWidgets(
    'scoped merge keeps a newer existing note and does not call replacement writes',
    (tester) async {
      await open(tester);
      await pick(tester);
      profile.boardNote = 'Newer saved note';
      await tester.tap(find.text('Merge'));
      await tester.pumpAndSettle();
      expect(profile.imports, [('work', 'archive', 'message', imported)]);
      expect(profile.boardNote, 'Newer saved note');
      expect(find.byType(BoardNoteEditor), findsNothing);
      expect(profile.noteWrites, isEmpty);
      expect(profile.boardCalls, isEmpty);
    },
  );

  testWidgets('dirty drafts disable import and are retained', (tester) async {
    await open(tester);
    await tester.enterText(input, 'unsaved');
    await tester.pump();
    await tester.ensureVisible(importButton);
    expect(tester.widget<CupertinoButton>(importButton).onPressed, isNull);
    expect(reads, 0);
    expect(value(tester), 'unsaved');
  });

  testWidgets(
    'cancelled file selection and read errors retain input and allow retry',
    (tester) async {
      await open(tester);
      imported = null;
      await pick(tester);
      expect(profile.imports, isEmpty);
      expect(value(tester), isEmpty);
      failRead = true;
      await pick(tester);
      expect(find.textContaining('Could not import.'), findsOneWidget);
      expect(find.textContaining('SECRET'), findsNothing);
      failRead = false;
      imported = 'retry';
      await pick(tester);
      await tester.tap(find.text('Merge'));
      await tester.pumpAndSettle();
      expect(profile.boardNote, 'retry');
      expect(find.byType(BoardNoteEditor), findsNothing);
    },
  );

  testWidgets(
    'pending file selection serializes controls but permits cancelling the editor',
    (tester) async {
      pendingRead = Completer<String?>();
      await open(tester);
      await pick(tester);
      expect(tester.widget<CupertinoButton>(importButton).onPressed, isNull);
      expect(tester.widget<CupertinoButton>(save).onPressed, isNull);
      expect(tester.widget<CupertinoTextField>(input).enabled, isFalse);
      final cancel = find.byKey(const ValueKey('cancel-board-note'));
      await tester.ensureVisible(cancel);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      pendingRead!.complete('obsolete');
      await tester.pumpAndSettle();
      expect(profile.imports, isEmpty);
      expect(find.textContaining('obsolete'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'revoking editing hides the pending import preview and prevents dispatch',
    (tester) async {
      imported = 'sensitive preview';
      await open(tester);
      await pick(tester);
      expect(find.textContaining('sensitive preview'), findsOneWidget);
      actions.close();
      await tester.pumpAndSettle();
      expect(find.textContaining('sensitive preview'), findsNothing);
      expect(find.text('Merge'), findsNothing);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(profile.imports, isEmpty);
    },
  );

  testWidgets('changed profile rejects confirmed dispatch', (tester) async {
    await open(tester);
    await pick(tester);
    directory = '/other';
    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();
    expect(profile.imports, isEmpty);
    expect(actions.authorized, isFalse);
    expect(find.textContaining('SECRET'), findsNothing);
  });

  testWidgets('failed imports redact diagnostics and can be retried', (
    tester,
  ) async {
    profile.failImport = true;
    await open(tester);
    await pick(tester);
    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not import.'), findsOneWidget);
    expect(find.textContaining('SECRET'), findsNothing);
    expect(value(tester), isEmpty);
    profile.failImport = false;
    await pick(tester);
    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();
    expect(profile.imports.length, 2);
    expect(profile.boardNote, imported);
    expect(find.byType(BoardNoteEditor), findsNothing);
  });

  testWidgets('revoked in-flight imports suppress late plaintext', (
    tester,
  ) async {
    profile.pendingImport = Completer<String>();
    await open(tester);
    await pick(tester);
    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();
    expect(profile.imports.length, 1);
    expect(
      tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('cancel-board-note')),
          )
          .onPressed,
      isNull,
    );
    actions.close();
    await tester.pumpAndSettle();
    profile.pendingImport!.complete('obsolete saved note');
    await tester.pumpAndSettle();
    expect(find.textContaining('obsolete saved note'), findsNothing);
    expect(
      find.text('Merged and saved. Existing notes were kept.'),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  test(
    'controller checks the original page immediately before dispatch',
    () async {
      await expectLater(
        actions.mergeBoardNote(
          profileDirectory: '/fixture',
          accountId: 'work',
          folderId: 'archive',
          messageId: 'message',
          note: 'obsolete',
          isCurrent: () => false,
        ),
        throwsStateError,
      );
      expect(profile.imports, isEmpty);
    },
  );

  for (final zh in [false, true]) {
    testWidgets(
      'legacy import controls fit narrow dark large-text sheets (zh=$zh)',
      (tester) async {
        tester.view.physicalSize = const Size(320, 740);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await open(tester, zh: zh, scale: 3.2);
        await tester.ensureVisible(importButton);
        await tester.pumpAndSettle();
        expect(tester.getSize(importButton).height, greaterThanOrEqualTo(44));
        expect(tester.getRect(importButton).right, lessThanOrEqualTo(320));
        expect(tester.takeException(), isNull);
      },
    );
  }
}
