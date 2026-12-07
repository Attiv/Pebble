import 'test_lifecycle.dart';

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/login_items.dart';
import 'package:pebble/login_items_settings.dart';

class _Settings extends LoginItems {
  _Settings() : super(supported: true);

  @override
  bool get supportsSystemSettings => true;

  var status = LoginItemStatus.notRegistered;
  LoginItemStatus? writeResult;
  int reads = 0;
  int opens = 0;
  final writes = <bool>[];
  Completer<LoginItemStatus>? pendingRead;
  Completer<LoginItemStatus>? pendingWrite;

  @override
  Future<LoginItemStatus> read() async {
    reads++;
    return await (pendingRead?.future ?? Future.value(status));
  }

  @override
  Future<LoginItemStatus> setEnabled(bool enabled) async {
    writes.add(enabled);
    status =
        await (pendingWrite?.future ??
            Future.value(
              writeResult ??
                  (enabled
                      ? LoginItemStatus.enabled
                      : LoginItemStatus.notRegistered),
            ));
    return status;
  }

  @override
  Future<void> openSettings() async {
    opens++;
  }
}

Widget app(LoginItems settings, {bool chinese = false, double scale = 1}) =>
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
      home: CupertinoPageScaffold(
        child: SafeArea(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: LoginItemsSettings(settings: settings),
            ),
          ),
        ),
      ),
    );

void main() {
  final toggle = find.byKey(const ValueKey('toggle-login-item'));
  final refresh = find.byKey(const ValueKey('refresh-login-items'));

  Future<void> show(
    WidgetTester tester,
    _Settings settings, {
    bool chinese = false,
    double scale = 1,
    double width = 390,
  }) async {
    tester.view.physicalSize = Size(width, 1300);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(app(settings, chinese: chinese, scale: scale));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> enable(WidgetTester tester) async {
    await tap(tester, toggle);
    await tap(tester, find.widgetWithText(CupertinoDialogAction, 'Enable'));
  }

  testWidgets(
    'registration-only results retain the system-policy qualification',
    (tester) async {
      final settings = _Settings()..writeResult = LoginItemStatus.registered;
      await show(tester, settings);
      await enable(tester);
      expect(settings.writes, [true]);
      expect(tester.widget<CupertinoSwitch>(toggle).value, isTrue);
      expect(
        find.textContaining(
          'System or desktop-session settings may still disable it',
        ),
        findsOneWidget,
      );
      expect(
        find.text('Enabled. This client will start at login.'),
        findsNothing,
      );
      await tap(
        tester,
        find.byKey(const ValueKey('open-login-items-settings')),
      );
      expect(settings.opens, 1);
      await tap(tester, toggle);
      expect(settings.writes, [true, false]);
    },
  );

  testWidgets(
    'opening only reads status and enabling requires explicit scope confirmation',
    (tester) async {
      final settings = _Settings();
      await show(tester, settings);
      expect(settings.reads, 1);
      expect(settings.writes, isEmpty);
      await tap(tester, toggle);
      expect(find.textContaining('original client'), findsOneWidget);
      await tap(tester, find.widgetWithText(CupertinoDialogAction, 'Cancel'));
      expect(settings.writes, isEmpty);
      expect(tester.widget<CupertinoSwitch>(toggle).value, isFalse);
      await enable(tester);
      expect(settings.writes, [true]);
      expect(tester.widget<CupertinoSwitch>(toggle).value, isTrue);
      expect(
        find.text('Enabled. This client will start at login.'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'approval stays pending until a resumed status read, and disable cancels registration',
    (tester) async {
      final settings = _Settings()
        ..writeResult = LoginItemStatus.requiresApproval;
      await show(tester, settings);
      await enable(tester);
      expect(
        find.textContaining('Requested, but not enabled.'),
        findsOneWidget,
      );
      expect(
        find.text('Enabled. This client will start at login.'),
        findsNothing,
      );
      await tap(
        tester,
        find.byKey(const ValueKey('open-login-items-settings')),
      );
      expect(settings.opens, 1);
      settings.status = LoginItemStatus.enabled;
      tester.binding.setTestLifecycleState(AppLifecycleState.inactive);
      tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(
        find.text('Enabled. This client will start at login.'),
        findsOneWidget,
      );
      settings.writeResult = null;
      await tap(tester, toggle);
      expect(settings.writes, [true, false]);
      expect(tester.widget<CupertinoSwitch>(toggle).value, isFalse);
    },
  );

  testWidgets(
    'pending changes serialize and failed writes require an actual-state refresh',
    (tester) async {
      final settings = _Settings()..pendingWrite = Completer<LoginItemStatus>();
      await show(tester, settings);
      await enable(tester);
      expect(settings.writes, [true]);
      expect(tester.widget<CupertinoSwitch>(toggle).onChanged, isNull);
      expect(tester.widget<CupertinoButton>(refresh).onPressed, isNull);
      settings.status = LoginItemStatus.enabled;
      settings.pendingWrite!.completeError(
        StateError('PRIVATE_NATIVE_DETAILS'),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('PRIVATE_NATIVE_DETAILS'), findsNothing);
      expect(tester.widget<CupertinoSwitch>(toggle).onChanged, isNull);
      expect(
        find.textContaining('Refresh the actual system status'),
        findsOneWidget,
      );
      await tap(tester, refresh);
      expect(tester.widget<CupertinoSwitch>(toggle).value, isTrue);
      expect(tester.widget<CupertinoSwitch>(toggle).onChanged, isNotNull);
    },
  );

  testWidgets('an obsolete read cannot replace the new settings source', (
    tester,
  ) async {
    final old = _Settings()..pendingRead = Completer<LoginItemStatus>();
    await show(tester, old);
    final replacement = _Settings()..status = LoginItemStatus.enabled;
    await tester.pumpWidget(app(replacement));
    await tester.pumpAndSettle();
    old.pendingRead!.complete(LoginItemStatus.notRegistered);
    await tester.pumpAndSettle();
    expect(tester.widget<CupertinoSwitch>(toggle).value, isTrue);
    expect(old.writes, isEmpty);
    expect(replacement.writes, isEmpty);
  });

  testWidgets('source replacement invalidates an open enable confirmation', (
    tester,
  ) async {
    final old = _Settings();
    await show(tester, old);
    await tap(tester, toggle);
    final replacement = _Settings();
    await tester.pumpWidget(app(replacement));
    await tester.pumpAndSettle();
    await tap(tester, find.widgetWithText(CupertinoDialogAction, 'Enable'));
    expect(old.writes, isEmpty);
    expect(replacement.writes, isEmpty);
  });

  testWidgets(
    'a dispatched system change may finish after disposal without stale UI writes',
    (tester) async {
      final settings = _Settings()..pendingWrite = Completer<LoginItemStatus>();
      await show(tester, settings);
      await enable(tester);
      await tester.pumpWidget(const SizedBox());
      settings.pendingWrite!.complete(LoginItemStatus.enabled);
      await tester.pumpAndSettle();
      expect(settings.writes, [true]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unavailable status stays disabled in narrow Chinese dark large text',
    (tester) async {
      final settings = _Settings()..status = LoginItemStatus.unknown;
      await show(tester, settings, chinese: true, scale: 3.2, width: 320);
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<CupertinoSwitch>(toggle).onChanged, isNull);
      expect(find.textContaining('登录项状态未知'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
