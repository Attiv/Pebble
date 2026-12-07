import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/message_html_view.dart';
import 'package:pebble/rust_api.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'support/reader_fixture.dart';
import 'support/webview_fixture.dart';

Future<void> pumpReader(
  WidgetTester tester,
  LoadMessageDetail load, {
  String accountId = 'work',
  String? folderId = 'archive',
  String messageId = 'message',
}) async {
  await tester.pumpWidget(
    CupertinoApp(
      home: MessageDetailPage(
        accountId: accountId,
        folderId: folderId,
        messageId: messageId,
        loadMessageDetail: load,
      ),
    ),
  );
  await tester.pump();
}

Future<void> openPrivacy(WidgetTester tester) async {
  final button = find.byKey(const ValueKey('message-privacy'));
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

Future<void> toggleImages(WidgetTester tester) async {
  await openPrivacy(tester);
  await confirmImages(tester);
  await tester.pumpAndSettle();
}

Future<void> confirmImages(WidgetTester tester) async {
  final action = find.byKey(const ValueKey('toggle-message-images'));
  await tester.ensureVisible(action);
  await tester.pumpAndSettle();
  await tester.tap(action);
}

void main() {
  late FakeWebViewPlatform platform;

  setUp(() {
    platform = FakeWebViewPlatform();
    WebViewPlatform.instance = platform;
  });

  testWidgets(
    'images require confirmation and can be blocked again in the same folder',
    (tester) async {
      final calls = <(String, String?, String, MessagePrivacyMode)>[];
      await pumpReader(tester, ({
        required accountId,
        folderId,
        required messageId,
        required privacyMode,
      }) async {
        calls.add((accountId, folderId, messageId, privacyMode));
        return readerDetail(folderId: folderId);
      });
      await tester.pumpAndSettle();
      expect(calls, [
        ('work', 'archive', 'message', MessagePrivacyMode.strict),
      ]);
      await openPrivacy(tester);
      expect(
        find.textContaining('IP address and reading time'),
        findsOneWidget,
      );
      expect(find.textContaining('This choice is not saved'), findsOneWidget);
      expect(
        tester.widget<ModalBarrier>(find.byType(ModalBarrier).last).color?.a,
        1,
      );
      expect(calls, hasLength(1));
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(platform.controllers.single.document, contains('img-src data:;'));
      await toggleImages(tester);
      expect(calls.last, (
        'work',
        'archive',
        'message',
        MessagePrivacyMode.loadOnce,
      ));
      expect(
        platform.controllers.last.document,
        contains('img-src data: https: http:;'),
      );
      expect(find.text('Images allowed for this reading'), findsOneWidget);
      await toggleImages(tester);
      expect(calls.last, (
        'work',
        'archive',
        'message',
        MessagePrivacyMode.strict,
      ));
      expect(platform.controllers.last.document, contains('img-src data:;'));
      expect(calls, hasLength(3));
    },
  );

  testWidgets('persisted trusted markup still needs this reading permission', (
    tester,
  ) async {
    await pumpReader(
      tester,
      ({
        required accountId,
        folderId,
        required messageId,
        required privacyMode,
      }) async => readerDetail(
        folderId: folderId,
        bodyHtml: '<img src="https://trusted.example.invalid/picture.png">',
        imagesBlocked: 0,
        trackersBlocked: const [],
      ),
    );
    await tester.pumpAndSettle();
    expect(platform.controllers.single.document, contains('img-src data:;'));
    await toggleImages(tester);
    expect(
      platform.controllers.last.document,
      contains('img-src data: https: http:;'),
    );
  });

  for (final change in ['account', 'folder', 'message', 'loader']) {
    testWidgets('changing $change resets image permission', (tester) async {
      final modes = <MessagePrivacyMode>[];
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
        );
      }

      await pumpReader(tester, load);
      await tester.pumpAndSettle();
      await toggleImages(tester);
      expect(modes.last, MessagePrivacyMode.loadOnce);
      await pumpReader(
        tester,
        change == 'loader'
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
        accountId: change == 'account' ? 'personal' : 'work',
        folderId: change == 'folder' ? null : 'archive',
        messageId: change == 'message' ? 'new' : 'message',
      );
      await tester.pumpAndSettle();
      expect(modes.last, MessagePrivacyMode.strict);
      await tester.scrollUntilVisible(
        find.byType(MessageHtmlView),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(platform.controllers.last.document, contains('img-src data:;'));
      expect(
        tester
            .widget<MessageHtmlView>(find.byType(MessageHtmlView))
            .allowRemoteImages,
        isFalse,
      );
    });
  }

  testWidgets(
    'duplicate prompts and approval for an obsolete message do not load images',
    (tester) async {
      final modes = <MessagePrivacyMode>[];
      Future<MessageDetail?> load({
        required String accountId,
        String? folderId,
        required String messageId,
        required MessagePrivacyMode privacyMode,
      }) async {
        modes.add(privacyMode);
        return readerDetail(id: messageId, folderId: folderId);
      }

      await pumpReader(tester, load);
      await tester.pumpAndSettle();
      final callback = tester
          .widget<CupertinoButton>(
            find.byKey(const ValueKey('message-privacy')),
          )
          .onPressed!;
      callback();
      callback();
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoAlertDialog), findsOneWidget);
      await pumpReader(tester, load, messageId: 'new');
      await tester.pumpAndSettle();
      await confirmImages(tester);
      await tester.pumpAndSettle();
      expect(modes, [MessagePrivacyMode.strict, MessagePrivacyMode.strict]);
      expect(platform.controllers.last.document, contains('img-src data:;'));
    },
  );

  testWidgets('late permitted HTML cannot replace a different message', (
    tester,
  ) async {
    final pending = Completer<MessageDetail?>();
    Future<MessageDetail?> load({
      required String accountId,
      String? folderId,
      required String messageId,
      required MessagePrivacyMode privacyMode,
    }) async => privacyMode == MessagePrivacyMode.loadOnce
        ? pending.future
        : readerDetail(id: messageId, folderId: folderId);
    await pumpReader(tester, load);
    await tester.pumpAndSettle();
    await openPrivacy(tester);
    await confirmImages(tester);
    await tester.pump();
    await pumpReader(tester, load, messageId: 'new');
    await tester.pumpAndSettle();
    pending.complete(
      readerDetail(
        folderId: 'archive',
        bodyHtml: '<p>Obsolete permitted body</p>',
      ),
    );
    await tester.pumpAndSettle();
    expect(
      platform.controllers.last.document,
      isNot(contains('Obsolete permitted body')),
    );
    expect(platform.controllers.last.document, contains('img-src data:;'));
  });

  testWidgets(
    'a failed privacy reload stays redacted and retries its exact scope',
    (tester) async {
      final modes = <MessagePrivacyMode>[];
      await pumpReader(tester, ({
        required accountId,
        folderId,
        required messageId,
        required privacyMode,
      }) async {
        modes.add(privacyMode);
        expect(
          (accountId, folderId, messageId),
          ('work', 'archive', 'message'),
        );
        if (modes.length == 2) throw StateError('/private/profile/secret.db');
        return readerDetail(folderId: folderId);
      });
      await tester.pumpAndSettle();
      await toggleImages(tester);
      expect(find.text('Message unavailable'), findsOneWidget);
      expect(find.textContaining('secret.db'), findsNothing);
      expect(find.byType(MessageHtmlView), findsNothing);
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(modes, [
        MessagePrivacyMode.strict,
        MessagePrivacyMode.loadOnce,
        MessagePrivacyMode.loadOnce,
      ]);
      expect(
        platform.controllers.last.document,
        contains('img-src data: https: http:;'),
      );
    },
  );

  testWidgets(
    'privacy confirmation fits maximum text on a narrow dark screen',
    (tester) async {
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 3.2;
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      await pumpReader(
        tester,
        ({
          required accountId,
          folderId,
          required messageId,
          required privacyMode,
        }) async => readerDetail(folderId: folderId),
      );
      await tester.pumpAndSettle();
      await openPrivacy(tester);
      expect(find.text('Load images once'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await confirmImages(tester);
      await tester.pumpAndSettle();
      expect(find.text('Images allowed for this reading'), findsOneWidget);
    },
  );
}
