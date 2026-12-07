import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/account_proxy_editor.dart';
import 'package:pebble/rust_api.dart';

import '../test/account_proxy_test.dart'
    show ProxyActions, showProxyAccount, tapProxyKey, customProxy;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'native proxy form scopes consent, preserves unsaved names and clears obsolete connection results',
    (tester) async {
      final actions = ProxyActions();
      await showProxyAccount(tester, actions);
      await tester.enterText(
        find.byKey(const ValueKey('account-label')),
        'Unsaved',
      );
      await tapProxyKey(tester, 'edit-account-proxy');
      expect(actions.reads, isEmpty);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      await tapProxyKey(tester, 'edit-account-proxy');
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(actions.reads, [('/fixture/work', 'work')]);
      await customProxy(tester);
      await tapProxyKey(tester, 'cancel-account-proxy');
      await tester.tap(find.text('Keep editing'));
      await tester.pumpAndSettle();
      await tapProxyKey(tester, 'save-account-proxy');
      expect(actions.writes.single, (
        '/fixture/work',
        'work',
        AccountProxyPolicy.custom,
        '127.0.0.1',
        1080,
      ));
      expect(find.byType(AccountProxyEditor), findsNothing);
      expect(find.text('Unsaved'), findsOneWidget);
      expect(actions.calls, isEmpty);
      await tapProxyKey(tester, 'test-account-connection');
      expect(find.text('Incoming connection successful.'), findsOneWidget);
      await tapProxyKey(tester, 'edit-account-proxy');
      await tapProxyKey(tester, 'account-proxy-disabled');
      await tapProxyKey(tester, 'save-account-proxy');
      expect(find.text('Incoming connection successful.'), findsNothing);
      expect(actions.writes.last.$3, AccountProxyPolicy.disabled);
      expect(actions.calls, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
}
