import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/reader_language_preferences.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/service_settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 只覆盖设置页用到的那几个方法。
class _ServiceActions extends ProfileMailActions {
  _ServiceActions({this.failSave = false})
    : super(
        channel: const MethodChannel('pebble/test-service-settings'),
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async =>
            throw StateError('unused'),
      );

  final bool failSave;
  ServiceConfiguration? saved;
  var saveCalls = 0;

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
  }) async => const IntelligenceSettings(ai: null, translate: null);

  @override
  Future<void> saveIntelligenceSettings({
    required String directory,
    required bool ai,
    required ServiceConfiguration config,
    required bool Function() isCurrent,
  }) async {
    saveCalls++;
    if (failSave) {
      throw 'Service settings could not be saved. Check the configuration and retry.';
    }
    saved = config;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<_ServiceActions> pumpSettings(
    WidgetTester tester, {
    required bool ai,
    bool failSave = false,
  }) async {
    final actions = _ServiceActions(failSave: failSave);
    addTearDown(actions.dispose);
    // 整页内容很长；把视口调高，免得靠下的分组留在视口外没被构建。
    tester.view.physicalSize = const Size(1200, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      CupertinoApp(home: ServiceSettingsPage(actions: actions, ai: ai)),
    );
    await tester.pumpAndSettle();
    return actions;
  }

  testWidgets('AI settings pick the summary language and save it at once', (
    tester,
  ) async {
    await pumpSettings(tester, ai: true);

    // 摘要多一个「原文」。
    expect(find.byKey(const ValueKey('service-language-auto')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('service-language-ja')));
    await tester.pumpAndSettle();

    expect(
      await SharedPreferencesAsync().getString(readerSummaryLanguageKey),
      'ja',
    );
    expect(find.text('Language saved.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('translation settings offer no "Original" language', (
    tester,
  ) async {
    await pumpSettings(tester, ai: false);

    expect(
      find.byKey(const ValueKey('service-language-auto')),
      findsNothing,
    );
    await tester.tap(find.byKey(const ValueKey('service-language-en')));
    await tester.pumpAndSettle();

    expect(
      await SharedPreferencesAsync().getString(readerTranslateLanguageKey),
      'en',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a saved language comes back selected', (tester) async {
    await SharedPreferencesAsync().setString(
      readerSummaryLanguageKey,
      readerOriginalLanguageCode,
    );
    await pumpSettings(tester, ai: true);
    // 选中的胶囊带对勾。
    final original = find.byKey(const ValueKey('service-language-auto'));
    expect(original, findsOneWidget);
    expect(
      find.descendant(of: original, matching: find.byIcon(CupertinoIcons.checkmark)),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('saving reports the result in the bar without scrolling', (
    tester,
  ) async {
    final actions = await pumpSettings(tester, ai: true);

    final save = find.byKey(const ValueKey('service-save'));
    expect(save, findsOneWidget);
    expect(find.text('Save settings'), findsOneWidget);
    await tester.tap(save);
    await tester.pumpAndSettle();

    expect(actions.saveCalls, 1);
    expect(actions.saved?.provider, 'openai_compatible');
    // 成功提示与「已保存」都在底栏，不用滚动就能看到。
    expect(find.text('Settings saved with encryption.'), findsOneWidget);
    expect(find.text('Saved'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed save says why and stays retryable', (tester) async {
    final actions = await pumpSettings(tester, ai: true, failSave: true);

    await tester.tap(find.byKey(const ValueKey('service-save')));
    await tester.pumpAndSettle();

    expect(actions.saveCalls, 1);
    expect(
      find.text(
        'Could not save: Service settings could not be saved. Check the configuration and retry.',
      ),
      findsOneWidget,
    );
    // 按钮回到可点状态，可以直接重试。
    expect(find.text('Save settings'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unsaved edits are marked on the save button', (tester) async {
    await pumpSettings(tester, ai: true);

    // 第一个输入框是「服务地址」。
    await tester.enterText(
      find.byType(CupertinoTextField).first,
      'https://api.example.com/v1',
    );
    await tester.pumpAndSettle();
    expect(find.text('Unsaved'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
