import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_contact_sheet.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/message_html_view.dart';
import 'package:pebble/rust_api.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'support/reader_fixture.dart';
import 'support/webview_fixture.dart';

void main() {
  late FakeWebViewPlatform platform;
  late List<(String, String?, String, String)> requests;
  late List<bool Function()> active;
  late Future<SavedContact?> Function() result;
  var copies = 0;
  var detailLoads = 0;

  Future<SavedContact?> loadContact({
    required String accountId,
    String? folderId,
    required String messageId,
    required String address,
    required bool Function() isCurrent,
  }) {
    requests.add((accountId, folderId, messageId, address));
    active.add(isCurrent);
    return result();
  }

  Future<MessageDetail?> loadDetail({
    required String accountId,
    String? folderId,
    required String messageId,
    required MessagePrivacyMode privacyMode,
  }) async {
    detailLoads++;
    return readerDetail(
      accountId: accountId,
      folderId: folderId,
      id: messageId,
      attachments: const [],
    );
  }

  Future<void> pumpReader(
    WidgetTester tester, {
    String accountId = 'work',
    String? folderId = 'archive',
    String messageId = 'message',
    LoadMessageContact? loader,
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
          loadMessageDetail: loadDetail,
          loadMessageContact: loader ?? loadContact,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openAddresses(WidgetTester tester, {String? group}) async {
    final sender = group == null
        ? find.byKey(const ValueKey('message-sender-address'))
        : find.textContaining(group);
    await Scrollable.ensureVisible(tester.element(sender), alignment: 0.5);
    await tester.pumpAndSettle();
    final scroll = find
        .ancestor(of: sender, matching: find.byType(Scrollable))
        .first;
    await tester.tapAt(
      tester.getRect(sender).intersect(tester.getRect(scroll)).center,
    );
    await tester.pumpAndSettle();
  }

  Future<void> openContact(
    WidgetTester tester, {
    String address = 'team@example.invalid',
  }) async {
    final action = find.byKey(ValueKey('view-contact-$address'));
    await tester.ensureVisible(action);
    await tester.tap(action);
    // A pending lookup keeps the activity indicator animating.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  setUp(() {
    platform = FakeWebViewPlatform();
    WebViewPlatform.instance = platform;
    requests = [];
    active = [];
    copies = 0;
    detailLoads = 0;
    result = () async => readerContact;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') copies++;
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets(
    'saved contact lookup is explicit, scoped, and leaves the body and clipboard alone',
    (tester) async {
      await pumpReader(tester);
      final privacy = find.byKey(const ValueKey('message-privacy'));
      await tester.ensureVisible(privacy);
      await tester.tap(privacy);
      await tester.pumpAndSettle();
      final images = find.byKey(const ValueKey('toggle-message-images'));
      await tester.ensureVisible(images);
      await tester.tap(images);
      await tester.pumpAndSettle();
      final body = tester.state(find.byType(MessageHtmlView));
      final controllers = List.of(platform.controllers);
      final loads = controllers.last.calls
          .where((call) => call == 'load')
          .length;
      await openAddresses(tester);
      expect(requests, isEmpty);
      await openContact(tester);
      await tester.pumpAndSettle();
      expect(requests, [
        ('work', 'archive', 'message', 'team@example.invalid'),
      ]);
      expect(find.text('<b>Project team</b>'), findsOneWidget);
      expect(find.text('Literal <script>notes</script>'), findsOneWidget);
      expect(find.text('Favorite contact'), findsOneWidget);
      expect(find.text('Work · Primary email'), findsOneWidget);
      expect(find.text('Personal'), findsOneWidget);
      expect(find.text('other@example.invalid'), findsOneWidget);
      expect(active.single(), isTrue);
      expect(copies, 0);
      expect(detailLoads, 2);
      expect(
        tester
            .widget<MessageHtmlView>(find.byType(MessageHtmlView))
            .allowRemoteImages,
        isTrue,
      );
      expect(tester.state(find.byType(MessageHtmlView)), same(body));
      expect(platform.controllers, controllers);
      expect(
        controllers.last.calls.where((call) => call == 'load'),
        hasLength(loads),
      );
      expect(
        tester.widget<ModalBarrier>(find.byType(ModalBarrier).last).color?.a,
        1,
      );
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(active.single(), isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('recipient contact actions use the selected address', (
    tester,
  ) async {
    result = () async => null;
    await pumpReader(tester);
    await openAddresses(tester, group: 'To:');
    await openContact(tester, address: 'work@example.invalid');
    await tester.pumpAndSettle();
    expect(requests.single, (
      'work',
      'archive',
      'message',
      'work@example.invalid',
    ));
    expect(find.text('No saved contact for this address.'), findsOneWidget);
    expect(copies, 0);
  });

  testWidgets(
    'pending contact lookup can be dismissed and its late result is ignored',
    (tester) async {
      final pending = Completer<SavedContact?>();
      result = () => pending.future;
      await pumpReader(tester);
      await openAddresses(tester);
      await openContact(tester);
      expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(active.single(), isFalse);
      pending.complete(readerContact);
      await tester.pumpAndSettle();
      expect(find.byType(MessageContactSheet), findsNothing);
      expect(find.text('Literal <script>notes</script>'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'contact errors are redacted and duplicate retries are serialized',
    (tester) async {
      result = () => Future.error(StateError('/private/profile/secret'));
      await pumpReader(tester);
      await openAddresses(tester);
      await openContact(tester);
      await tester.pumpAndSettle();
      expect(
        find.text('Could not read contact. Please retry.'),
        findsOneWidget,
      );
      expect(find.textContaining('/private'), findsNothing);
      final pending = Completer<SavedContact?>();
      result = () => pending.future;
      final retry = tester
          .widget<CupertinoActionSheetAction>(
            find.ancestor(
              of: find.text('Retry'),
              matching: find.byType(CupertinoActionSheetAction),
            ),
          )
          .onPressed;
      retry();
      retry();
      await tester.pump();
      expect(requests, hasLength(2));
      pending.complete(readerContact);
      await tester.pumpAndSettle();
      expect(find.text('<b>Project team</b>'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a contact for a different address is rejected', (tester) async {
    result = () async => const SavedContact(
      id: 'wrong',
      displayName: 'Wrong contact',
      notes: 'Wrong notes',
      isFavorite: false,
      emails: [],
    );
    await pumpReader(tester);
    await openAddresses(tester);
    await openContact(tester);
    await tester.pumpAndSettle();
    expect(find.text('Wrong contact'), findsNothing);
    expect(find.text('Wrong notes'), findsNothing);
    expect(find.text('Could not read contact. Please retry.'), findsOneWidget);
  });

  for (final scope in ['account', 'folder', 'message', 'loader']) {
    testWidgets(
      'changing $scope invalidates a pending contact and prevents another query',
      (tester) async {
        final pending = Completer<SavedContact?>();
        result = () => pending.future;
        await pumpReader(tester);
        await openAddresses(tester);
        await openContact(tester);
        await tester.pumpWidget(
          CupertinoApp(
            home: MessageDetailPage(
              accountId: scope == 'account' ? 'other' : 'work',
              folderId: scope == 'folder' ? 'inbox' : 'archive',
              messageId: scope == 'message' ? 'other' : 'message',
              loadMessageDetail: loadDetail,
              loadMessageContact: scope == 'loader'
                  ? ({
                      required accountId,
                      folderId,
                      required messageId,
                      required address,
                      required isCurrent,
                    }) => loadContact(
                      accountId: accountId,
                      folderId: folderId,
                      messageId: messageId,
                      address: address,
                      isCurrent: isCurrent,
                    )
                  : loadContact,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(active.single(), isFalse);
        pending.complete(readerContact);
        await tester.pumpAndSettle();
        expect(find.text('<b>Project team</b>'), findsNothing);
        expect(
          find.text('The original message is no longer available.'),
          findsOneWidget,
        );
        expect(find.text('Retry'), findsNothing);
        expect(requests, hasLength(1));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('disposed reader ignores a late failing lookup', (tester) async {
    final pending = Completer<SavedContact?>();
    result = () => pending.future;
    await pumpReader(tester);
    await openAddresses(tester);
    await openContact(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    pending.completeError(StateError('/private/obsolete'));
    await tester.pumpAndSettle();
    expect(active.single(), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('changing the message clears an already displayed contact', (
    tester,
  ) async {
    await pumpReader(tester);
    await openAddresses(tester);
    await openContact(tester);
    await tester.pumpAndSettle();
    expect(find.text(readerContact.notes), findsOneWidget);
    await pumpReader(tester, messageId: 'other');
    expect(find.text(readerContact.notes), findsNothing);
    expect(
      find.text('The original message is no longer available.'),
      findsOneWidget,
    );
    expect(active.single(), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Chinese dark contact sheet wraps and scrolls at maximum text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    result = () async => SavedContact(
      id: 'long',
      displayName: '很长的联系人姓名' * 20,
      notes: '很长的本地联系人备注。' * 200,
      isFavorite: true,
      emails: readerContact.emails,
    );
    await pumpReader(tester, chinese: true, dark: true, textScale: 3.2);
    await openAddresses(tester);
    await openContact(tester);
    await tester.pumpAndSettle();
    expect(find.text('已保存联系人'), findsOneWidget);
    expect(find.text('工作 · 主要邮箱'), findsOneWidget);
    expect(
      tester.getSize(find.byType(CupertinoActionSheet)).width,
      lessThanOrEqualTo(320),
    );
    expect(tester.getRect(find.text('完成')).bottom, lessThanOrEqualTo(700));
    final notesHeading = find.text('备注');
    await tester.ensureVisible(notesHeading);
    await tester.pumpAndSettle();
    expect(tester.getRect(notesHeading).top, greaterThanOrEqualTo(0));
    expect(
      tester.getRect(notesHeading).bottom,
      lessThan(tester.getRect(find.text('完成')).top),
    );
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(MessageContactSheet), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('wide contact sheets retain the existing 600 point bound', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpReader(tester);
    await openAddresses(tester);
    await openContact(tester);
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(CupertinoActionSheet)).width,
      lessThanOrEqualTo(600),
    );
    expect(tester.takeException(), isNull);
  });

  for (final dark in [false, true]) {
    testWidgets('contact details retain readable system ink in dark=$dark', (
      tester,
    ) async {
      await pumpReader(tester, dark: dark);
      await openAddresses(tester);
      await openContact(tester);
      await tester.pumpAndSettle();
      final element = tester.element(find.text(readerContact.notes));
      final ink = DefaultTextStyle.of(element).style.color!;
      expect(ink, CupertinoColors.label.resolveFrom(element));
      final paper = CupertinoColors.systemBackground.resolveFrom(element);
      final light = ink.computeLuminance();
      final background = paper.computeLuminance();
      final contrast = light > background
          ? (light + 0.05) / (background + 0.05)
          : (background + 0.05) / (light + 0.05);
      expect(contrast, greaterThanOrEqualTo(4.5));
    });
  }

  testWidgets('normal app navigation forwards the contact boundary', (
    tester,
  ) async {
    await tester.pumpWidget(
      PebbleApp(
        locale: const Locale('en'),
        loadAccounts: () async => [readerAccount],
        loadFolders: (accountId) async => [],
        loadMessages: ({accountId, folderId, required offset}) async =>
            const MessagePage(messages: [readerPreview], hasMore: false),
        loadMessageDetail: loadDetail,
        loadMessageContact: loadContact,
      ),
    );
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('message-message'));
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();
    await openAddresses(tester);
    await openContact(tester);
    await tester.pumpAndSettle();
    expect(requests.single, ('work', null, 'message', 'team@example.invalid'));
    expect(find.text('<b>Project team</b>'), findsOneWidget);
  });
}
