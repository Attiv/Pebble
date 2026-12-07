import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/account_names_page.dart';

import '../test/account_names_test.dart' show NameActions, account;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'native connection check requires consent, redacts failures, and preserves unsaved names',
    (tester) async {
      final actions = NameActions()..connectionFails = true;
      await tester.pumpWidget(
        CupertinoApp(
          home: AccountNamesPage(
            actions: actions,
            loadDirectory: () async => '/fixture/work',
            loadAccounts: () async => [account],
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('account-names-work')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('account-label')),
        'Unsaved',
      );
      Future<void> check() async {
        final button = find.byKey(const ValueKey('test-account-connection'));
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      await check();
      expect(actions.connectionCalls, isEmpty);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(actions.opens, 0);
      await check();
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Could not connect.'), findsOneWidget);
      expect(find.textContaining('SECRET'), findsNothing);
      actions.connectionFails = false;
      await check();
      expect(find.text('Incoming connection successful.'), findsOneWidget);
      expect(actions.connectionCalls, [
        ('/fixture/work', 'work'),
        ('/fixture/work', 'work'),
      ]);
      expect(actions.calls, isEmpty);
      expect(find.text('Unsaved'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'native account form preserves cancellation and saves only after confirmation',
    (tester) async {
      final actions = NameActions();
      await tester.pumpWidget(
        CupertinoApp(
          home: AccountNamesPage(
            actions: actions,
            loadDirectory: () async => '/fixture/work',
            loadAccounts: () async => [actions.saved ?? account],
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('account-names-work')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('account-sender-name')),
        'Fixture Sender',
      );
      await tester.pump();
      await tester.ensureVisible(
        find.byKey(const ValueKey('save-account-names')),
      );
      await tester.tap(find.byKey(const ValueKey('save-account-names')));
      await tester.pumpAndSettle();
      expect(actions.calls, isEmpty);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(find.text('Fixture Sender'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('save-account-names')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(actions.calls, [
        ('/fixture/work', 'work', 'Fixture Sender', 'Work'),
      ]);
      expect(find.byKey(const ValueKey('account-sender-name')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
