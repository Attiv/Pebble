import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_editing_settings.dart';

import 'mail_editing_settings_test.dart' show FakeEditingActions;

class _Actions extends FakeEditingActions {
  int tests = 0;
  bool? chinese;
  Completer<bool>? pending;

  @override
  Future<bool> showTestNotification({required bool chinese}) async {
    tests++;
    this.chinese = chinese;
    if (this.fail) throw StateError('PRIVATE_NATIVE_DIAGNOSTICS');
    return await (pending?.future ?? Future.value(true));
  }
}

Widget _app(_Actions actions, {bool chinese = false, double scale = 1}) =>
    CupertinoApp(
      locale: Locale(chinese ? 'zh' : 'en'),
      localizationsDelegates: GlobalCupertinoLocalizations.delegates,
      supportedLocales: const [Locale('en'), Locale('zh')],
      theme: const CupertinoThemeData(brightness: Brightness.dark),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: MailSettingsControls(actions: actions),
    );

void main() {
  final button = find.byKey(const ValueKey('test-mail-notification'));
  Future<void> show(
    WidgetTester tester,
    _Actions actions, {
    bool chinese = false,
    double scale = 1,
    double width = 390,
  }) async {
    tester.view.physicalSize = Size(width, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(actions.dispose);
    await tester.pumpWidget(_app(actions, chinese: chinese, scale: scale));
    await tester.pumpAndSettle();
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'test control requires authorization and opt-in, prevents duplicates and reports submission only',
    (tester) async {
      final actions = _Actions();
      await show(tester, actions);
      expect(tester.widget<CupertinoListTile>(button).onTap, isNull);
      actions.enabled = true;
      actions.notificationEnabled = true;
      actions.pending = Completer<bool>();
      actions.notifyListeners();
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pump();
      expect(actions.tests, 1);
      expect(actions.chinese, isFalse);
      expect(tester.widget<CupertinoListTile>(button).onTap, isNull);
      actions.pending!.complete(true);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Test notification submitted.'),
        findsOneWidget,
      );
      expect(find.textContaining('notifications are working'), findsNothing);
    },
  );

  for (final change in ['revoke', 'replace']) {
    testWidgets('$change invalidates a pending notification test result', (
      tester,
    ) async {
      final actions = _Actions()
        ..enabled = true
        ..notificationEnabled = true
        ..pending = Completer<bool>();
      await show(tester, actions);
      await tester.tap(button);
      await tester.pump();
      if (change == 'revoke') {
        actions.close();
      } else {
        final replacement = _Actions()
          ..enabled = true
          ..notificationEnabled = true;
        addTearDown(replacement.dispose);
        await tester.pumpWidget(_app(replacement));
      }
      actions.pending!.complete(true);
      await tester.pumpAndSettle();
      expect(find.textContaining('Test notification submitted.'), findsNothing);
      expect(find.textContaining('could not be requested'), findsNothing);
    });
  }

  testWidgets('test errors are redacted in narrow Chinese dark large text', (
    tester,
  ) async {
    final actions = _Actions()
      ..enabled = true
      ..notificationEnabled = true
      ..fail = true;
    await show(tester, actions, chinese: true, scale: 3.2, width: 320);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(actions.chinese, isTrue);
    expect(find.textContaining('未能请求测试通知'), findsOneWidget);
    expect(find.textContaining('PRIVATE_NATIVE_DIAGNOSTICS'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
