import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/message_header.dart';
import 'package:pebble/message_html_view.dart';
import 'package:pebble/message_reading_theme.dart';
import 'package:pebble/reading_theme_preferences.dart';
import 'package:pebble/rust_api.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'support/reader_fixture.dart';
import 'support/theme_preferences_fixture.dart';
import 'support/webview_fixture.dart';

void main() {
  late Directory directory;
  late MemoryThemeStorage storage;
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

  Future<ReadingThemePreferences> create(WidgetTester tester) async {
    final preferences = await tester.runAsync(() async {
      final preferences = ReadingThemePreferences(
        profileDirectory: () async => directory.path,
        storage: storage,
      );
      final completion = Completer<void>();
      void changed() {
        if (!preferences.busy && !completion.isCompleted) completion.complete();
      }

      preferences.addListener(changed);
      await completion.future.timeout(const Duration(seconds: 5));
      preferences.removeListener(changed);
      return preferences;
    });
    addTearDown(preferences!.dispose);
    return preferences;
  }

  Future<void> pumpReader(
    WidgetTester tester,
    ReadingThemePreferences preferences, {
    String accountId = 'work',
    String? folderId = 'archive',
    String messageId = 'message',
    bool largeChinese = false,
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        locale: Locale(largeChinese ? 'zh' : 'en'),
        supportedLocales: const [Locale('en'), Locale('zh')],
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        theme: CupertinoThemeData(
          brightness: largeChinese ? Brightness.dark : Brightness.light,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(largeChinese ? 3.2 : 1)),
          child: child!,
        ),
        home: MessageDetailPage(
          accountId: accountId,
          folderId: folderId,
          messageId: messageId,
          loadMessageDetail: load,
          readingThemePreferences: preferences,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> choose(WidgetTester tester, MessageReadingTheme theme) async {
    await tester.tap(find.byKey(const ValueKey('message-reading-theme')));
    await tester.pumpAndSettle();
    final action = find.byKey(ValueKey('reading-theme-${theme.name}'));
    await tester.ensureVisible(action);
    await tester.tap(action);
    await tester.pumpAndSettle();
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('pebble-theme-widget-');
    storage = MemoryThemeStorage();
    platform = FakeWebViewPlatform();
    WebViewPlatform.instance = platform;
    modes = [];
  });

  tearDown(() => directory.delete(recursive: true));

  testWidgets(
    'app navigation retains a saved selection and a new app instance restores it',
    (tester) async {
      final preferences = await create(tester);
      Future<void> pumpApp(ReadingThemePreferences settings) async {
        await tester.pumpWidget(
          PebbleApp(
            locale: const Locale('en'),
            readingThemePreferences: settings,
            loadAccounts: () async => [readerAccount],
            loadFolders: (_) async => [],
            loadMessages: ({accountId, folderId, required offset}) async =>
                const MessagePage(messages: [readerPreview], hasMore: false),
            loadMessageDetail: load,
          ),
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const ValueKey('message-message')),
        );
        await tester.tap(find.byKey(const ValueKey('message-message')));
        await tester.pumpAndSettle();
      }

      await pumpApp(preferences);
      await choose(tester, MessageReadingTheme.letter);
      expect(storage.values.values.single, 'letter');
      expect(find.text('Appearance saved for this profile.'), findsOneWidget);
      await tester.tap(find.byType(CupertinoNavigationBarBackButton));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('message-message')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<MessageHeader>(find.byType(MessageHeader)).readingTheme,
        MessageReadingTheme.letter,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      final reopened = await create(tester);
      await pumpApp(reopened);
      expect(
        tester.widget<MessageHeader>(find.byType(MessageHeader)).readingTheme,
        MessageReadingTheme.letter,
      );
      expect(storage.writes, hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'message context resets image permission but keeps the profile appearance',
    (tester) async {
      final preferences = await create(tester);
      await pumpReader(tester, preferences);
      final privacy = find.byKey(const ValueKey('message-privacy'));
      await tester.ensureVisible(privacy);
      await tester.tap(privacy);
      await tester.pumpAndSettle();
      final allow = find.byKey(const ValueKey('toggle-message-images'));
      await tester.ensureVisible(allow);
      await tester.tap(allow);
      await tester.pumpAndSettle();
      expect(preferences.theme, MessageReadingTheme.card);
      expect(
        platform.controllers.last.document,
        contains('img-src data: https: http:;'),
      );
      await choose(tester, MessageReadingTheme.telegram);
      await pumpReader(
        tester,
        preferences,
        accountId: 'other',
        folderId: null,
        messageId: 'second',
      );
      expect(
        tester.widget<MessageHeader>(find.byType(MessageHeader)).readingTheme,
        MessageReadingTheme.telegram,
      );
      final body = find.byType(MessageHtmlView);
      if (body.evaluate().isEmpty) {
        await tester.scrollUntilVisible(
          body,
          200,
          scrollable: find.byType(Scrollable).first,
        );
      }
      expect(tester.widget<MessageHtmlView>(body).allowRemoteImages, isFalse);
      expect(platform.controllers.last.document, contains('img-src data:;'));
      expect(storage.writes, hasLength(1));
    },
  );

  testWidgets(
    'read failure is redacted, allows temporary selection and offers reload',
    (tester) async {
      storage.errors['read'] = StateError('/private/profile/secret.db');
      final preferences = await create(tester);
      await pumpReader(tester, preferences);
      expect(
        find.text('Saved appearance unavailable. This choice is temporary.'),
        findsOneWidget,
      );
      expect(find.textContaining('secret.db'), findsNothing);
      await choose(tester, MessageReadingTheme.wechat);
      expect(preferences.theme, MessageReadingTheme.wechat);
      expect(storage.writes, isEmpty);
      storage.errors.remove('read');
      final retry = find.byKey(const ValueKey('retry-reading-theme'));
      await tester.ensureVisible(retry);
      await tester.runAsync(() async {
        await tester.tap(retry);
        while (preferences.busy) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      await tester.pumpAndSettle();
      expect(preferences.status, ReadingThemePreferenceStatus.ready);
      expect(find.byKey(const ValueKey('retry-reading-theme')), findsNothing);
      expect(modes, [MessagePrivacyMode.strict]);
    },
  );

  testWidgets(
    'write failure keeps consent and document, retry serializes saves',
    (tester) async {
      final preferences = await create(tester);
      await pumpReader(tester, preferences);
      final privacy = find.byKey(const ValueKey('message-privacy'));
      await tester.ensureVisible(privacy);
      await tester.tap(privacy);
      await tester.pumpAndSettle();
      final allow = find.byKey(const ValueKey('toggle-message-images'));
      await tester.ensureVisible(allow);
      await tester.tap(allow);
      await tester.pumpAndSettle();
      storage.errors['write'] = StateError('/private/preferences/secret');
      await choose(tester, MessageReadingTheme.letter);
      expect(
        find.text('Could not save appearance. This choice is temporary.'),
        findsOneWidget,
      );
      expect(find.textContaining('/private'), findsNothing);
      final controller = platform.controllers.last;
      expect(controller.document, contains('img-src data: https: http:;'));
      storage.errors.remove('write');
      storage.gates['write'] = Completer<void>();
      final retry = find.byKey(const ValueKey('retry-reading-theme'));
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(preferences.status, ReadingThemePreferenceStatus.saving);
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('message-reading-theme')),
            )
            .onPressed,
        isNull,
      );
      storage.gates['write']!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Appearance saved for this profile.'), findsOneWidget);
      expect(platform.controllers.last, same(controller));
      expect(modes, [MessagePrivacyMode.strict, MessagePrivacyMode.loadOnce]);
      expect(storage.writes, hasLength(2));
    },
  );

  testWidgets(
    'obsolete and repeated picker callbacks do not write or pop the reader',
    (tester) async {
      final preferences = await create(tester);
      await pumpReader(tester, preferences);
      await tester.tap(find.byKey(const ValueKey('message-reading-theme')));
      await tester.pumpAndSettle();
      final callback = tester
          .widget<CupertinoActionSheetAction>(
            find.byKey(const ValueKey('reading-theme-letter')),
          )
          .onPressed;
      await pumpReader(tester, preferences, messageId: 'new');
      callback();
      callback();
      await tester.pumpAndSettle();
      expect(find.byType(MessageDetailPage), findsOneWidget);
      expect(storage.writes, isEmpty);
      expect(preferences.theme, MessageReadingTheme.card);
      callback();
      await tester.pumpAndSettle();
      expect(find.byType(MessageDetailPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('replacing profile preferences ignores an already open picker', (
    tester,
  ) async {
    final preferences = await create(tester);
    await pumpReader(tester, preferences);
    await tester.tap(find.byKey(const ValueKey('message-reading-theme')));
    await tester.pumpAndSettle();
    final replacement = await create(tester);
    await pumpReader(tester, replacement);
    await tester.tap(find.byKey(const ValueKey('reading-theme-letter')));
    await tester.pumpAndSettle();
    expect(storage.writes, isEmpty);
    await preferences.select(MessageReadingTheme.console);
    await tester.pumpAndSettle();
    expect(
      tester.widget<MessageHeader>(find.byType(MessageHeader)).readingTheme,
      MessageReadingTheme.card,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('disposing a reader during a save preserves the app preference', (
    tester,
  ) async {
    final preferences = await create(tester);
    await pumpReader(tester, preferences);
    storage.gates['write'] = Completer<void>();
    await choose(tester, MessageReadingTheme.imessage);
    await tester.pumpWidget(const SizedBox.shrink());
    storage.gates['write']!.complete();
    await tester.pumpAndSettle();
    await pumpReader(tester, preferences);
    expect(preferences.status, ReadingThemePreferenceStatus.saved);
    expect(
      tester.widget<MessageHeader>(find.byType(MessageHeader)).readingTheme,
      MessageReadingTheme.imessage,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Chinese error feedback and retry remain reachable at 320pt and 3.2x dark text',
    (tester) async {
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final preferences = await create(tester);
      storage.errors['write'] = StateError('private');
      await pumpReader(tester, preferences, largeChinese: true);
      await choose(tester, MessageReadingTheme.console);
      final retry = find.byKey(const ValueKey('retry-reading-theme'));
      await tester.scrollUntilVisible(
        retry,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(retry.hitTestable(), findsOneWidget);
      expect(tester.getSize(retry).height, greaterThanOrEqualTo(44));
      expect(tester.getRect(retry).right, lessThanOrEqualTo(320));
      final semantics = tester.ensureSemantics();
      expect(find.bySemanticsLabel('无法保存阅读样式。当前选择仅用于本次阅读。'), findsOneWidget);
      storage.errors.remove('write');
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(preferences.status, ReadingThemePreferenceStatus.saved);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );
}
