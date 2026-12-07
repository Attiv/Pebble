import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/attachment_export.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/message_header.dart';
import 'package:pebble/message_html_view.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'support/reader_fixture.dart';
import 'support/webview_fixture.dart';

void main() {
  late FakeWebViewPlatform platform;
  late MessageDetail detail;
  late List<MessagePrivacyMode> modes;

  Future<MessageDetail?> load({
    required String accountId,
    String? folderId,
    required String messageId,
    required MessagePrivacyMode privacyMode,
  }) async {
    expect((accountId, folderId, messageId), ('work', 'archive', 'message'));
    modes.add(privacyMode);
    return detail;
  }

  Future<void> pumpReader(
    WidgetTester tester, {
    Size size = const Size(1200, 900),
    double textScale = 1,
    bool dark = false,
    ExportAttachment? save,
    ExportAttachment? share,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      CupertinoApp(
        theme: CupertinoThemeData(
          brightness: dark ? Brightness.dark : Brightness.light,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: MessageDetailPage(
          accountId: 'work',
          folderId: 'archive',
          messageId: 'message',
          loadMessageDetail: load,
          saveAttachment: save ?? exportProfileAttachment,
          shareAttachment: share ?? shareProfileAttachment,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> console(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('message-reading-theme')));
    await tester.pumpAndSettle();
    final action = find.byKey(const ValueKey('reading-theme-console'));
    await tester.ensureVisible(action);
    await tester.tap(action);
    await tester.pumpAndSettle();
  }

  setUp(() {
    platform = FakeWebViewPlatform();
    WebViewPlatform.instance = platform;
    detail = readerDetail(folderId: 'archive');
    modes = [];
  });

  final rail = find.byKey(const ValueKey('message-details-rail'));
  final privacy = find.byKey(const ValueKey('message-privacy'));
  final body = find.byType(MessageHtmlView);

  for (final dark in [false, true]) {
    testWidgets('Console has a readable details rail in dark=$dark', (
      tester,
    ) async {
      await pumpReader(tester, dark: dark);
      await console(tester);
      expect(rail, findsOneWidget);
      expect(tester.getSize(rail).width, 320);
      expect(
        tester.getTopLeft(body).dx,
        greaterThan(tester.getTopLeft(rail).dx),
      );
      expect(tester.getTopLeft(body).dy, tester.getTopLeft(rail).dy);
      expect(find.byKey(const ValueKey('message-subject')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('message-sender-avatar')),
        findsOneWidget,
      );
      expect(find.descendant(of: rail, matching: privacy), findsOneWidget);
      final attachment = find.textContaining('Project plan.pdf');
      expect(find.descendant(of: rail, matching: attachment), findsOneWidget);
      const background = Color(0xff0f1115);
      for (final text in [attachment, find.text('Attachments')]) {
        final widget = tester.widget<Text>(text);
        final color =
            widget.style?.color ??
            DefaultTextStyle.of(tester.element(text)).style.color!;
        final ink = Color.alphaBlend(color, background).computeLuminance();
        final paper = background.computeLuminance();
        expect((ink + 0.05) / (paper + 0.05), greaterThanOrEqualTo(4.5));
      }
      expect(modes, [MessagePrivacyMode.strict]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Console stays scrollable at 320pt and 3.2x in dark=$dark', (
      tester,
    ) async {
      detail = readerDetail(
        folderId: 'archive',
        subject: '一封包含很长主题和完整收件信息的邮件',
        fromName: '张小明 团队',
        fromAddress: '${'sender' * 12}@example.invalid',
        toList: [
          EmailRecipient(address: '${'recipient' * 12}@example.invalid'),
        ],
      );
      await pumpReader(
        tester,
        size: const Size(320, 740),
        textScale: 3.2,
        dark: dark,
      );
      await console(tester);
      expect(rail, findsNothing);
      await tester.ensureVisible(privacy);
      await tester.pumpAndSettle();
      await tester.tap(privacy);
      await tester.pumpAndSettle();
      expect(find.text('Privacy protection'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      final attachment = find.textContaining('Project plan.pdf');
      await tester.ensureVisible(attachment);
      await tester.pumpAndSettle();
      expect(attachment.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'resizing Console retains document, expanded recipients and image consent',
    (tester) async {
      detail = readerDetail(
        folderId: 'archive',
        toList: List.generate(
          4,
          (index) => EmailRecipient(address: 'reader$index@example.invalid'),
        ),
      );
      await pumpReader(tester);
      final toggle = find.byKey(const ValueKey('message-toggle-recipients'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await console(tester);
      await tester.ensureVisible(privacy);
      await tester.tap(privacy);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('toggle-message-images')));
      await tester.pumpAndSettle();
      final controller = platform.controllers.last;
      final count = platform.controllers.length;
      final loads = controller.calls.where((call) => call == 'load').length;
      final state = tester.state(body);
      for (final width in [999.0, 1000.0, 600.0, 1600.0]) {
        tester.view.physicalSize = Size(width, 900);
        await tester.pumpAndSettle();
        expect(rail, width >= 1000 ? findsOneWidget : findsNothing);
        expect(tester.state(body), same(state));
        expect(platform.controllers, hasLength(count));
        expect(
          controller.calls.where((call) => call == 'load'),
          hasLength(loads),
        );
        expect(controller.document, contains('img-src data: https: http:;'));
        expect(find.textContaining('reader3@example.invalid'), findsOneWidget);
        expect(find.text('Show fewer recipients'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      expect(modes, [MessagePrivacyMode.strict, MessagePrivacyMode.loadOnce]);
    },
  );

  testWidgets('large text falls back to one column even in a wide window', (
    tester,
  ) async {
    await pumpReader(tester);
    await console(tester);
    expect(rail, findsOneWidget);
    await pumpReader(tester, textScale: 3.2);
    expect(rail, findsNothing);
    expect(find.byType(MessageHeader), findsOneWidget);
    await tester.ensureVisible(privacy);
    await tester.pumpAndSettle();
    expect(privacy.hitTestable(), findsOneWidget);
    expect(modes, [MessagePrivacyMode.strict]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long subject cannot push the wide reading body offscreen', (
    tester,
  ) async {
    detail = readerDetail(folderId: 'archive', subject: '很长的邮件主题' * 150);
    await pumpReader(tester, size: const Size(1100, 420));
    await console(tester);
    expect(rail, findsOneWidget);
    expect(tester.getSize(body).height, greaterThan(200));
    await tester.ensureVisible(privacy);
    await tester.pumpAndSettle();
    expect(privacy.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final sharing in [false, true]) {
    testWidgets(
      'an attachment export survives a Console layout change (share=$sharing)',
      (tester) async {
        final pending = Completer<bool>();
        late bool Function() current;
        var saves = 0;
        Future<bool> export({
          required accountId,
          folderId,
          required messageId,
          required attachmentId,
          required isCurrent,
        }) {
          saves++;
          current = isCurrent;
          expect(
            (accountId, folderId, messageId, attachmentId),
            ('work', 'archive', 'message', 'attachment'),
          );
          return pending.future;
        }

        await pumpReader(
          tester,
          save: sharing ? null : export,
          share: sharing ? export : null,
        );
        await console(tester);
        final save = find.byKey(
          ValueKey('${sharing ? 'share' : 'save'}-attachment-attachment'),
        );
        await tester.ensureVisible(save);
        await tester.tap(save);
        await tester.pump();
        expect(current(), isTrue);
        tester.view.physicalSize = const Size(600, 900);
        await tester.pump();
        expect(current(), isTrue);
        expect(tester.widget<CupertinoButton>(save).onPressed, isNull);
        pending.complete(true);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(sharing ? 'Shared' : 'Saved'));
        expect(find.text(sharing ? 'Shared' : 'Saved'), findsOneWidget);
        expect(saves, 1);
        expect(tester.takeException(), isNull);
      },
      skip: sharing ? !supportsAttachmentShare : !supportsAttachmentSave,
    );
  }
}
