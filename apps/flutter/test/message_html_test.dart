import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/message_html_view.dart';
import 'package:pebble/rust_api.dart' show ComposeDraft;
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'support/webview_fixture.dart';

class _Launcher extends UrlLauncherPlatform {
  @override
  LinkDelegate? get linkDelegate => null;

  final calls = <(String, PreferredLaunchMode)>[];
  var supported = true;
  var succeeds = true;
  var throws = false;
  Completer<bool>? pendingSupport;

  @override
  Future<bool> supportsMode(PreferredLaunchMode mode) async {
    return pendingSupport?.future ?? supported;
  }

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    calls.add((url, options.mode));
    if (throws) throw StateError('private/native/path?secret=token');
    return succeeds;
  }
}

class _Permission extends PlatformWebViewPermissionRequest {
  _Permission() : super(types: {WebViewPermissionResourceType.camera});

  final denials = <bool>[];

  @override
  Future<void> deny() async => denials.add(true);

  @override
  Future<void> grant() async =>
      fail('Email must never grant WebView permissions');
}

Future<void> _pumpBody(
  WidgetTester tester, {
  String body = '<p>Safe content</p>',
  bool allowRemoteImages = false,
}) async {
  await tester.pumpWidget(
    CupertinoApp(
      home: MessageHtmlView(
        sanitizedHtml: body,
        allowRemoteImages: allowRemoteImages,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  late FakeWebViewPlatform platform;
  late _Launcher launcher;
  late UrlLauncherPlatform previousLauncher;

  setUp(() {
    platform = FakeWebViewPlatform();
    WebViewPlatform.instance = platform;
    previousLauncher = UrlLauncherPlatform.instance;
    launcher = _Launcher();
    UrlLauncherPlatform.instance = launcher;
  });

  tearDown(() => UrlLauncherPlatform.instance = previousLauncher);

  test('only absolute web links without credentials or misleading controls are accepted', () {
    for (final value in [
      'https://example.invalid/path?x=1&y=2#section',
      'HTTP://example.invalid:8080/',
      'https://[::1]/',
      'https://example.invalid/has space',
      'https://example.invalid/Access Requests/pendingreq.aspx?a=1&b=2',
    ]) {
      expect(parseMessageWebLink(value), isNotNull, reason: value);
    }
    expect(
      parseMessageWebLink('https://example.invalid/has space')?.path,
      '/has%20space',
    );
    for (final value in [
      '',
      '/relative',
      '//example.invalid/path',
      'https:example.invalid',
      'https:/example.invalid',
      'https://',
      'mailto:team@example.invalid',
      'tel:1234',
      'file:///private/data',
      'content://private',
      'javascript:alert(1)',
      'data:text/html,test',
      'https://user:secret@example.invalid',
      ' https://example.invalid',
      'https://example.invalid/\n',
      'https://example.invalid/\u007f',
      'https://example.invalid/\u202esecret',
      'https://example.invalid/\u2066secret',
      r'https://example.invalid\@other.invalid',
    ]) {
      expect(parseMessageWebLink(value), isNull, reason: value);
    }
  });

  test('selection results are normalized across WebView encodings', () {
    expect(normalizeMessageSelection('  Selected words  '), 'Selected words');
    expect(normalizeMessageSelection('"Selected words"'), 'Selected words');
    expect(normalizeMessageSelection('""'), isNull);
    expect(normalizeMessageSelection('   '), isNull);
    expect(normalizeMessageSelection(null), isNull);
    expect(normalizeMessageSelection(42), isNull);
    expect(normalizeMessageSelection('x' * 20001)?.runes.length, 20000);
  });

  testWidgets('wheel over an expanded body scrolls the surrounding page', (
    tester,
  ) async {
    final controller = ScrollController();
    await tester.pumpWidget(
      CupertinoApp(
        home: SingleChildScrollView(
          controller: controller,
          child: Column(
            children: [
              const SizedBox(height: 400),
              MessageHtmlView(
                sanitizedHtml: '<p>Safe content</p>',
                expandToContent: true,
              ),
              const SizedBox(height: 2000),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final web = platform.controllers.single;
    // 两个通道都注册了，滚轮转发脚本也装上了。
    expect(web.channels.keys, contains('pebbleContentHeight'));
    expect(web.channels.keys, contains('pebbleScroll'));
    expect(web.calls, contains('channel:pebbleScroll'));
    web.channels['pebbleContentHeight']!(const JavaScriptMessage(message: '900'));
    await tester.pump();
    expect(controller.offset, 0);
    web.channels['pebbleScroll']!(const JavaScriptMessage(message: '120'));
    await tester.pump();
    expect(controller.offset, greaterThan(0));
    // 转发只在外层有滚动视图时生效，不改动正文内容。
    expect(web.document, contains('Safe content'));
  });

  testWidgets('selection translation reads the WebView selection on request', (
    tester,
  ) async {
    final key = GlobalKey<MessageHtmlViewState>();
    final captured = <String>[];
    await tester.pumpWidget(
      CupertinoApp(
        home: MessageHtmlView(
          key: key,
          sanitizedHtml: '<p>Safe content</p>',
          onTranslateSelection: captured.add,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final controller = platform.controllers.single;
    expect(controller.calls.first, 'permissions');
    expect(controller.calls, contains('javascript:unrestricted'));
    expect(controller.document, contains("script-src 'none'"));
    controller.javaScriptResult = '"Selected words"';
    expect(await key.currentState!.translateCurrentSelection(), isTrue);
    expect(captured, ['Selected words']);
    controller.javaScriptResult = '';
    expect(await key.currentState!.translateCurrentSelection(), isFalse);
    expect(captured, ['Selected words']);
  });

  testWidgets(
    'restrictions precede body load and the CSP precedes message HTML',
    (tester) async {
      await _pumpBody(tester);
      final controller = platform.controllers.single;
      expect(controller.calls, [
        'permissions',
        'javascript:disabled',
        'delegate',
        'load',
      ]);
      expect(find.byType(WebViewWidget), findsOneWidget);
      final document = controller.document!;
      expect(
        document.indexOf('Content-Security-Policy'),
        lessThan(document.indexOf('Safe content')),
      );
      for (final directive in [
        "default-src 'none'",
        "script-src 'none'",
        'img-src data:',
        "base-uri 'none'",
        "form-action 'none'",
        "frame-src 'none'",
        "object-src 'none'",
      ]) {
        expect(document, contains(directive));
      }
      final permission = _Permission();
      controller.permission(permission);
      expect(permission.denials, [true]);
    },
  );

  testWidgets('only the initial main-frame about:blank can navigate', (
    tester,
  ) async {
    await _pumpBody(tester);
    final navigate = platform.controllers.single.delegate.navigate;
    expect(
      await navigate(
        const NavigationRequest(url: 'about:blank', isMainFrame: true),
      ),
      NavigationDecision.navigate,
    );
    for (final url in [
      'https://example.invalid',
      'http://example.invalid',
      'file:///etc/passwd',
      'content://private',
      'data:text/html,test',
      'javascript:alert(1)',
      'mailto:team@example.invalid',
      'about:blank#other',
    ]) {
      expect(
        await navigate(NavigationRequest(url: url, isMainFrame: true)),
        NavigationDecision.prevent,
      );
    }
    expect(
      await navigate(
        const NavigationRequest(url: 'about:blank', isMainFrame: false),
      ),
      NavigationDecision.prevent,
    );
    await tester.pumpAndSettle();
    expect(find.byType(CupertinoAlertDialog), findsOneWidget);
    expect(launcher.calls, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(launcher.calls, isEmpty);
  });

  testWidgets(
    'confirmation shows the destination and only Open launches externally',
    (tester) async {
      await _pumpBody(tester);
      final navigate = platform.controllers.single.delegate.navigate;
      const url = 'https://actual.example.invalid/path?x=1&y=2';
      // WebKit target="_blank" links report isMainFrame=false.
      expect(
        await navigate(const NavigationRequest(url: url, isMainFrame: false)),
        NavigationDecision.prevent,
      );
      await tester.pumpAndSettle();
      expect(find.text(url), findsOneWidget);
      expect(
        tester.widget<ModalBarrier>(find.byType(ModalBarrier).last).color?.a,
        1,
      );
      expect(
        tester.widget<Text>(find.text(url)).textDirection,
        TextDirection.ltr,
      );
      expect(launcher.calls, isEmpty);
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(launcher.calls, [(url, PreferredLaunchMode.externalApplication)]);
      expect(find.byType(CupertinoAlertDialog), findsNothing);
      expect(
        platform.controllers.single.calls.where((call) => call == 'load'),
        hasLength(1),
      );
    },
  );

  testWidgets('unsafe schemes and stale native callbacks never prompt', (
    tester,
  ) async {
    await _pumpBody(tester);
    final old = platform.controllers.single;
    for (final url in [
      'file:///private/data',
      'mailto:team@example.invalid',
      'data:text/html,test',
      'https://user:secret@example.invalid',
    ]) {
      await old.delegate.navigate(
        NavigationRequest(url: url, isMainFrame: true),
      );
    }
    await _pumpBody(tester, body: '<p>New message</p>');
    await old.delegate.navigate(
      const NavigationRequest(
        url: 'https://old.example.invalid',
        isMainFrame: true,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CupertinoAlertDialog), findsNothing);
    expect(launcher.calls, isEmpty);
  });

  testWidgets(
    'changing the message while confirming cancels the old link action',
    (tester) async {
      await _pumpBody(tester);
      await platform.controllers.single.delegate.navigate(
        const NavigationRequest(
          url: 'https://old.example.invalid',
          isMainFrame: true,
        ),
      );
      await tester.pumpAndSettle();
      await _pumpBody(tester, body: '<p>New message</p>');
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(launcher.calls, isEmpty);
    },
  );

  testWidgets('a page change during the platform check prevents dispatch', (
    tester,
  ) async {
    launcher.pendingSupport = Completer<bool>();
    await _pumpBody(tester);
    await platform.controllers.single.delegate.navigate(
      const NavigationRequest(
        url: 'https://old.example.invalid',
        isMainFrame: true,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await _pumpBody(tester, body: '<p>New message</p>');
    launcher.pendingSupport!.complete(true);
    await tester.pumpAndSettle();
    expect(launcher.calls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final failure in ['unsupported', 'false', 'exception']) {
    testWidgets('external launch $failure is redacted and can be retried', (
      tester,
    ) async {
      launcher.supported = failure != 'unsupported';
      launcher.succeeds = failure != 'false';
      launcher.throws = failure == 'exception';
      await _pumpBody(tester);
      final navigate = platform.controllers.single.delegate.navigate;
      const request = NavigationRequest(
        url: 'https://example.invalid',
        isMainFrame: true,
      );
      await navigate(request);
      await navigate(request);
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoAlertDialog), findsOneWidget);
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.text('Link unavailable'), findsOneWidget);
      expect(find.textContaining('secret=token'), findsNothing);
      expect(launcher.calls, hasLength(failure == 'unsupported' ? 0 : 1));
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      launcher.supported = launcher.succeeds = true;
      launcher.throws = false;
      await navigate(request);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(launcher.calls.last.$2, PreferredLaunchMode.externalApplication);
      expect(find.byType(CupertinoAlertDialog), findsNothing);
    });
  }

  testWidgets('link confirmation fits maximum text on a narrow dark screen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 740);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 3.2;
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    await _pumpBody(tester);
    final url = 'https://example.invalid/${'long-path-' * 100}';
    await platform.controllers.single.delegate.navigate(
      NavigationRequest(url: url, isMainFrame: true),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CupertinoAlertDialog), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(launcher.calls, isEmpty);
  });

  testWidgets(
    'configuration failure never loads content and retry reapplies restrictions',
    (tester) async {
      platform.failConfiguration = true;
      await _pumpBody(tester);
      expect(platform.controllers.single.document, isNull);
      expect(find.byType(WebViewWidget), findsNothing);
      expect(find.textContaining('private/native/path'), findsNothing);
      platform.failConfiguration = false;
      await tester.tap(find.text('Body unavailable. Tap to retry'));
      await tester.pumpAndSettle();
      expect(platform.controllers, hasLength(2));
      expect(platform.controllers.last.calls, contains('javascript:disabled'));
      expect(find.byType(WebViewWidget), findsOneWidget);
    },
  );

  testWidgets('main-frame errors are redacted and old callbacks are ignored', (
    tester,
  ) async {
    await _pumpBody(tester);
    final old = platform.controllers.single;
    await _pumpBody(tester, body: '<p>New content</p>');
    old.delegate.error(
      const WebResourceError(
        errorCode: -1,
        description: 'private/native/path',
        isForMainFrame: true,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Body unavailable. Tap to retry'), findsNothing);
    platform.controllers.last.delegate.error(
      const WebResourceError(
        errorCode: -1,
        description: 'private/native/path',
        isForMainFrame: true,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Body unavailable. Tap to retry'), findsOneWidget);
    expect(find.textContaining('private/native/path'), findsNothing);
  });

  for (final close in [false, true]) {
    testWidgets(
      'obsolete remote body never loads after ${close ? 'closing' : 'revoking images'} during setup',
      (tester) async {
        final pending = Completer<void>();
        platform.pendingConfiguration = pending;
        await tester.pumpWidget(
          const CupertinoApp(
            home: MessageHtmlView(
              sanitizedHtml:
                  '<img src="https://obsolete.example.invalid/image">',
              allowRemoteImages: true,
            ),
          ),
        );
        await tester.pump();
        final obsolete = platform.controllers.single;
        platform.pendingConfiguration = null;
        if (close) {
          await tester.pumpWidget(const SizedBox.shrink());
        } else {
          await _pumpBody(tester);
        }
        pending.complete();
        await tester.pumpAndSettle();
        expect(obsolete.document, '<html></html>');
        expect(tester.takeException(), isNull);
      },
    );
  }

  test('document honors dark mode and accessibility font size', () {
    final document = buildMessageDocument(
      '<img src="data:image/png;base64,AA==">',
      dark: true,
      fontSize: 54.4,
    );
    expect(document, contains('color-scheme: dark'));
    expect(document, contains('font-size: 54.4px'));
    expect(document, contains('data:image/png;base64,AA=='));
  });

  testWidgets(
    'image permission changes only image sources and replaces the native view',
    (tester) async {
      await _pumpBody(tester);
      final old = platform.controllers.single;
      expect(old.document, contains('img-src data:;'));
      await _pumpBody(tester, allowRemoteImages: true);
      final enabled = platform.controllers.last;
      expect(enabled, isNot(same(old)));
      expect(enabled.document, contains('img-src data: https: http:;'));
      for (final directive in [
        "default-src 'none'",
        "script-src 'none'",
        "style-src 'unsafe-inline'",
        "frame-src 'none'",
        "object-src 'none'",
        'name="referrer" content="no-referrer"',
      ]) {
        expect(enabled.document, contains(directive));
      }
      expect(enabled.calls, contains('javascript:disabled'));
      final permission = _Permission();
      enabled.permission(permission);
      expect(permission.denials, [true]);
      await old.delegate.navigate(
        const NavigationRequest(
          url: 'https://obsolete.example.invalid',
          isMainFrame: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoAlertDialog), findsNothing);
      await _pumpBody(tester);
      expect(platform.controllers.last.document, contains('img-src data:;'));
      expect(enabled.document, '<html></html>');
      expect(launcher.calls, isEmpty);
    },
  );
  testWidgets(
    'mail links confirm all recipients and use only the scoped compose callback',
    (tester) async {
      final opened = <ComposeDraft>[];
      await tester.pumpWidget(
        CupertinoApp(
          home: MessageHtmlView(
            sanitizedHtml: '<p>Mail link</p>',
            onOpenMailto: (draft, current) async {
              if (current()) opened.add(draft);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final navigate = platform.controllers.last.delegate.navigate;
      const request = NavigationRequest(
        url: 'mailto:team+tag@example.invalid?bcc=private%40example.invalid&subject=Hello',
        isMainFrame: false,
      );
      expect(await navigate(request), NavigationDecision.prevent);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Bcc: private@example.invalid'),
        findsOneWidget,
      );
      expect(opened, isEmpty);
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Cancel'));
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      await navigate(request);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Compose'));
      await tester.pumpAndSettle();
      expect(opened.single.to, ['team+tag@example.invalid']);
      expect(opened.single.bcc, ['private@example.invalid']);
      expect(launcher.calls, isEmpty);
    },
  );

  testWidgets(
    'obsolete body mail links cannot open a composer after confirmation',
    (tester) async {
      final opened = <ComposeDraft>[];
      await tester.pumpWidget(
        CupertinoApp(
          home: MessageHtmlView(
            sanitizedHtml: '<p>Old body</p>',
            onOpenMailto: (draft, current) async {
              if (current()) opened.add(draft);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await platform.controllers.last.delegate.navigate(
        const NavigationRequest(
          url: 'mailto:team@example.invalid',
          isMainFrame: true,
        ),
      );
      await tester.pumpAndSettle();
      await _pumpBody(tester, body: '<p>Replacement body</p>');
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Compose'));
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      expect(launcher.calls, isEmpty);
    },
  );
}
