import 'test_lifecycle.dart';

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/compose_page.dart';
import 'package:pebble/compose_navigation.dart';
import 'dart:io';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

class _ComposeActions extends ProfileMailActions {
  bool enabled = true;
  bool paused = false;
  @override
  bool get editingPaused => paused;

  void pauseEditing(bool value) {
    paused = value;
    notifyListeners();
  }

  bool failSave = false;
  int sends = 0;
  String signature = '';
  Future<ComposeDraft>? nextSave;
  Future<DeliveryStatus>? nextSend;
  bool failSend = false;
  final saves = <(String, String, ComposeRequest)>[];
  final cleaned = <(String, String, String)>[];
  ComposeRequest? saved;
  ComposeRequest? sent;
  @override
  bool get authorized => enabled;

  @override Future<bool> authorize({String? expectedDirectory, bool restoreOnly=false,bool autoStartSync=false}) async=>enabled;

  void revoke() {
    enabled = false;
    notifyListeners();
  }

  @override
  Future<SavedEmailSignature> getEmailSignature({
    required String directory,
    required String accountId,
    required bool Function() isCurrent,
  }) async => SavedEmailSignature(bodyText: signature);

  @override
  Future<ComposeDraft> saveCompose({
    required String directory,
    required String accountId,
    required ComposeRequest request,
    required bool Function() isCurrent,
  }) async {
    saved = request;
    saves.add((directory, accountId, request));
    if (failSave) throw StateError('fixture');
    final pending = nextSave;
    nextSave = null;
    return pending == null ? _draftFor(request) : await pending;
  }

  @override
  Future<void> cleanupComposeFile({
    required String directory,
    required String accountId,
    required String attachmentId,
  }) async {
    cleaned.add((directory, accountId, attachmentId));
  }

  @override
  Future<DeliveryStatus> sendCompose({
    required String directory,
    required String accountId,
    required ComposeRequest request,
    required bool Function() isCurrent,
  }) async {
    sends++;
    sent = request;
    if (failSend) throw StateError('private transport fixture');
    final pending = nextSend;
    nextSend = null;
    return pending == null ? DeliveryStatus.outcomeUnknown : await pending;
  }
}

ComposeDraft _draftFor(
  ComposeRequest request, {
  List<ComposeFile>? attachments,
}) => ComposeDraft(
  draftId: 'draft',
  to: request.to,
  cc: request.cc,
  bcc: request.bcc,
  subject: request.subject,
  bodyText: request.bodyText,
  bodyHtml: request.bodyHtml,
  quote: request.quote,
  inReplyTo: request.inReplyTo,
  attachments:
      attachments ??
      [
        for (final id in request.attachmentIds)
          ComposeFile(id: id, filename: 'file.txt', size: 1),
      ],
);

