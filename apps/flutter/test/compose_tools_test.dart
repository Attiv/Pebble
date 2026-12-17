import 'dart:convert';
import 'dart:typed_data';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:file_selector/file_selector.dart' show XTypeGroup;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_quill/flutter_quill.dart' show ChangeSource;
import 'package:pebble/compose_page.dart';
import 'package:pebble/compose_body_editor.dart';
import 'package:pebble/compose_tools_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/legacy_compose_preferences.dart';
import 'package:pebble/rust_api.dart';

class _ToolsActions extends ProfileMailActions {
  bool enabled = true;
  String signature = 'Fixture signature';
  String? signatureHtml;
  bool failSignature = false;
  bool failTemplate = false;
  bool failTemplateUpdate = false;
  int? failImportAt;
  int imports = 0;
  bool signaturePresent = true;
  final importedTemplates = <SavedEmailTemplate>[];
  int signatureReads = 0;
  String? updatedTemplateId;
  final savedTemplates = <(String, String, String)>[];
  ComposeRequest? savedDraft;
  final template = const SavedEmailTemplate(
    id: 'template',
    name: 'Saved template',
    subject: 'Template subject',
    bodyText: 'Literal <b>text</b>\n中文',
    createdAt: 1,
  );
  @override
  bool get authorized => enabled;
  void revoke() {
    enabled = false;
    notifyListeners();
  }

  @override
  Future<SavedEmailSignature> getEmailSignature({
    required String directory,
    required String accountId,
    required bool Function() isCurrent,
  }) async {
    signatureReads++;
    return SavedEmailSignature(bodyText: signature, bodyHtml: signatureHtml);
  }

  @override
  Future<List<SavedEmailTemplate>> listEmailTemplates({
    required String directory,
    required String accountId,
    required bool Function() isCurrent,
  }) async => [template, ...importedTemplates];

  @override
  Future<SavedEmailTemplate> importEmailTemplate({
    required String directory,
    required String accountId,
    required String name,
    required String subject,
    required String bodyHtml,
    required bool Function() isCurrent,
  }) async {
    imports++;
    if (imports == failImportAt) throw StateError('fixture');
    final existing = importedTemplates
        .where(
          (saved) =>
              saved.name == name &&
              saved.subject == subject &&
              saved.bodyHtml == bodyHtml,
        )
        .firstOrNull;
    if (existing != null) return existing;
    final saved = SavedEmailTemplate(
      id: 'import-$imports',
      name: name,
      subject: subject,
      bodyText: 'Imported fixture',
      bodyHtml: bodyHtml,
      createdAt: 2,
    );
    importedTemplates.add(saved);
    return saved;
  }

  @override
  Future<String> migrateEmailSignatureIfAbsent({
    required String directory,
    required String accountId,
    required String signature,
    required bool Function() isCurrent,
  }) async {
    if (!signaturePresent) {
      this.signature = signature;
      signaturePresent = true;
    }
    return this.signature;
  }

  @override
  Future<void> setEmailSignature({
    required String directory,
    required String accountId,
    required String signature,
    String? signatureHtml,
    required bool Function() isCurrent,
  }) async {
    if (failSignature) throw StateError('fixture');
    this.signature = signature;
    this.signatureHtml = signatureHtml;
  }

  @override
  Future<SavedEmailTemplate> saveEmailTemplate({
    required String directory,
    required String accountId,
    required String name,
    required String subject,
    required String bodyText,
    String? bodyHtml,
    bool deduplicateByContent = false,
    required bool Function() isCurrent,
  }) async {
    if (failTemplate) throw StateError('fixture');
    savedTemplates.add((name, subject, bodyText));
    return SavedEmailTemplate(
      id: 'new',
      name: name.trim(),
      subject: subject,
      bodyText: bodyText,
      bodyHtml: bodyHtml,
      createdAt: 2,
    );
  }

  @override
  Future<SavedEmailTemplate> updateEmailTemplate({
    required String directory,
    required String accountId,
    required String templateId,
    required String name,
    required String subject,
    required String bodyText,
    String? bodyHtml,
    required bool Function() isCurrent,
  }) async {
    if (failTemplateUpdate) throw StateError('fixture');
    updatedTemplateId = templateId;
    return SavedEmailTemplate(
      id: templateId,
      name: name.trim(),
      subject: subject,
      bodyText: bodyText,
      bodyHtml: bodyHtml,
      createdAt: template.createdAt,
    );
  }

