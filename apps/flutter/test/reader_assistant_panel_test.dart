import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/assistant_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/reader_language_preferences.dart';
import 'package:pebble/rust_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/reader_fixture.dart';

/// 只覆盖内联面板用到的那几个方法。
class _AssistantActions extends ProfileMailActions {
  _AssistantActions()
    : super(
        channel: const MethodChannel('pebble/test-reader-assistant'),
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async =>
            throw StateError('unused'),
      );

  var summarizeCalls = 0;
  var translateCalls = 0;
  String? lastTargetLang;

  @override
  bool get authorized => true;

  @override
  Future<bool> authorize({
    String? expectedDirectory,
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) async => true;

  @override
  Future<IntelligenceSettings> intelligenceSettings({
    required String directory,
    required bool Function() isCurrent,
  }) async => const IntelligenceSettings(
    ai: ServiceConfiguration(
      provider: 'openai',
      config: '{"endpoint":"https://example.invalid"}',
      enabled: true,
    ),
    translate: ServiceConfiguration(
      provider: 'deepl',
      config: '{"endpoint":"https://example.invalid"}',
      enabled: true,
    ),
  );

  @override
  Future<AssistantResult> readerIntelligence({
    required String directory,
    required String accountId,
    String? folderId,
    required String messageId,
    required bool summarize,
    required String targetLang,
    required bool Function() isCurrent,
  }) async {
    if (summarize) {
      summarizeCalls++;
    } else {
      translateCalls++;
    }
    lastTargetLang = targetLang;
    return AssistantResult(
      text: summarize ? 'Inline summary text' : 'Inline translation text',
      engine: 'ai',
      segments: summarize
          ? const []
          : const [BilingualText(source: 'Hello', target: '你好')],
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<_AssistantActions> pumpReader(WidgetTester tester) async {
    final actions = _AssistantActions();
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(
        home: MessageDetailPage(
          accountId: 'work',
          folderId: 'archive',
          messageId: 'message',
          profileDirectory: '/fixture/work',
          actions: actions,
          loadMessageDetail: ({
            required accountId,
            folderId,
            required messageId,
            required privacyMode,
          }) async => readerDetail(folderId: 'archive'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return actions;
  }

  testWidgets('summary opens an inline panel instead of a separate page', (
    tester,
  ) async {
    final actions = await pumpReader(tester);
    await tester.tap(find.byKey(const ValueKey('reader-assistant-summarize')));
    await tester.pumpAndSettle();

    // 面板出现在邮件详情里，没有跳到独立页面。
    expect(find.byKey(const ValueKey('reader-assistant-close')), findsOneWidget);
    expect(find.byType(AssistantPage), findsNothing);

    // 点一下直接执行，不再弹任何确认。
    expect(find.text('Send text to the selected service?'), findsNothing);
    expect(find.byType(CupertinoAlertDialog), findsNothing);

    expect(actions.summarizeCalls, 1);
    expect(find.text('Inline summary text'), findsOneWidget);
    // 原文仍在页面上。
    expect(find.byType(MessageDetailPage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('translation uses the language from settings and toggles bilingual', (
    tester,
  ) async {
    await SharedPreferencesAsync().setString(readerTranslateLanguageKey, 'ja');
    final actions = await pumpReader(tester);
    await tester.tap(find.byKey(const ValueKey('reader-assistant-translate')));
    await tester.pumpAndSettle();

    expect(actions.translateCalls, 1);
    // 语言来自设置；阅读时不再临时选。
    expect(actions.lastTargetLang, 'ja');
    expect(find.byKey(const ValueKey('reader-assistant-lang-ja')), findsNothing);
    expect(find.text('Japanese'), findsOneWidget);
    // 双语对照默认开着。
    expect(find.text('你好'), findsOneWidget);
    expect(find.text('Hello'), findsOneWidget);

    final bilingual = find.byKey(const ValueKey('reader-assistant-bilingual'));
    await tester.ensureVisible(bilingual);
    await tester.pumpAndSettle();
    await tester.tap(bilingual);
    await tester.pumpAndSettle();
    // 关掉双语后只剩整段译文。
    expect(find.text('Hello'), findsNothing);
    expect(find.text('Inline translation text'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('without a setting the language is the opposite of the interface', (
    tester,
  ) async {
    final actions = await pumpReader(tester);
    await tester.tap(find.byKey(const ValueKey('reader-assistant-translate')));
    await tester.pumpAndSettle();
    // 英文界面默认译成中文。
    expect(actions.lastTargetLang, 'zh');
    expect(find.text('Chinese'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('summary uses the language from settings, with no inline picker', (
    tester,
  ) async {
    await SharedPreferencesAsync().setString(readerSummaryLanguageKey, 'ja');
    final actions = await pumpReader(tester);
    await tester.tap(find.byKey(const ValueKey('reader-assistant-summarize')));
    await tester.pumpAndSettle();

    expect(actions.summarizeCalls, 1);
    expect(actions.lastTargetLang, 'ja');
    expect(
      find.byKey(const ValueKey('reader-assistant-language')),
      findsOneWidget,
    );
    expect(find.text('Japanese'), findsOneWidget);
    // 面板里没有语言选项了。
    expect(find.byKey(const ValueKey('reader-assistant-lang-ja')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('summary can stay in the language of the email', (tester) async {
    await SharedPreferencesAsync().setString(
      readerSummaryLanguageKey,
      readerOriginalLanguageCode,
    );
    final actions = await pumpReader(tester);
    await tester.tap(find.byKey(const ValueKey('reader-assistant-summarize')));
    await tester.pumpAndSettle();

    expect(actions.summarizeCalls, 1);
    expect(actions.lastTargetLang, 'auto');
    expect(find.text('Original'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a stale language in settings falls back to the default', (
    tester,
  ) async {
    await SharedPreferencesAsync().setString(readerSummaryLanguageKey, 'xx');
    final actions = await pumpReader(tester);
    await tester.tap(find.byKey(const ValueKey('reader-assistant-summarize')));
    await tester.pumpAndSettle();

    expect(actions.lastTargetLang, 'zh');
    expect(tester.takeException(), isNull);
  });

  testWidgets('closing the panel removes it and keeps the message', (
    tester,
  ) async {
    await pumpReader(tester);
    await tester.tap(find.byKey(const ValueKey('reader-assistant-summarize')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('reader-assistant-close')), findsOneWidget);
    final close = find.byKey(const ValueKey('reader-assistant-close'));
    await tester.ensureVisible(close);
    await tester.pumpAndSettle();
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('reader-assistant-close')), findsNothing);
    expect(find.byType(MessageDetailPage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
