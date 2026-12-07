import 'dart:convert';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/message_html_view.dart';
import 'package:pebble/message_header.dart';
import 'package:pebble/message_reading_theme.dart';
import 'package:pebble/reading_theme_preferences.dart';
import 'package:pebble/rust_api.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../test/support/reader_fixture.dart';

class _LinkLauncher extends UrlLauncherPlatform {
  final urls = <String>[];
  final modes = <PreferredLaunchMode>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> supportsMode(PreferredLaunchMode mode) async =>
      mode == PreferredLaunchMode.externalApplication;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    urls.add(url);
    modes.add(options.mode);
    return true;
  }
}

Future<void> waitFor(WidgetTester tester, bool Function() condition) async {
  for (var attempt = 0; attempt < 100 && !condition(); attempt++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(
    condition(),
    isTrue,
    reason:
        'Native WebView did not become ready '
        '(views: ${find.byType(WebViewWidget).evaluate().length}, '
        'bodies: ${find.byType(MessageHtmlView).evaluate().length}, '
        'loading: ${find.byType(CupertinoActivityIndicator).evaluate().length}, '
        'body errors: ${find.text("Body unavailable. Tap to retry").evaluate().length}, '
        'message errors: ${find.text("Message unavailable").evaluate().length})',
  );
}

Future<void> revealMessageBody(WidgetTester tester) async {
  final body = find.byType(MessageHtmlView);
  if (body.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      body,
      200,
      scrollable: find
          .descendant(
            of: find.byType(CustomScrollView).first,
            matching: find.byType(Scrollable),
          )
          .first,
    );
  }
  await Scrollable.ensureVisible(tester.element(body), alignment: 0.8);
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'native reader opens local detail and preserves folder on return',
    (tester) async {
      await tester.pumpWidget(
        PebbleApp(
          locale: const Locale('en'),
          loadAccounts: () async => [readerAccount],
          loadFolders: (accountId) async => [
            FolderSummary(id: 'archive', accountId: accountId, name: 'Archive'),
          ],
          loadMessages: ({accountId, folderId, required offset}) async =>
              const MessagePage(messages: [readerPreview], hasMore: false),
          loadMessageDetail: ({
            required accountId,
            folderId,
            required messageId,
            required privacyMode,
          }) async => readerDetail(folderId: folderId),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('account-work')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('choose-folder')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('folder-archive')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('message-message')));
      await tester.tap(find.byKey(const ValueKey('message-message')));
      await tester.pump(const Duration(milliseconds: 500));
      await revealMessageBody(tester);
      await waitFor(
        tester,
        () =>
            find.byType(WebViewWidget).evaluate().isNotEmpty &&
            find.byType(CupertinoActivityIndicator).evaluate().isEmpty,
      );
      final controller = WebViewController.fromPlatform(
        tester
            .widget<WebViewWidget>(find.byType(WebViewWidget))
            .platform
            .params
            .controller,
      );
      expect(await controller.getTitle(), 'Pebble message');
      expect(await controller.currentUrl(), 'about:blank');
      expect(find.textContaining('Project plan.pdf'), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CupertinoNavigationBarBackButton));
      await tester.pumpAndSettle();
      expect(find.byType(MessageDetailPage), findsNothing);
      expect(find.text('Folders: Archive'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'remote images load only after scoped confirmation and leave other resources blocked',
    (tester) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = <String>[];
      final referrers = <String?>[];
      final subscription = server.listen((request) async {
        requests.add(request.uri.path);
        referrers.add(request.headers.value(HttpHeaders.refererHeader));
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l9sAAAAASUVORK5CYII=',
          ),
        );
        await request.response.close();
      });
      addTearDown(() async {
        await server.close(force: true);
        await subscription.cancel();
      });
      final origin = 'http://127.0.0.1:${server.port}';
      final control = WebViewController();
      await control.loadHtmlString('<img src="$origin/control">');
      await tester.pumpWidget(
        CupertinoApp(home: WebViewWidget(controller: control)),
      );
      await waitFor(tester, () => requests.contains('/control'));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      requests.clear();
      referrers.clear();

      final modes = <MessagePrivacyMode>[];
      final contexts = <(String, String?, String)>[];
      Future<MessageDetail?> load({
        required String accountId,
        String? folderId,
        required String messageId,
        required MessagePrivacyMode privacyMode,
      }) async {
        contexts.add((accountId, folderId, messageId));
        modes.add(privacyMode);
        return readerDetail(
          folderId: folderId,
          // Trusted-sender HTML can contain an image even in a strict request.
          bodyHtml:
              '''
<p>Image permission fixture</p>
<img src="$origin/permitted-image" width="160" height="80">
<script>document.title='script executed'; fetch('$origin/script');</script>
<style>@import url('$origin/import'); @font-face { font-family: fixture; src: url('$origin/font'); } p { font-family: fixture; }</style>
<link rel="stylesheet" href="$origin/stylesheet">
<iframe src="$origin/frame"></iframe>
<object data="$origin/object"></object>
<video src="$origin/video" autoplay></video>''',
        );
      }

      Widget reader() => CupertinoApp(
        home: MessageDetailPage(
          accountId: 'work',
          folderId: 'archive',
          messageId: 'message',
          loadMessageDetail: load,
        ),
      );
      bool ready() =>
          find.byType(WebViewWidget).evaluate().isNotEmpty &&
          find.byType(CupertinoActivityIndicator).evaluate().isEmpty;
      Future<void> openPrivacy() async {
        final privacy = find.byKey(const ValueKey('message-privacy'));
        await tester.ensureVisible(privacy);
        await tester.pumpAndSettle();
        await tester.tap(privacy);
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(reader());
      await tester.pump();
      await revealMessageBody(tester);
      await waitFor(tester, ready);
      await openPrivacy();
      expect(requests, isEmpty);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(requests, isEmpty);
      await openPrivacy();
      await tester.tap(find.text('Load images once'));
      await waitFor(
        tester,
        () => ready() && requests.contains('/permitted-image'),
      );
      expect(requests, ['/permitted-image']);
      expect(referrers, [null]);
      final controller = WebViewController.fromPlatform(
        tester
            .widget<WebViewWidget>(find.byType(WebViewWidget))
            .platform
            .params
            .controller,
      );
      expect(await controller.getTitle(), 'Pebble message');
      expect(await controller.currentUrl(), 'about:blank');
      expect(modes, [MessagePrivacyMode.strict, MessagePrivacyMode.loadOnce]);
      await openPrivacy();
      await tester.tap(find.text('Block remote images'));
      await waitFor(tester, ready);
      expect(modes.last, MessagePrivacyMode.strict);
      expect(requests, ['/permitted-image']);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pumpWidget(reader());
      await waitFor(tester, ready);
      expect(modes.last, MessagePrivacyMode.strict);
      expect(requests, ['/permitted-image']);
      expect(contexts, everyElement(('work', 'archive', 'message')));
      expect(tester.takeException(), isNull);
    },
    skip: !Platform.isIOS && !Platform.isMacOS,
  );

  testWidgets(
    'all body styles replace native documents without allowing remote content',
    (tester) async {
      final profile = await Directory.systemTemp.createTemp(
        'pebble-native-theme-',
      );
      final storage = SharedPreferencesAsync();
      final preferenceKey =
          'pebble-message-theme:${Uri.encodeComponent(await profile.resolveSymbolicLinks())}';
      final preferences = ReadingThemePreferences(
        profileDirectory: () async => profile.path,
        storage: storage,
      );
      addTearDown(() async {
        preferences.dispose();
        await storage.remove(preferenceKey);
        await profile.delete(recursive: true);
      });
      await waitFor(tester, () => !preferences.busy);
      expect(preferences.status, ReadingThemePreferenceStatus.ready);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = <String>[];
      final subscription = server.listen((request) async {
        requests.add(request.uri.path);
        request.response.write('fixture');
        await request.response.close();
      });
      addTearDown(() async {
        await server.close(force: true);
        await subscription.cancel();
      });
      final origin = 'http://127.0.0.1:${server.port}';
      final control = WebViewController();
      await control.loadHtmlString('<img src="$origin/control">');
      await tester.pumpWidget(
        CupertinoApp(home: WebViewWidget(controller: control)),
      );
      await waitFor(tester, () => requests.contains('/control'));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      requests.clear();

      final modes = <MessagePrivacyMode>[];
      final themeContexts = <(String, String?, String)>[];
      final shares = <(String, String?, String, String)>[];
      final shareIsCurrent = <bool>[];
      final contacts = <(String, String?, String, String)>[];
      final contactIsCurrent = <bool Function()>[];
      await tester.pumpWidget(
        CupertinoApp(
          home: MessageDetailPage(
            accountId: 'work',
            folderId: 'archive',
            messageId: 'message',
            readingThemePreferences: preferences,
            loadMessageContact:
                ({
                  required accountId,
                  folderId,
                  required messageId,
                  required address,
                  required isCurrent,
                }) async {
                  contacts.add((accountId, folderId, messageId, address));
                  contactIsCurrent.add(isCurrent);
                  return readerContact;
                },
            shareAttachment:
                ({
                  required accountId,
                  folderId,
                  required messageId,
                  required attachmentId,
                  required isCurrent,
                }) async {
                  shareIsCurrent.add(isCurrent());
                  shares.add((accountId, folderId, messageId, attachmentId));
                  return false;
                },
            loadMessageDetail:
                ({
                  required accountId,
                  folderId,
                  required messageId,
                  required privacyMode,
                }) async {
                  modes.add(privacyMode);
                  themeContexts.add((accountId, folderId, messageId));
                  return readerDetail(
                    folderId: folderId,
                    toList: List.generate(
                      4,
                      (index) => EmailRecipient(
                        address: 'reader$index@example.invalid',
                      ),
                    ),
                    bodyHtml:
                        '''
<h2>Reading appearance fixture</h2><p style="color:#101010">Readable authored mail.</p>
<img src="$origin/image"><script>document.title='executed';</script>
<style>@import url('$origin/import'); p { background-image: url('$origin/background'); }</style>
<iframe src="$origin/frame"></iframe>''',
                  );
                },
          ),
        ),
      );
      bool ready() =>
          find.byType(WebViewWidget).evaluate().isNotEmpty &&
          find.byType(CupertinoActivityIndicator).evaluate().isEmpty;
      await tester.pump();
      await revealMessageBody(tester);
      await waitFor(tester, ready);
      final bodyState = tester.state(find.byType(MessageHtmlView));
      final nativeController = tester
          .widget<WebViewWidget>(find.byType(WebViewWidget))
          .platform
          .params
          .controller;
      final disclosure = find.byKey(
        const ValueKey('message-toggle-recipients'),
      );
      expect(find.textContaining('reader3@example.invalid'), findsNothing);
      await tester.ensureVisible(disclosure);
      await tester.tap(disclosure);
      await tester.pumpAndSettle();
      expect(find.textContaining('reader3@example.invalid'), findsOneWidget);
      expect(tester.state(find.byType(MessageHtmlView)), same(bodyState));
      expect(
        tester
            .widget<WebViewWidget>(find.byType(WebViewWidget))
            .platform
            .params
            .controller,
        same(nativeController),
      );
      for (final (addresses, sender) in [
        (find.byKey(const ValueKey('message-sender-address')), true),
        (find.textContaining('To: reader0@example.invalid'), false),
      ]) {
        await tester.ensureVisible(addresses);
        await tester.pumpAndSettle();
        await tester.tap(addresses);
        await tester.pumpAndSettle();
        expect(find.text('Tap an address to copy it.'), findsOneWidget);
        if (sender) {
          final viewContact = find.byKey(
            const ValueKey('view-contact-team@example.invalid'),
          );
          await tester.ensureVisible(viewContact);
          await tester.pumpAndSettle();
          await tester.tap(viewContact);
          await tester.pumpAndSettle();
          expect(contacts, [
            ('work', 'archive', 'message', 'team@example.invalid'),
          ]);
          expect(contactIsCurrent.single(), isTrue);
          expect(find.text(readerContact.notes), findsOneWidget);
          await tester.tap(find.text('Done'));
        } else {
          await tester.tap(find.text('Cancel'));
        }
        await tester.pumpAndSettle();
        expect(tester.state(find.byType(MessageHtmlView)), same(bodyState));
        expect(
          tester
              .widget<WebViewWidget>(find.byType(WebViewWidget))
              .platform
              .params
              .controller,
          same(nativeController),
        );
        expect(requests, isEmpty);
      }
      expect(contactIsCurrent.single(), isFalse);
      final share = find.byKey(const ValueKey('share-attachment-attachment'));
      await Scrollable.ensureVisible(tester.element(share), alignment: 0.5);
      await tester.pump(const Duration(milliseconds: 500));
      expect(ModalRoute.of(tester.element(share))?.isCurrent, isTrue);
      final shareButton = tester.widget<CupertinoButton>(share);
      expect(shareButton.onPressed, isNotNull);
      await tester.tap(share);
      await tester.pump(const Duration(milliseconds: 500));
      expect(shares, [('work', 'archive', 'message', 'attachment')]);
      expect(shareIsCurrent, [true]);
      expect(find.text('Sharing cancelled'), findsOneWidget);
      expect(tester.state(find.byType(MessageHtmlView)), same(bodyState));
      expect(
        tester
            .widget<WebViewWidget>(find.byType(WebViewWidget))
            .platform
            .params
            .controller,
        same(nativeController),
      );
      expect(requests, isEmpty);
      await revealMessageBody(tester);
      for (final theme in MessageReadingTheme.values) {
        await tester.tap(find.byKey(const ValueKey('message-reading-theme')));
        await tester.pumpAndSettle();
        final action = find.byKey(ValueKey('reading-theme-${theme.name}'));
        await tester.ensureVisible(action);
        await tester.pumpAndSettle();
        await tester.tap(action);
        await tester.pump(const Duration(milliseconds: 500));
        await waitFor(tester, () => !preferences.busy);
        expect(preferences.theme, theme);
        expect(
          await storage.getString(preferenceKey),
          theme == MessageReadingTheme.card ? isNull : theme.name,
        );
        await revealMessageBody(tester);
        await waitFor(tester, ready);
        for (final header in tester.widgetList<MessageHeader>(
          find.byType(MessageHeader),
        )) {
          expect(header.readingTheme, theme);
          expect(header.recipientsExpanded, isTrue);
        }
        expect(
          tester
              .widget<MessageHtmlView>(find.byType(MessageHtmlView))
              .readingTheme,
          theme,
        );
        final controller = WebViewController.fromPlatform(
          tester
              .widget<WebViewWidget>(find.byType(WebViewWidget))
              .platform
              .params
              .controller,
        );
        expect(await controller.getTitle(), 'Pebble message');
        expect(await controller.currentUrl(), 'about:blank');
        expect(requests, isEmpty, reason: theme.name);
        if (theme == MessageReadingTheme.console) {
          final view = tester.view;
          addTearDown(view.resetPhysicalSize);
          final state = tester.state(find.byType(MessageHtmlView));
          for (final width in [1200.0, 650.0, 1200.0]) {
            view.physicalSize = Size(
              width * view.devicePixelRatio,
              900 * view.devicePixelRatio,
            );
            await tester.pumpAndSettle();
            await revealMessageBody(tester);
            expect(
              find.byKey(const ValueKey('message-details-rail')),
              width >= 1000 ? findsOneWidget : findsNothing,
            );
            expect(tester.state(find.byType(MessageHtmlView)), same(state));
            expect(
              tester
                  .widget<WebViewWidget>(find.byType(WebViewWidget))
                  .platform
                  .params
                  .controller,
              same(controller.platform),
            );
            expect(await controller.getTitle(), 'Pebble message');
            expect(await controller.currentUrl(), 'about:blank');
            expect(requests, isEmpty);
            expect(
              find.textContaining('reader3@example.invalid'),
              findsOneWidget,
            );
          }
          view.resetPhysicalSize();
          await tester.pumpAndSettle();
        }
      }
      expect(modes, [MessagePrivacyMode.strict]);
      expect(themeContexts, [('work', 'archive', 'message')]);
      final reopened = ReadingThemePreferences(
        profileDirectory: () async => profile.path,
        storage: SharedPreferencesAsync(),
      );
      addTearDown(reopened.dispose);
      await waitFor(tester, () => !reopened.busy);
      expect(reopened.theme, MessageReadingTheme.imessage);
      expect(await profile.list().toList(), isEmpty);
      expect(tester.takeException(), isNull);
    },
    skip: !Platform.isIOS && !Platform.isMacOS,
  );

  testWidgets(
    'native links require confirmation while the WebView stays offline',
    (tester) async {
      final platformLauncher = UrlLauncherPlatform.instance;
      expect(
        await platformLauncher.supportsMode(
          PreferredLaunchMode.externalApplication,
        ),
        isTrue,
      );
      final launcher = _LinkLauncher();
      UrlLauncherPlatform.instance = launcher;
      addTearDown(() => UrlLauncherPlatform.instance = platformLauncher);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = <String>[];
      final subscription = server.listen((request) async {
        requests.add(request.uri.path);
        request.response.headers.contentType = ContentType.text;
        request.response.write('fixture');
        await request.response.close();
      });
      addTearDown(() async {
        await server.close(force: true);
        await subscription.cancel();
      });
      final origin = 'http://127.0.0.1:${server.port}';

      // Prove WebKit can reach the fixture before testing that the reader blocks it.
      final control = WebViewController();
      await control.loadHtmlString('<img src="$origin/control">');
      await tester.pumpWidget(
        CupertinoApp(home: WebViewWidget(controller: control)),
      );
      await waitFor(tester, () => requests.contains('/control'));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      requests.clear();

      await tester.pumpWidget(
        CupertinoApp(
          home: MessageHtmlView(
            sanitizedHtml:
                '''
<a href="$origin/link?x=1&amp;y=2" target="_blank" style="display:block;height:100px">Open website</a>
<script>document.title='script executed'; fetch('$origin/script');</script>
<img src="$origin/image">
<style>@import url('$origin/import'); body { background-image: url('$origin/background'); }</style>
<link rel="stylesheet" href="$origin/stylesheet">
<iframe src="$origin/frame"></iframe>
<object data="$origin/object"></object>
<form action="$origin/form"><button>Submit</button></form>
<p>Offline body</p>''',
          ),
        ),
      );
      await waitFor(
        tester,
        () =>
            find.byType(WebViewWidget).evaluate().isNotEmpty &&
            find.byType(CupertinoActivityIndicator).evaluate().isEmpty,
      );
      final view = find.byType(WebViewWidget);
      final controller = WebViewController.fromPlatform(
        tester.widget<WebViewWidget>(view).platform.params.controller,
      );
      // Flutter's synthetic pointer events do not exercise native WebView taps.
      await controller.loadRequest(Uri.parse('$origin/link?x=1&y=2'));
      await waitFor(
        tester,
        () => find.text('Open web link?').evaluate().isNotEmpty,
      );
      expect(find.text('$origin/link?x=1&y=2'), findsOneWidget);
      expect(launcher.urls, isEmpty);
      expect(requests, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(launcher.urls, isEmpty);
      await controller.loadRequest(Uri.parse('$origin/link?x=1&y=2'));
      await waitFor(
        tester,
        () => find.text('Open web link?').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(launcher.urls, ['$origin/link?x=1&y=2']);
      expect(launcher.modes, [PreferredLaunchMode.externalApplication]);
      expect(await controller.getTitle(), 'Pebble message');
      expect(await controller.currentUrl(), 'about:blank');
      expect(requests, isEmpty);
      expect(tester.takeException(), isNull);
    },
    skip: !Platform.isIOS && !Platform.isMacOS,
  );
}
