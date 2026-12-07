import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/rust_api.dart';

import 'account_proxy_test.dart'
    show ProxyActions, customProxy, showProxyAccount, tapProxyKey;

AccountSummary _account(String provider) => AccountSummary(
  id: 'work',
  email: 'work@example.invalid',
  displayName: 'Work',
  provider: provider,
);

void main() {
  testWidgets(
    'Gmail and Outlook proxy settings require consent and preserve dirty names',
    (tester) async {
      for (final provider in ['gmail', 'outlook']) {
        final actions = ProxyActions();
        addTearDown(actions.dispose);
        await showProxyAccount(tester, actions, account: _account(provider));
        await tester.enterText(
          find.byKey(const ValueKey('account-label')),
          'Unsaved',
        );
        await tapProxyKey(tester, 'edit-account-proxy');
        expect(actions.reads, isEmpty);
        await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Cancel'));
        await tester.pumpAndSettle();
        expect(actions.opens, 0);
        await tapProxyKey(tester, 'edit-account-proxy');
        await tester.tap(
          find.widgetWithText(CupertinoDialogAction, 'Allow changes'),
        );
        await tester.pumpAndSettle();
        expect(actions.reads, [('/fixture/work', 'work')]);
        await customProxy(tester);
        await tapProxyKey(tester, 'save-account-proxy');
        expect(actions.writes, [
          (
            '/fixture/work',
            'work',
            AccountProxyPolicy.custom,
            '127.0.0.1',
            1080,
          ),
        ]);
        expect(actions.calls, isEmpty);
        expect(find.text('Unsaved'), findsOneWidget);
        await tapProxyKey(tester, 'cancel-account-names');
        await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Discard'));
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets(
    'OAuth proxy failures retain input, redact errors and require dirty discard',
    (tester) async {
      final actions = ProxyActions()
        ..enabled = true
        ..writeFails = true;
      addTearDown(actions.dispose);
      await showProxyAccount(tester, actions, account: _account('outlook'));
      await tapProxyKey(tester, 'edit-account-proxy');
      await customProxy(tester, host: 'proxy.example.invalid', port: '1082');
      await tapProxyKey(tester, 'save-account-proxy');
      expect(
        find.textContaining('Could not save proxy settings.'),
        findsOneWidget,
      );
      expect(find.textContaining('SECRET'), findsNothing);
      expect(find.text('proxy.example.invalid'), findsOneWidget);
      await tapProxyKey(tester, 'cancel-account-proxy');
      expect(find.text('Discard proxy changes?'), findsOneWidget);
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Discard'));
      await tester.pumpAndSettle();
      actions.writeFails = false;
      await tapProxyKey(tester, 'edit-account-proxy');
      await tapProxyKey(tester, 'account-proxy-disabled');
      await tapProxyKey(tester, 'save-account-proxy');
      expect(actions.writes.last, (
        '/fixture/work',
        'work',
        AccountProxyPolicy.disabled,
        null,
        null,
      ));
      expect(actions.calls, isEmpty);
    },
  );

  testWidgets(
    'OAuth proxy controls support Chinese dark narrow large-text layout',
    (tester) async {
      tester.view.physicalSize = const Size(320, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final actions = ProxyActions()..enabled = true;
      addTearDown(actions.dispose);
      await showProxyAccount(
        tester,
        actions,
        account: _account('gmail'),
        scale: 3.2,
        locale: const Locale('zh'),
        brightness: Brightness.dark,
      );
      await tapProxyKey(tester, 'edit-account-proxy');
      await customProxy(tester);
      await tester.ensureVisible(
        find.byKey(const ValueKey('save-account-proxy')),
      );
      await tester.pumpAndSettle();
      expect(find.text('保存代理'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
