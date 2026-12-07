import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/message_html_view.dart';
import 'package:pebble/message_header.dart';
import 'package:pebble/message_reading_theme.dart';
import 'package:pebble/rust_api.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'support/reader_fixture.dart';
import 'support/webview_fixture.dart';

double luminance(String hex) {
  final channels = [
    for (var i = 1; i < 7; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16) / 255,
  ].map((v) => v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4));
  return channels.elementAt(0) * 0.2126 +
      channels.elementAt(1) * 0.7152 +
      channels.elementAt(2) * 0.0722;
}

Future<void> chooseTheme(WidgetTester tester, String name) async {
  await tester.tap(find.byKey(const ValueKey('message-reading-theme')));
  await tester.pumpAndSettle();
  final action = find.byKey(ValueKey('reading-theme-$name'));
  await tester.ensureVisible(action);
  await tester.pumpAndSettle();
  await tester.tap(action);
  await tester.pumpAndSettle();
}

void main() {
  late FakeWebViewPlatform platform;
  late List<MessagePrivacyMode> modes;

  Future<MessageDetail?> load({
    required String accountId,
    String? folderId,
    required String messageId,
    required MessagePrivacyMode privacyMode,
  }) async {
    modes.add(privacyMode);
    return readerDetail(
      id: messageId,
      accountId: accountId,
      folderId: folderId,
      attachments: const [],
    );
  }

  Future<void> pumpReader(
    WidgetTester tester, {
    String accountId = 'work',
    String? folderId = 'archive',
    String messageId = 'message',
    bool chinese = false,
    bool dark = false,
    double textScale = 1,
    LoadMessageDetail? loader,
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        locale: chinese ? const Locale('zh') : const Locale('en'),
        supportedLocales: const [Locale('en'), Locale('zh')],
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        theme: CupertinoThemeData(
          brightness: dark ? Brightness.dark : Brightness.light,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: MessageDetailPage(
          accountId: accountId,
          folderId: folderId,
          messageId: messageId,
          loadMessageDetail: loader ?? load,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  setUp(() {
    platform = FakeWebViewPlatform();
    WebViewPlatform.instance = platform;
    modes = [];
  });

  test(
    'all eight body styles keep readable ink and links on a light sheet',
    () {
      expect(MessageReadingTheme.values.map((theme) => theme.name), [
        'card',
        'mailbox',
        'letter',
        'console',
        'claude',
        'wechat',
        'telegram',
        'imessage',
      ]);
      for (final theme in MessageReadingTheme.values) {
        double contrastOf(String color) {
          final a = luminance(theme.paper);
          final b = luminance(color);
          return (math.max(a, b) + 0.05) / (math.min(a, b) + 0.05);
        }

        // Body ink keeps the WCAG AA floor on the sheet.
        expect(
          contrastOf(theme.ink),
          greaterThanOrEqualTo(4.5),
          reason: '${theme.name} ink: ${theme.ink}',
        );
        // Link colours are the legacy themes' own accents
        // (old/src/lib/messageThemes.ts); the dimmest, console's #5aa9ff
        // on its white sheet, measures ~2.45:1, so the floor follows the
        // legacy palette instead of AA.
        expect(
          contrastOf(theme.link),
          greaterThanOrEqualTo(2.4),
          reason: '${theme.name} link: ${theme.link}',
        );
      }
    },
  );

  for (final theme in MessageReadingTheme.values) {
    test(
      '${theme.name} keeps CSP, no referrer, large text and authored HTML',
      () {
        for (final dark in [false, true]) {
          final document = buildMessageDocument(
            '<p style="color:#101010">Authored mail</p>',
            dark: dark,
            fontSize: 54.4,
            readingTheme: theme,
          );
          expect(document, contains('data-reading-theme="${theme.name}"'));
          expect(document, contains('color-scheme: light'));
          expect(
            document,
            contains(
              'background: ${dark ? theme.darkPaper ?? theme.paper : theme.paper}',
            ),
          );
          expect(
            document,
            contains('background: ${dark ? theme.darkPage : theme.lightPage}'),
          );
          expect(document, contains('font-size: 54.4px'));
          expect(document, contains('font-family: ${theme.font}'));
          expect(
            document,
            contains('<p style="color:#101010">Authored mail</p>'),
          );
          expect(
            document,
            contains("default-src 'none'; script-src 'none'; img-src data:;"),
          );
          expect(document, contains('name="referrer" content="no-referrer"'));
          expect(document, isNot(contains('https: http:')));
        }
      },
    );
  }

  testWidgets(
    'picker cancels without reload, switches once, and marks selection',
    (tester) async {
      await pumpReader(tester);
      final initial = platform.controllers.single;
      final button = find.byKey(const ValueKey('message-reading-theme'));
      expect(tester.getSize(button).shortestSide, greaterThanOrEqualTo(44));
      final semantics = tester.ensureSemantics();
      expect(find.bySemanticsLabel('Reading appearance: Card'), findsOneWidget);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoActionSheetAction), findsNWidgets(9));
      expect(
        find.text('Applies to this reading only. Not saved.'),
        findsOneWidget,
      );
      expect(
        tester.widget<ModalBarrier>(find.byType(ModalBarrier).last).color?.a,
        1,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(platform.controllers, hasLength(1));
      await chooseTheme(tester, 'letter');
      expect(
        tester.widget<MessageHeader>(find.byType(MessageHeader)).readingTheme,
        MessageReadingTheme.letter,
      );
      expect(platform.controllers, hasLength(2));
      expect(initial.document, '<html></html>');
      expect(
        platform.controllers.last.document,
        contains('data-reading-theme="letter"'),
      );
      expect(modes, [MessagePrivacyMode.strict]);
      expect(
        find.bySemanticsLabel('Reading appearance: Letter'),
        findsOneWidget,
      );
      await chooseTheme(tester, 'letter');
      expect(platform.controllers, hasLength(2));
      await initial.delegate.navigate(
        const NavigationRequest(
          url: 'https://obsolete.example.invalid',
          isMainFrame: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoAlertDialog), findsNothing);
      semantics.dispose();
    },
  );

  testWidgets(
    'theme changes preserve image consent and resizing preserves selection',
    (tester) async {
      await pumpReader(tester);
      final privacy = find.byKey(const ValueKey('message-privacy'));
      await tester.ensureVisible(privacy);
      await tester.pumpAndSettle();
      await tester.tap(privacy);
      await tester.pumpAndSettle();
      final action = find.byKey(const ValueKey('toggle-message-images'));
      await tester.ensureVisible(action);
      await tester.pumpAndSettle();
      await tester.tap(action);
      await tester.pumpAndSettle();
      await chooseTheme(tester, 'telegram');
      expect(
        platform.controllers.last.document,
        contains('img-src data: https: http:;'),
      );
      expect(modes, [MessagePrivacyMode.strict, MessagePrivacyMode.loadOnce]);
      tester.view.physicalSize = const Size(1100, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<MessageHtmlView>(find.byType(MessageHtmlView))
            .readingTheme,
        MessageReadingTheme.telegram,
      );
      await tester.ensureVisible(privacy);
      await tester.pumpAndSettle();
      await tester.tap(privacy);
      await tester.pumpAndSettle();
      await tester.ensureVisible(action);
      await tester.pumpAndSettle();
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(
        platform.controllers.last.document,
        contains('data-reading-theme="telegram"'),
      );
      expect(platform.controllers.last.document, contains('img-src data:;'));
    },
  );

  for (final change in ['account', 'folder', 'message', 'loader']) {
    testWidgets('changing $change ignores an obsolete theme picker', (
      tester,
    ) async {
      await pumpReader(tester);
      await chooseTheme(tester, 'letter');
      await tester.tap(find.byKey(const ValueKey('message-reading-theme')));
      await tester.pumpAndSettle();
      await pumpReader(
        tester,
        accountId: change == 'account' ? 'other' : 'work',
        folderId: change == 'folder' ? null : 'archive',
        messageId: change == 'message' ? 'other' : 'message',
        loader: change == 'loader'
            ? ({
                required accountId,
                folderId,
                required messageId,
                required privacyMode,
              }) => load(
                accountId: accountId,
                folderId: folderId,
                messageId: messageId,
                privacyMode: privacyMode,
              )
            : load,
      );
      final action = find.byKey(const ValueKey('reading-theme-console'));
      await tester.ensureVisible(action);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<MessageHtmlView>(find.byType(MessageHtmlView))
            .readingTheme,
        MessageReadingTheme.card,
      );
      expect(platform.controllers.last.document, contains('img-src data:;'));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('wide-screen picker stays within a reading-sized column', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpReader(tester);
    await tester.tap(find.byKey(const ValueKey('message-reading-theme')));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(CupertinoActionSheet)).width,
      lessThanOrEqualTo(600),
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'maximum-text Chinese picker scrolls to the last style on a narrow dark screen',
    (tester) async {
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await pumpReader(tester, chinese: true, dark: true, textScale: 3.2);
      await chooseTheme(tester, 'imessage');
      expect(
        platform.controllers.last.document,
        contains('data-reading-theme="imessage"'),
      );
      expect(
        platform.controllers.last.document,
        contains(
          'font-size: ${TextScaler.linear(3.2).scale(MessageReadingTheme.imessage.fontSize)}px',
        ),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('duplicate picker requests and disposal are harmless', (
    tester,
  ) async {
    await pumpReader(tester);
    final button = tester.widget<CupertinoButton>(
      find.byKey(const ValueKey('message-reading-theme')),
    );
    button.onPressed!();
    button.onPressed!();
    await tester.pumpAndSettle();
    expect(find.byType(CupertinoActionSheet), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