void main() {
  const account = AccountSummary(
    id: 'work',
    email: 'work@example.invalid',
    displayName: 'Work',
    provider: 'pop3',
  );
  const readyDraft = ComposeDraft(
    draftId: 'draft',
    to: ['one@example.invalid'],
    cc: ['copy@example.invalid'],
    bcc: ['private@example.invalid'],
    subject: 'Prepared subject',
    bodyText: 'Prepared body',
    inReplyTo: '<original@example.invalid>',
    attachments: [ComposeFile(id: 'file', filename: 'fixture.txt', size: 1)],
  );
  Future<void> show(
    WidgetTester tester,
    _ComposeActions actions, {
    ComposeDraft initial = emptyComposeDraft,
    String directory = '/fixture/work',
    bool settle = true,
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        home: ComposePage(
          directory: directory,
          account: account,
          actions: actions,
          initial: initial,
        ),
      ),
    );
    if (settle) await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester, String key, String text) async {
    final field = find.byKey(ValueKey(key));
    await tester.ensureVisible(field);
    await tester.enterText(field, text);
    await tester.pump();
  }

  CupertinoTextField body(WidgetTester tester) => tester
      .widget<CupertinoTextField>(find.byKey(const ValueKey('compose-body')));

  Future<void> confirmSend(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(CupertinoButton, 'Send'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Send'));
    await tester.pump();
  }

  for(final outcome in DeliveryStatus.values){
    testWidgets('Mac production compose returns only for confirmed ${outcome.name}', (tester) async{
      final actions=_ComposeActions()..nextSend=Future.value(outcome);
      await tester.pumpWidget(CupertinoApp(home:Builder(builder:(context)=>CupertinoPageScaffold(
        child:CupertinoButton(child:const Text('Mailbox fixture'),onPressed:()=>openComposePage(context:context,
          directory:'/fixture/work',account:account,actions:actions,initial:readyDraft))))));
      await tester.tap(find.text('Mailbox fixture')); await tester.pumpAndSettle();
      await confirmSend(tester);
      expect(find.byType(ComposePage),findsOneWidget);
      await tester.pump(const Duration(seconds:5));await tester.pumpAndSettle();
      expect(actions.sends,1);
      expect(find.byType(ComposePage),outcome==DeliveryStatus.sent?findsNothing:findsOneWidget);
      if(outcome==DeliveryStatus.sent)expect(find.text('Mailbox fixture'),findsOneWidget);
      await tester.pumpWidget(const SizedBox());actions.dispose();
    },skip:!Platform.isMacOS);
  }

  testWidgets('holds one frozen request for the full five-second undo window', (
    tester,
  ) async {
    final actions = _ComposeActions();
    await show(tester, actions, initial: readyDraft);
    await confirmSend(tester);
    expect(actions.sends, 0);
    expect(find.byKey(const ValueKey('undo-send')), findsOneWidget);
    expect(body(tester).enabled, isFalse);
    expect(
      tester
          .widget<CupertinoButton>(
            find.widgetWithText(CupertinoButton, 'Save draft'),
          )
          .onPressed,
      isNull,
    );
    await tester.pump(const Duration(milliseconds: 4999));
    expect(actions.sends, 0);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpAndSettle();
    expect(actions.sends, 1);
    expect(actions.sent!.to, readyDraft.to);
    expect(actions.sent!.cc, readyDraft.cc);
    expect(actions.sent!.bcc, readyDraft.bcc);
    expect(actions.sent!.subject, readyDraft.subject);
    expect(actions.sent!.bodyText, readyDraft.bodyText);
    expect(actions.sent!.inReplyTo, readyDraft.inReplyTo);
    expect(actions.sent!.attachmentIds, ['file']);
    await tester.pump(const Duration(seconds: 20));
    expect(actions.sends, 1);
    expect(actions.saves, isEmpty);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  for (final action in ['Undo', 'Escape', 'Close', 'Back']) {
    testWidgets('$action cancels an unsent request and retains the composer', (
      tester,
    ) async {
      final actions = _ComposeActions();
      await show(tester, actions, initial: readyDraft);
      await confirmSend(tester);
      switch (action) {
        case 'Undo':
          await tester.tap(find.byKey(const ValueKey('undo-send')));
        case 'Escape':
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        case 'Close':
          await tester.tap(find.widgetWithText(CupertinoButton, 'Close'));
        case 'Back':
          await tester.binding.handlePopRoute();
      }
      await tester.pumpAndSettle();
      expect(find.text('Send cancelled. Continue editing.'), findsOneWidget);
      expect(find.text('Discard unsaved changes?'), findsNothing);
      expect(body(tester).enabled, isTrue);
      expect(body(tester).controller!.text, readyDraft.bodyText);
      expect(find.text('fixture.txt'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      expect(actions.sends, 0);
      expect(actions.cleaned, isEmpty);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    });
  }

  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
    AppLifecycleState.detached,
  ]) {
    testWidgets('$state cancels the pending send without sending on resume', (
      tester,
    ) async {
      final actions = _ComposeActions();
      await show(tester, actions, initial: readyDraft);
      await confirmSend(tester);
      tester.binding.setTestLifecycleState(state);
      await tester.pump(const Duration(seconds: 10));
      tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(actions.sends, 0);
      expect(body(tester).controller!.text, readyDraft.bodyText);
      expect(find.text('Send cancelled. Continue editing.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    });
  }

  for (final change in ['revoke', 'replace', 'dispose']) {
    testWidgets('$change invalidates the unsent request before dispatch', (
      tester,
    ) async {
      final actions = _ComposeActions();
      await show(tester, actions, initial: readyDraft);
      await confirmSend(tester);
      switch (change) {
        case 'revoke':
          actions.revoke();
        case 'replace':
          await show(
            tester,
            actions,
            initial: readyDraft,
            directory: '/fixture/other',
          );
        case 'dispose':
          await tester.pumpWidget(const SizedBox());
      }
      await tester.pump(const Duration(seconds: 10));
      expect(actions.sends, 0);
      expect(find.byKey(const ValueKey('undo-send')), findsNothing);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    });
  }

  for (final retry in [false, true]) {
    testWidgets(
      'undo while saving ${retry ? 'preserves a new send' : 'stops a late send'}',
      (tester) async {
        final pending = Completer<ComposeDraft>();
        final actions = _ComposeActions()..nextSave = pending.future;
        await show(tester, actions, initial: readyDraft);
        await enter(tester, 'compose-body', 'Saving input');
        await tester.pump(const Duration(seconds: 3));
        final saved = actions.saved!;
        await confirmSend(tester);
        await tester.tap(find.byKey(const ValueKey('undo-send')));
        await tester.pump();
        if (retry) {
          await enter(tester, 'compose-body', 'New confirmed input');
          await confirmSend(tester);
        }
        pending.complete(_draftFor(saved));
        await tester.pumpAndSettle();
        expect(actions.sends, 0);
        if (retry) {
          expect(find.byKey(const ValueKey('undo-send')), findsOneWidget);
        }
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(actions.sends, retry ? 1 : 0);
        if (retry) expect(actions.sent!.bodyText, 'New confirmed input');
        await tester.pumpWidget(const SizedBox());
        actions.dispose();
      },
    );
  }

  testWidgets('suspension while awaiting a draft save invalidates the send', (
    tester,
  ) async {
    final saved = Completer<ComposeDraft>();
    final actions = _ComposeActions()..nextSave = saved.future;
    await show(tester, actions, initial: readyDraft);
    await enter(tester, 'compose-body', 'Not dispatched');
    await tester.pump(const Duration(seconds: 3));
    await confirmSend(tester);
    tester.binding.setTestLifecycleState(AppLifecycleState.inactive);
    saved.complete(_draftFor(actions.saved!));
    await tester.pump();
    tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(actions.sends, 0);
    expect(body(tester).enabled, isTrue);
    expect(body(tester).controller!.text, 'Not dispatched');
    expect(find.byKey(const ValueKey('undo-send')), findsNothing);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets('dismissing confirmation creates no pending send', (
    tester,
  ) async {
    final actions = _ComposeActions();
    await show(tester, actions, initial: readyDraft);
    await tester.tap(find.widgetWithText(CupertinoButton, 'Send'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Cancel'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 10));
    expect(actions.sends, 0);
    expect(find.byKey(const ValueKey('undo-send')), findsNothing);
    expect(body(tester).enabled, isTrue);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets('a stale confirmation while inactive cannot queue submission', (
    tester,
  ) async {
    final actions = _ComposeActions();
    await show(tester, actions, initial: readyDraft);
    await tester.tap(find.widgetWithText(CupertinoButton, 'Send'));
    await tester.pumpAndSettle();
    tester.binding.setTestLifecycleState(AppLifecycleState.inactive);
    await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Send'));
    await tester.pump();
    tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(actions.sends, 0);
    expect(find.byKey(const ValueKey('undo-send')), findsNothing);
    expect(body(tester).enabled, isTrue);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets('leaving the current route cancels a pending send', (
    tester,
  ) async {
    final actions = _ComposeActions();
    await show(tester, actions, initial: readyDraft);
    await confirmSend(tester);
    final navigator = Navigator.of(tester.element(find.byType(ComposePage)));
    unawaited(
      navigator.push<void>(
        CupertinoPageRoute(
          builder: (_) =>
              const CupertinoPageScaffold(child: Text('Another route')),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    navigator.pop();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 10));
    expect(actions.sends, 0);
    expect(find.text('Send cancelled. Continue editing.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets(
    'a dispatched request has no undo and keeps its uncertain receipt',
    (tester) async {
      final receipt = Completer<DeliveryStatus>();
      final actions = _ComposeActions()..nextSend = receipt.future;
      await show(tester, actions, initial: readyDraft);
      await confirmSend(tester);
      await tester.pump(const Duration(seconds: 5));
      expect(actions.sends, 1);
      expect(find.byKey(const ValueKey('undo-send')), findsNothing);
      expect(
        tester
            .widget<CupertinoButton>(
              find.widgetWithText(CupertinoButton, 'Close'),
            )
            .onPressed,
        isNull,
      );
      actions.revoke();
      receipt.complete(DeliveryStatus.outcomeUnknown);
      await tester.pumpAndSettle();
      expect(find.textContaining('Delivery is uncertain'), findsOneWidget);
      expect(find.text('Send cancelled. Continue editing.'), findsNothing);
      await tester.pump(const Duration(seconds: 10));
      expect(actions.sends, 1);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'failed dispatch preserves input and requires a fresh confirmation',
    (tester) async {
      final actions = _ComposeActions()..failSend = true;
      await show(tester, actions, initial: readyDraft);
      await confirmSend(tester);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.textContaining('Not sent. Check recipients'), findsOneWidget);
      expect(find.textContaining('private transport fixture'), findsNothing);
      expect(body(tester).controller!.text, readyDraft.bodyText);
      await tester.pump(const Duration(seconds: 20));
      expect(actions.sends, 1);
      actions.failSend = false;
      await confirmSend(tester);
      expect(actions.sends, 1);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(actions.sends, 2);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets('reply editor and autosave keep the preview and include toggle independent', (tester) async {
    final phone = defaultTargetPlatform == TargetPlatform.iOS;
    final actions = _ComposeActions()..signature = 'Fixture signature';
    final quote = ComposeQuote.fromOriginal(
      fromName: 'Original author',
      fromAddress: 'source@example.invalid',
      bodyText: 'Original plain',
      bodyHtml: '<p>Original <strong>formatted</strong></p><table><tr><td>cell</td></tr></table>',
    )!;
    tester.view.physicalSize = phone ? const Size(375, 680) : const Size(950, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await show(tester, actions, initial: ComposeDraft(
      to: const ['source@example.invalid'], cc: const [], bcc: const [],
      subject: 'Re: fixture', bodyText: '', quote: quote,
      inReplyTo: '<fixture@example.invalid>', attachments: const [],
    ));
    expect(body(tester).controller!.text, '\n\n--\nFixture signature');
    final previewButton = find.byKey(const ValueKey('compose-preview-quote'));
    final includeSwitch = find.byKey(const ValueKey('compose-include-quote'));
    final preview = find.byKey(const ValueKey('compose-quote-preview'));
    expect(preview, findsNothing);
    await tester.ensureVisible(previewButton);
    await tester.pumpAndSettle();
    await tester.tap(previewButton);
    await tester.pumpAndSettle();
    expect(preview, findsOneWidget);
    expect(body(tester).controller!.text, isNot(contains('Original')));
    expect(actions.saves, isEmpty);
    await tester.ensureVisible(includeSwitch);
    await tester.pumpAndSettle();
    await tester.tap(includeSwitch);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(preview, findsNothing);
    expect(actions.saved!.quote, isNull);
    expect(actions.saved!.bodyText, contains('Fixture signature'));
    await tester.tap(includeSwitch);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(actions.saved!.quote, quote);
    expect(actions.saved!.bodyHtml, isNull);

    await enter(tester, 'compose-body', 'New body <literal>\n— Signature');
    await tester.ensureVisible(find.widgetWithText(CupertinoButton, 'Send'));
    await tester.pumpAndSettle();
    await confirmSend(tester);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(actions.sent!.quote, quote);
    expect(actions.sent!.bodyText, 'New body <literal>\n— Signature');
    expect(actions.sent!.inReplyTo, '<fixture@example.invalid>');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.macOS}));

  testWidgets('untouched signature does not create an automatic draft', (
    tester,
  ) async {
    final actions = _ComposeActions()..signature = 'Fixture signature';
    await show(tester, actions);
    await tester.pump(const Duration(seconds: 10));
    expect(actions.saves, isEmpty);
    expect(body(tester).controller!.text, '\n\n--\nFixture signature');
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets('autosave debounces edits and does not repeat clean snapshots', (
    tester,
  ) async {
    final actions = _ComposeActions();
    await show(tester, actions);
    await enter(tester, 'compose-body', 'First');
    await tester.pump(const Duration(seconds: 2));
    expect(actions.saves, isEmpty);
    await enter(tester, 'compose-body', 'Latest literal <b>text</b> 中文');
    await tester.pump(const Duration(milliseconds: 2999));
    expect(actions.saves, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(actions.saves, hasLength(1));
    expect(actions.saves.single.$1, '/fixture/work');
    expect(actions.saves.single.$2, 'work');
    expect(actions.saved!.bodyText, 'Latest literal <b>text</b> 中文');
    expect(find.text('Draft saved.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    expect(actions.saves, hasLength(1));
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets(
    'in-flight edits queue one snapshot with returned attachment IDs',
    (tester) async {
      final pending = Completer<ComposeDraft>();
      final actions = _ComposeActions()..nextSave = pending.future;
      const initial = ComposeDraft(
        draftId: 'previous-draft',
        to: [],
        cc: [],
        bcc: [],
        subject: '',
        bodyText: '',
        attachments: [
          ComposeFile(id: 'old-file', filename: 'file.txt', size: 1),
        ],
      );
      await show(tester, actions, initial: initial);
      await enter(tester, 'compose-body', 'Saving');
      await tester.pump(const Duration(seconds: 3));
      expect(actions.saves, hasLength(1));
      expect(body(tester).enabled, isTrue);
      expect(
        tester
            .widget<CupertinoButton>(
              find.descendant(of: find.byKey(const ValueKey('compose-attachment-old-file')), matching: find.byType(CupertinoButton)),
            )
            .onPressed,
        isNull,
      );
      await enter(tester, 'compose-body', 'Newer text');
      await tester.pump(const Duration(seconds: 5));
      expect(actions.saves, hasLength(1));
      pending.complete(
        _draftFor(
          actions.saved!,
          attachments: const [
            ComposeFile(id: 'persisted-file', filename: 'file.txt', size: 1),
          ],
        ),
      );
      await tester.pump();
      expect(body(tester).controller!.text, 'Newer text');
      expect(find.text('Draft saved.'), findsNothing);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(actions.saves, hasLength(2));
      expect(actions.saved!.draftId, 'draft');
      expect(actions.saved!.attachmentIds, ['persisted-file']);
      expect(actions.saved!.bodyText, 'Newer text');
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'failed autosave retains text and waits for an edit or manual retry',
    (tester) async {
      final actions = _ComposeActions()..failSave = true;
      await show(tester, actions);
      await enter(tester, 'compose-body', 'Private input');
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(actions.saves, hasLength(1));
      expect(body(tester).controller!.text, 'Private input');
      expect(find.textContaining('Could not save the draft'), findsOneWidget);
      await tester.pump(const Duration(seconds: 30));
      expect(actions.saves, hasLength(1));
      actions.failSave = false;
      final save = find.widgetWithText(CupertinoButton, 'Save draft');
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(actions.saves, hasLength(2));
      expect(find.text('Draft saved.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'lifecycle flush saves dirty input without duplicating clean saves',
    (tester) async {
      final actions = _ComposeActions();
      await show(tester, actions);
      await enter(tester, 'compose-body', 'Before suspension');
      tester.binding.setTestLifecycleState(AppLifecycleState.inactive);
      await tester.pump();
      expect(actions.saves, hasLength(1));
      tester.binding.setTestLifecycleState(AppLifecycleState.paused);
      await tester.pump();
      expect(actions.saves, hasLength(1));
      tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'paused editing retains input and exposes recovery without revoking the composer',
    (tester) async {
      final actions = _ComposeActions();
      await show(tester, actions);
      await enter(tester, 'compose-body', 'Retain during background handoff');
      actions.pauseEditing(true);
      await tester.pump();
      expect(body(tester).controller!.text, 'Retain during background handoff');
      expect(find.text('Retry editing access'), findsOneWidget);
      actions.pauseEditing(false);
      await tester.pump();
      expect(body(tester).controller!.text, 'Retain during background handoff');
      expect(find.text('Retry editing access'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets('automatic saves wait for active input-method composition', (
    tester,
  ) async {
    final actions = _ComposeActions();
    await show(tester, actions);
    body(tester).controller!.value = const TextEditingValue(
      text: '拼',
      selection: TextSelection.collapsed(offset: 1),
      composing: TextRange(start: 0, end: 1),
    );
    await tester.pump(const Duration(seconds: 3));
    expect(actions.saves, isEmpty);
    body(tester).controller!.clearComposing();
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(actions.saved!.bodyText, '拼');
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets(
    'confirmed sends await autosave and cannot recreate the sent draft',
    (tester) async {
      final pending = Completer<ComposeDraft>();
      final actions = _ComposeActions()..nextSave = pending.future;
      await show(tester, actions);
      await enter(tester, 'compose-body', 'Older text');
      await tester.pump(const Duration(seconds: 3));
      await enter(tester, 'compose-body', 'Latest outgoing text');
      await tester.tap(find.widgetWithText(CupertinoButton, 'Send'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Send'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(actions.sends, 0);
      pending.complete(_draftFor(actions.saved!));
      await tester.pumpAndSettle();
      expect(actions.sends, 0);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(actions.sends, 1);
      expect(actions.sent!.draftId, 'draft');
      expect(actions.sent!.bodyText, 'Latest outgoing text');
      await tester.pump(const Duration(seconds: 10));
      expect(actions.saves, hasLength(1));
      expect(actions.sends, 1);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'close waits for autosave before offering to discard newer edits',
    (tester) async {
      final pending = Completer<ComposeDraft>();
      final actions = _ComposeActions()..nextSave = pending.future;
      await show(tester, actions);
      await enter(tester, 'compose-body', 'Saving');
      await tester.pump(const Duration(seconds: 3));
      await enter(tester, 'compose-body', 'Not saved yet');
      await tester.tap(find.widgetWithText(CupertinoButton, 'Close'));
      await tester.pump();
      expect(find.text('Discard unsaved changes?'), findsNothing);
      pending.complete(_draftFor(actions.saved!));
      await tester.pumpAndSettle();
      expect(find.text('Discard unsaved changes?'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      expect(actions.saves, hasLength(1));
      await tester.tap(
        find.widgetWithText(CupertinoDialogAction, 'Keep editing'),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(actions.saved!.bodyText, 'Not saved yet');
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'replaced profile rejects late saves and cleans only original staging',
    (tester) async {
      final pending = Completer<ComposeDraft>();
      final actions = _ComposeActions()..nextSave = pending.future;
      const initial = ComposeDraft(
        to: [],
        cc: [],
        bcc: [],
        subject: '',
        bodyText: '',
        attachments: [
          ComposeFile(id: 'temporary', filename: 'file.txt', size: 1),
        ],
      );
      await show(tester, actions, initial: initial);
      await enter(tester, 'compose-body', 'Original profile');
      await tester.pump(const Duration(seconds: 3));
      await show(
        tester,
        actions,
        initial: initial,
        directory: '/fixture/replaced',
        settle: false,
      );
      pending.complete(_draftFor(actions.saved!));
      await tester.pumpAndSettle();
      expect(body(tester).controller!.text, isEmpty);
      expect(find.text('Draft saved.'), findsNothing);
      expect(find.textContaining('Editing access ended'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      expect(actions.saves, hasLength(1));
      expect(actions.saves.single.$1, '/fixture/work');
      await tester.pumpWidget(const SizedBox());
      expect(actions.cleaned, [('/fixture/work', 'work', 'temporary')]);
      actions.dispose();
    },
  );

  testWidgets('revocation and disposal cancel undispatched automatic saves', (
    tester,
  ) async {
    final revoked = _ComposeActions();
    await show(tester, revoked);
    await enter(tester, 'compose-body', 'Before revocation');
    revoked.revoke();
    await tester.pump(const Duration(seconds: 10));
    expect(revoked.saves, isEmpty);
    await tester.pumpWidget(const SizedBox());
    revoked.dispose();
    final disposed = _ComposeActions();
    await show(tester, disposed);
    await enter(tester, 'compose-body', 'Before disposal');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
    expect(disposed.saves, isEmpty);
    disposed.dispose();
  });

  for (final revoke in [true, false]) {
    testWidgets(
      '${revoke ? 'revocation' : 'disposal'} ignores an in-flight save completion',
      (tester) async {
        final pending = Completer<ComposeDraft>();
        final actions = _ComposeActions()..nextSave = pending.future;
        await show(tester, actions);
        await enter(tester, 'compose-body', 'Private in-flight input');
        await tester.pump(const Duration(seconds: 3));
        final request = actions.saved!;
        if (revoke) {
          actions.revoke();
        } else {
          await tester.pumpWidget(const SizedBox());
        }
        pending.complete(_draftFor(request));
        await tester.pumpAndSettle();
        if (revoke) {
          expect(body(tester).controller!.text, isEmpty);
          expect(find.text('Draft saved.'), findsNothing);
        }
        await tester.pump(const Duration(seconds: 10));
        expect(actions.saves, hasLength(1));
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        actions.dispose();
      },
    );
  }

  testWidgets('recipient chips expand to the same field and remove just the chosen address', (tester) async {
    final actions = _ComposeActions();
    await show(tester, actions, initial: const ComposeDraft(to:['a@example.invalid','b@example.invalid'],cc:[],bcc:[],subject:'Draft',bodyText:'Text',attachments:[]));
    final copy = find.byKey(const ValueKey('compose-copy-fields'));
    expect(find.byKey(const ValueKey('compose-cc')),findsNothing);
    await tester.tap(copy);await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('compose-cc')),findsOneWidget);
    expect(find.byKey(const ValueKey('compose-bcc')),findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('compose-to-remove-0')));
    await tester.pumpAndSettle();
    expect(find.text('a@example.invalid'),findsNothing);
    expect(find.text('b@example.invalid'),findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('compose-to-chip-0')));
    await tester.pumpAndSettle();
    final editable=tester.widget<CupertinoTextField>(find.byKey(const ValueKey('compose-to')));
    expect(editable.controller!.text,'b@example.invalid');
    expect(editable.focusNode!.hasFocus,isTrue);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });
  testWidgets('compact phone with larger text and simulated keyboard can reach message and commands', (tester) async {
    final actions=_ComposeActions();
    tester.view.physicalSize=const Size(330,590);
    tester.view.devicePixelRatio=1;
    tester.platformDispatcher.textScaleFactorTestValue=1.65;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await show(tester,actions);
    expect(tester.takeException(),isNull);
    await tester.tap(find.byKey(const ValueKey('compose-copy-fields')));
    await tester.pumpAndSettle();expect(tester.takeException(),isNull);
    tester.view.viewInsets=const FakeViewPadding(bottom:223);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();expect(tester.takeException(),isNull);
    final body=find.byKey(const ValueKey('compose-body'));
    await tester.ensureVisible(body);await tester.pumpAndSettle();expect(tester.takeException(),isNull);
    final actionsBar=find.byKey(const ValueKey('compose-command-bar'));
    await tester.ensureVisible(actionsBar);await tester.pumpAndSettle();expect(tester.takeException(),isNull);
    await tester.pumpWidget(const SizedBox());actions.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('failed saves preserve literal input and selected sender scope', (
    tester,
  ) async {
    final actions = _ComposeActions()..failSave = true;
    await show(tester, actions);
    await enter(
      tester,
      'compose-to',
      'one@example.invalid, two@example.invalid',
    );
    await enter(tester, 'compose-body', 'Literal <script>text</script>\n中文');
    final save = find.widgetWithText(CupertinoButton, 'Save draft');
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(actions.saved!.to, ['one@example.invalid', 'two@example.invalid']);
    expect(actions.saved!.bodyText, 'Literal <script>text</script>\n中文');
    expect(
      tester
          .widget<CupertinoTextField>(
            find.byKey(const ValueKey('compose-body')),
          )
          .controller!
          .text,
      actions.saved!.bodyText,
    );
    expect(find.textContaining('Could not save the draft'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets(
    'unknown delivery requires confirmation and disables further sends',
    (tester) async {
      final actions = _ComposeActions();
      await show(tester, actions);
      await enter(tester, 'compose-to', 'one@example.invalid');
      final send = find.widgetWithText(CupertinoButton, 'Send');
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(actions.sends, 0);
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Send'));
      await tester.pumpAndSettle();
      expect(actions.sends, 0);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(actions.sends, 1);
      expect(tester.widget<CupertinoButton>(send).onPressed, isNull);
      expect(find.textContaining('Delivery is uncertain'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets('revoking editing clears draft content and disables saves', (
    tester,
  ) async {
    final actions = _ComposeActions();
    await show(tester, actions);
    await enter(tester, 'compose-body', 'private draft');
    actions.revoke();
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<CupertinoTextField>(
            find.byKey(const ValueKey('compose-body')),
          )
          .controller!
          .text,
      isEmpty,
    );
    expect(
      tester
          .widget<CupertinoButton>(
            find.widgetWithText(CupertinoButton, 'Save draft'),
          )
          .onPressed,
      isNull,
    );
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });
}