  @override
  Future<ComposeDraft> saveCompose({
    required String directory,
    required String accountId,
    required ComposeRequest request,
    required bool Function() isCurrent,
  }) async {
    savedDraft = request;
    return ComposeDraft(
      draftId: 'draft',
      to: request.to,
      cc: request.cc,
      bcc: request.bcc,
      subject: request.subject,
      bodyText: request.bodyText,
      bodyHtml: request.bodyHtml,
      attachments: [],
    );
  }
}

void main() {
  const account = AccountSummary(
    id: 'work',
    email: 'work@example.invalid',
    displayName: 'Work',
    provider: 'pop3',
  );
  Future<void> show(
    WidgetTester tester,
    _ToolsActions actions, {
    ComposeDraft initial = emptyComposeDraft,
    bool tools = false,
    Future<({String name, Uint8List bytes})?> Function({
      required int maximumBytes,
      List<XTypeGroup> types,
    })?
    pick,
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        home: tools
            ? ComposeToolsPage(
                directory: '/fixture/work',
                account: account,
                actions: actions,
                subject: 'Current subject',
                bodyText: 'Private draft snapshot',
                pickLegacyPreferences:
                    pick ??
                    ({
                      required maximumBytes,
                      types = const <XTypeGroup>[],
                    }) async => null,
              )
            : ComposePage(
                key: ValueKey(initial.draftId ?? 'new'),
                directory: '/fixture/work',
                account: account,
                actions: actions,
                initial: initial,
              ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> reveal(WidgetTester tester, Finder finder) async {
    if (finder.evaluate().isEmpty) {
      final scrollable = find.byType(Scrollable).first;
      tester.state<ScrollableState>(scrollable).position.jumpTo(0);
      await tester.pump();
      await tester.scrollUntilVisible(finder, 250, scrollable: scrollable);
    }
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await reveal(tester, finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester, String key, String value) async {
    final field = find.byKey(ValueKey(key));
    await reveal(tester, field);
    await tester.enterText(field, value);
    await tester.pumpAndSettle();
  }

  String text(WidgetTester tester, String key) => tester
      .widget<CupertinoTextField>(find.byKey(ValueKey(key)))
      .controller!
      .text;

  testWidgets(
    'new composes insert the account signature once; saved drafts keep their body',
    (tester) async {
      final actions = _ToolsActions();
      await show(tester, actions);
      expect(text(tester, 'compose-body'), '\n\n--\nFixture signature');
      expect(actions.signatureReads, 1);
      await tester.pumpAndSettle();
      expect(actions.signatureReads, 1);
      await show(
        tester,
        actions,
        initial: const ComposeDraft(
          draftId: 'restored',
          to: [],
          cc: [],
          bcc: [],
          subject: 'Saved',
          bodyText: 'Saved body\n--\nOriginal signature',
          attachments: [],
        ),
      );
      expect(
        text(tester, 'compose-body'),
        'Saved body\n--\nOriginal signature',
      );
      expect(actions.signatureReads, 1);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets('template saves require a name and retain input on failure', (
    tester,
  ) async {
    final actions = _ToolsActions()..failTemplate = true;
    await show(tester, actions, tools: true);
    final save = find.byKey(const ValueKey('save-email-template'));
    await tap(tester, save);
    await reveal(tester, find.text('Enter a template name.'));
    expect(find.text('Enter a template name.'), findsOneWidget);
    await enter(tester, 'email-template-name', 'Current template');
    await tap(tester, save);
    expect(text(tester, 'email-template-name'), 'Current template');
    expect(actions.savedTemplates, isEmpty);
    actions.failTemplate = false;
    await tap(tester, save);
    expect(actions.savedTemplates.single, (
      'Current template',
      'Current subject',
      'Private draft snapshot',
    ));
    expect(text(tester, 'email-template-name'), isEmpty);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets(
    'formatted signatures save text and HTML, retaining edits after failure',
    (tester) async {
      final actions = _ToolsActions()..failSignature = true;
      await show(tester, actions, tools: true);
      await enter(tester, 'email-signature', 'Formatted work');
      await tap(tester, find.byKey(const ValueKey('email-signature-format')));
      final controller = tester
          .widget<ComposeBodyEditor>(find.byType(ComposeBodyEditor))
          .controller;
      final editor = controller.editor!;
      editor.updateSelection(
        const TextSelection(baseOffset: 0, extentOffset: 9),
        ChangeSource.local,
      );
      await tester.pumpAndSettle();
      await tap(tester, find.byKey(const ValueKey('email-signature-bold')));
      await tap(tester, find.byKey(const ValueKey('save-email-signature')));
      expect(controller.text, 'Formatted work');
      expect(actions.signature, 'Fixture signature');
      actions.failSignature = false;
      await tap(tester, find.byKey(const ValueKey('save-email-signature')));
      expect(actions.signature, 'Formatted work');
      expect(actions.signatureHtml, contains('<strong>Formatted</strong>'));
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'new composes preserve rich signature formatting in saved content',
    (tester) async {
      final actions = _ToolsActions()
        ..signatureHtml = '<p><strong>Fixture signature</strong></p>';
      await show(tester, actions);
      final controller = tester
          .widget<ComposeBodyEditor>(find.byType(ComposeBodyEditor))
          .controller;
      expect(controller.text, '\n\n--\nFixture signature');
      expect(
        controller.bodyHtml,
        contains('<strong>Fixture signature</strong>'),
      );
      await tap(tester, find.widgetWithText(CupertinoButton, 'Save draft'));
      expect(
        actions.savedDraft!.bodyHtml,
        contains('<strong>Fixture signature</strong>'),
      );
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'applying a template confirms replacement and preserves recipients',
    (tester) async {
      final actions = _ToolsActions();
      await show(tester, actions);
      await enter(tester, 'compose-to', 'recipient@example.invalid');
      await enter(tester, 'compose-subject', 'Keep subject');
      await enter(tester, 'compose-body', 'Keep body');
      await tap(tester, find.byKey(const ValueKey('open-compose-tools')));
      await tap(tester, find.widgetWithText(CupertinoButton, 'Use template'));
      expect(find.text('Replace subject and message?'), findsOneWidget);
      await tap(tester, find.widgetWithText(CupertinoDialogAction, 'Cancel'));
      expect(text(tester, 'compose-body'), 'Keep body');
      await tap(tester, find.byKey(const ValueKey('open-compose-tools')));
      await tap(tester, find.widgetWithText(CupertinoButton, 'Use template'));
      await tap(tester, find.widgetWithText(CupertinoDialogAction, 'Replace'));
      expect(text(tester, 'compose-subject'), 'Template subject');
      expect(text(tester, 'compose-body'), 'Literal <b>text</b>\n中文');
      expect(find.byKey(const ValueKey('compose-to-chip-0')), findsOneWidget);
      expect(find.text('recipient@example.invalid'), findsOneWidget);
      await tap(tester, find.widgetWithText(CupertinoButton, 'Save draft'));
      expect(actions.savedDraft!.bodyText, 'Literal <b>text</b>\n中文');
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets('editing a template updates its existing ID and list entry', (
    tester,
  ) async {
    final actions = _ToolsActions();
    await show(tester, actions, tools: true);
    await tap(
      tester,
      find.byKey(const ValueKey('edit-email-template-template')),
    );
    expect(text(tester, 'edit-template-name'), 'Saved template');
    expect(text(tester, 'edit-template-subject'), 'Template subject');
    expect(text(tester, 'edit-template-body'), 'Literal <b>text</b>\n中文');
    await enter(tester, 'edit-template-name', 'Updated template');
    await enter(tester, 'edit-template-subject', 'Updated subject');
    await enter(tester, 'edit-template-body', 'Updated body');
    await tap(tester, find.byKey(const ValueKey('update-email-template')));
    expect(actions.updatedTemplateId, 'template');
    expect(find.text('Updated template'), findsOneWidget);
    expect(find.text('Updated subject'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets('template edit failure retains input and can be retried', (
    tester,
  ) async {
    final actions = _ToolsActions()..failTemplateUpdate = true;
    await show(tester, actions, tools: true);
    await tap(
      tester,
      find.byKey(const ValueKey('edit-email-template-template')),
    );
    await enter(tester, 'edit-template-name', 'Retry this edit');
    await tap(tester, find.byKey(const ValueKey('update-email-template')));
    expect(text(tester, 'edit-template-name'), 'Retry this edit');
    expect(
      find.text(
        'The template could not be saved. Your input is retained; check profile access and content length, then retry.',
      ),
      findsOneWidget,
    );
    actions.failTemplateUpdate = false;
    await tap(tester, find.byKey(const ValueKey('update-email-template')));
    expect(find.text('Retry this edit'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets(
    'legacy import keeps completed templates on failure and retries without duplicates',
    (tester) async {
      final actions = _ToolsActions()..failImportAt = 2;
      final bytes = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'format': legacyComposeExportFormat,
            'version': 1,
            'templates': [
              {'name': 'One', 'subject': 'One', 'bodyHtml': '<p>One</p>'},
              {'name': 'Two', 'subject': 'Two', 'bodyHtml': '<p>Two</p>'},
            ],
            'signatures': {'work': 'Old signature', 'foreign': 'Do not import'},
          }),
        ),
      );
      await show(
        tester,
        actions,
        tools: true,
        pick: ({required maximumBytes, types = const <XTypeGroup>[]}) async =>
            (name: 'legacy.json', bytes: bytes),
      );
      final importButton = find.byKey(
        const ValueKey('import-legacy-compose-preferences'),
      );
      await tap(tester, importButton);
      expect(actions.imports, 0);
      await tap(tester, find.widgetWithText(CupertinoDialogAction, 'Import'));
      expect(actions.importedTemplates.length, 1);
      expect(actions.signature, 'Fixture signature');
      expect(find.textContaining('Import did not finish.'), findsOneWidget);
      actions.failImportAt = null;
      await tap(tester, importButton);
      await tap(tester, find.widgetWithText(CupertinoDialogAction, 'Import'));
      expect(actions.importedTemplates.length, 2);
      expect(actions.signature, 'Fixture signature');
      await tester.scrollUntilVisible(
        find.text('Legacy content imported; existing values were kept.'),
        -250,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        find.text('Legacy content imported; existing values were kept.'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'legacy file selection cannot import after authorization is revoked',
    (tester) async {
      final actions = _ToolsActions();
      await show(
        tester,
        actions,
        tools: true,
        pick: ({required maximumBytes, types = const <XTypeGroup>[]}) async {
          actions.revoke();
          return (
            name: 'legacy.json',
            bytes: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'format': legacyComposeExportFormat,
                  'version': 1,
                  'templates': [],
                  'signatures': {'work': 'Old signature'},
                }),
              ),
            ),
          );
        },
      );
      await tap(
        tester,
        find.byKey(const ValueKey('import-legacy-compose-preferences')),
      );
      expect(actions.imports, 0);
      expect(find.text('Import legacy templates and signature?'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets('template edit asks before discarding changes', (tester) async {
    final actions = _ToolsActions();
    await show(tester, actions, tools: true);
    await tap(
      tester,
      find.byKey(const ValueKey('edit-email-template-template')),
    );
    await enter(tester, 'edit-template-name', 'Unsaved');
    await tap(tester, find.byKey(const ValueKey('cancel-email-template-edit')));
    expect(find.text('Discard unsaved changes?'), findsOneWidget);
    await tap(tester, find.text('Keep editing'));
    expect(text(tester, 'edit-template-name'), 'Unsaved');
    await tap(tester, find.byKey(const ValueKey('cancel-email-template-edit')));
    await tap(tester, find.text('Discard changes'));
    expect(find.text('Saved template'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets(
    'revoked editing clears preferences and the captured draft preview',
    (tester) async {
      final actions = _ToolsActions();
      await show(tester, actions, tools: true);
      await enter(tester, 'email-signature', 'Private signature');
      actions.revoke();
      await tester.pumpAndSettle();
      expect(text(tester, 'email-signature'), isEmpty);
      expect(find.text('Private draft snapshot'), findsNothing);
      expect(find.text('Saved template'), findsNothing);
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('save-email-signature')),
            )
            .onPressed,
        isNull,
      );
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );
}
