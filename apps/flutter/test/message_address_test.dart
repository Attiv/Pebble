import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/message_html_view.dart';
import 'package:pebble/rust_api.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'support/reader_fixture.dart';
import 'support/webview_fixture.dart';

void main() {
  late FakeWebViewPlatform platform;
  late List<String> copies;
  late List<MessagePrivacyMode> modes;
  late MessageDetail detail;
  var failCopy = false;
  Completer<void>? pendingCopy;

  Future<MessageDetail?> load({
    required String accountId,
    String? folderId,
    required String messageId,
    required MessagePrivacyMode privacyMode,
  }) async {
    modes.add(privacyMode);
    return detail;
  }

  Future<void> pumpReader(
    WidgetTester tester, {
    String accountId = 'work',
    String? folderId = 'archive',
    String messageId = 'message',
    LoadMessageDetail? loader,
    bool chinese = false,
    bool dark = false,
    double textScale = 1,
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

  Future<void> openSender(WidgetTester tester) async {
    final sender = find.byKey(const ValueKey('message-sender-address'));
    await Scrollable.ensureVisible(tester.element(sender), alignment: 0.5);
    await tester.pumpAndSettle();
    final viewport = find
        .ancestor(of: sender, matching: find.byType(Scrollable))
        .first;
    final visible = tester.getRect(sender).intersect(tester.getRect(viewport));
    expect(visible.isEmpty, isFalse);
    await tester.tapAt(visible.center);
    await tester.pumpAndSettle();
  }

  Finder sheetAddress(String address) => find.descendant(
    of: find.byType(CupertinoActionSheet),
    matching: find.text(address),
  );

  setUp(() {
    platform = FakeWebViewPlatform();
    WebViewPlatform.instance = platform;
    copies = [];
    modes = [];
    detail = readerDetail(folderId: 'archive', attachments: const []);
    failCopy = false;
    pendingCopy = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copies.add((call.arguments as Map)['text'] as String);
            await pendingCopy?.future;
            if (failCopy) throw PlatformException(code: '/private/native/path');
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets('copying sender is explicit and preserves the native document', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pumpReader(tester);
    final privacy = find.byKey(const ValueKey('message-privacy'));
    await tester.ensureVisible(privacy);
    await tester.pumpAndSettle();
    await tester.tap(privacy);
    await tester.pumpAndSettle();
    final images = find.byKey(const ValueKey('toggle-message-images'));
    await tester.ensureVisible(images);
    await tester.pumpAndSettle();
    await tester.tap(images);
    await tester.pumpAndSettle();
    final state = tester.state(find.byType(MessageHtmlView));
    final controllers = List.of(platform.controllers);
    final controller = controllers.last;
    final loads = controller.calls.where((call) => call == 'load').length;
    final sender = find.byKey(const ValueKey('message-sender-address'));
    expect(tester.getSize(sender).height, greaterThanOrEqualTo(44));
    expect(
      tester.getSemantics(sender),
      isSemantics(isButton: true, hint: 'Show address actions'),
    );
    await openSender(tester);
    expect(find.text('Tap an address to copy it.'), findsOneWidget);
    expect(copies, isEmpty);
    expect(
      tester.widget<ModalBarrier>(find.byType(ModalBarrier).last).color?.a,
      1,
    );
    await tester.tap(sheetAddress('team@example.invalid'));
    await tester.pumpAndSettle();
    expect(copies, ['team@example.invalid']);
    final status = find.text('Address copied');
    expect(status, findsOneWidget);
    expect(tester.getSemantics(status), isSemantics(isLiveRegion: true));
    expect(tester.state(find.byType(MessageHtmlView)), same(state));
    expect(platform.controllers, controllers);
    expect(controller.calls.where((call) => call == 'load'), hasLength(loads));
    expect(modes, [MessagePrivacyMode.strict, MessagePrivacyMode.loadOnce]);
    expect(
      tester
          .widget<MessageHtmlView>(find.byType(MessageHtmlView))
          .allowRemoteImages,
      isTrue,
    );
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('cancel and barrier dismissal never write to the clipboard', (
    tester,
  ) async {
    await pumpReader(tester);
    await openSender(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await openSender(tester);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.byType(CupertinoActionSheet), findsNothing);
    expect(copies, isEmpty);
  });

  testWidgets('a dismissed action cannot copy or close a newer sheet', (
    tester,
  ) async {
    await pumpReader(tester);
    await openSender(tester);
    final obsolete = tester
        .widget<CupertinoActionSheetAction>(
          find.ancestor(
            of: sheetAddress('team@example.invalid'),
            matching: find.byType(CupertinoActionSheetAction),
          ),
        )
        .onPressed;
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await openSender(tester);
    obsolete();
    await tester.pumpAndSettle();
    expect(copies, isEmpty);
    expect(find.byType(CupertinoActionSheet), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'recipient groups retain display names and copy only the address',
    (tester) async {
      detail = readerDetail(
        folderId: 'archive',
        toList: const [
          EmailRecipient(name: ' One ', address: ' One@example.invalid '),
          EmailRecipient(address: 'one@example.invalid'),
          EmailRecipient(address: ' '),
          EmailRecipient(address: 'two@example.invalid'),
          EmailRecipient(address: 'three@example.invalid'),
          EmailRecipient(
            name: '<b>Four</b>',
            address: '<script>@example.invalid',
          ),
        ],
        ccList: const [EmailRecipient(address: 'cc@example.invalid')],
        bccList: const [EmailRecipient(address: 'bcc@example.invalid')],
        attachments: const [],
      );
      await pumpReader(tester);
      final recipients = find.textContaining('To: One');
      await tester.ensureVisible(recipients);
      await tester.pumpAndSettle();
      await tester.tap(recipients);
      await tester.pumpAndSettle();
      expect(sheetAddress('One@example.invalid'), findsOneWidget);
      expect(sheetAddress('one@example.invalid'), findsNothing);
      expect(sheetAddress('<script>@example.invalid'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('message-toggle-recipients'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      for (final (label, address) in [
        ('To: One', '<script>@example.invalid'),
        ('Cc:', 'cc@example.invalid'),
        ('Bcc:', 'bcc@example.invalid'),
      ]) {
        final group = find.textContaining(label);
        await tester.ensureVisible(group);
        await tester.pumpAndSettle();
        await tester.tap(group);
        await tester.pumpAndSettle();
        final action = sheetAddress(address);
        await tester.ensureVisible(action);
        await tester.tap(action);
        await tester.pumpAndSettle();
        expect(copies.last, address);
      }
      expect(copies, hasLength(3));
      expect(modes, [MessagePrivacyMode.strict]);
    },
  );

  testWidgets('clipboard errors are redacted and the address can be retried', (
    tester,
  ) async {
    await pumpReader(tester);
    failCopy = true;
    await openSender(tester);
    await tester.tap(sheetAddress('team@example.invalid'));
    await tester.pumpAndSettle();
    expect(
      find.text('Could not copy address. Tap the address to retry.'),
      findsOneWidget,
    );
    expect(find.textContaining('/private'), findsNothing);
    failCopy = false;
    await openSender(tester);
    await tester.tap(sheetAddress('team@example.invalid'));
    await tester.pumpAndSettle();
    expect(find.text('Address copied'), findsOneWidget);
    expect(copies, ['team@example.invalid', 'team@example.invalid']);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'duplicate actions cannot pop the reader or repeat a pending copy',
    (tester) async {
      await pumpReader(tester);
      final sender = tester.widget<CupertinoButton>(
        find.byKey(const ValueKey('message-sender-address')),
      );
      sender.onPressed!();
      sender.onPressed!();
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoActionSheet), findsOneWidget);
      final action = tester.widget<CupertinoActionSheetAction>(
        find.ancestor(
          of: sheetAddress('team@example.invalid'),
          matching: find.byType(CupertinoActionSheetAction),
        ),
      );
      pendingCopy = Completer<void>();
      action.onPressed();
      action.onPressed();
      await tester.pumpAndSettle();
      sender.onPressed!();
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoActionSheet), findsNothing);
      expect(find.byType(MessageDetailPage), findsOneWidget);
      expect(copies, ['team@example.invalid']);
      pendingCopy!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Address copied'), findsOneWidget);
    },
  );

  for (final contextChange in ['account', 'folder', 'message', 'loader']) {
    testWidgets(
      'obsolete address action is ignored after $contextChange changes',
      (tester) async {
        await pumpReader(tester);
        await openSender(tester);
        detail = readerDetail(
          accountId: contextChange == 'account' ? 'personal' : 'work',
          folderId: contextChange == 'folder' ? 'inbox' : 'archive',
          id: contextChange == 'message' ? 'other' : 'message',
          attachments: const [],
        );
        await pumpReader(
          tester,
          accountId: detail.accountId,
          folderId: detail.folderId,
          messageId: detail.id,
          loader: contextChange == 'loader'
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
              : null,
        );
        await tester.tap(sheetAddress('team@example.invalid'));
        await tester.pumpAndSettle();
        expect(copies, isEmpty);
        expect(find.text('Address copied'), findsNothing);
        expect(find.byType(MessageDetailPage), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'disposed reader ignores an open sheet and pending copy failures',
    (tester) async {
      await pumpReader(tester);
      await openSender(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(copies, isEmpty);
      await pumpReader(tester);
      await openSender(tester);
      pendingCopy = Completer<void>();
      failCopy = true;
      await tester.tap(sheetAddress('team@example.invalid'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      pendingCopy!.complete();
      await tester.pumpAndSettle();
      expect(copies, ['team@example.invalid']);
      expect(tester.takeException(), isNull);
    },
  );

  for (final dark in [false, true]) {
    testWidgets('Chinese address sheet wraps maximum text in dark=$dark', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final address = '${'sender' * 15}@example.invalid';
      detail = readerDetail(
        folderId: 'archive',
        fromName: '项目团队很长的发件人名称',
        fromAddress: address,
        attachments: const [],
      );
      await pumpReader(tester, chinese: true, dark: dark, textScale: 3.2);
      await openSender(tester);
      expect(find.text('发件人'), findsOneWidget);
      expect(find.text('点按地址以复制。'), findsOneWidget);
      final action = sheetAddress(address);
      await tester.ensureVisible(action);
      await tester.pumpAndSettle();
      final viewport = find
          .ancestor(of: action, matching: find.byType(Scrollable))
          .first;
      final visible = tester
          .getRect(action)
          .intersect(tester.getRect(viewport));
      expect(visible.isEmpty, isFalse);
      await tester.tapAt(visible.center);
      await tester.pumpAndSettle();
      expect(copies, [address]);
      expect(find.text('地址已复制'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'wide address sheets remain bounded and empty senders are disabled',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await pumpReader(tester);
      await openSender(tester);
      expect(
        tester.getSize(find.byType(CupertinoActionSheet)).width,
        lessThanOrEqualTo(600),
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      detail = readerDetail(folderId: 'other', fromAddress: ' ');
      await pumpReader(tester, folderId: 'other');
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('message-sender-address')),
            )
            .onPressed,
        isNull,
      );
      expect(copies, isEmpty);
    },
  );
}
