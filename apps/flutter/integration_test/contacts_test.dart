import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/rust_api.dart';

import '../test/support/reader_fixture.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'native contacts navigation, search, favorites and read-only detail',
    (tester) async {
      final requests = <(String?, bool, int)>[];
      await tester.pumpWidget(
        PebbleApp(
          locale: const Locale('en'),
          loadAccounts: () async => [],
          loadContacts:
              ({query, required favoriteOnly, required offset}) async {
                requests.add((query, favoriteOnly, offset));
                return const SavedContactPage(
                  contacts: [readerContact],
                  hasMore: false,
                );
              },
        ),
      );
      await tester.pumpAndSettle();
      expect(requests, isEmpty);
      await tester.tap(find.text('Contacts').last);
      await tester.pumpAndSettle();
      expect(find.text('team@example.invalid'), findsOneWidget);
      await tester.enterText(find.byType(CupertinoSearchTextField), 'team');
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const ValueKey('favorite-contacts')));
      await tester.pumpAndSettle();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('contact-team')));
      await tester.pumpAndSettle();
      expect(find.text('Literal <script>notes</script>'), findsOneWidget);
      expect(find.text('other@example.invalid'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Board').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Contacts').last);
      await tester.pumpAndSettle();
      expect(requests, [
        (null, false, 0),
        ('team', false, 0),
        ('team', true, 0),
      ]);
      expect(
        tester
            .widget<CupertinoSearchTextField>(
              find.byType(CupertinoSearchTextField),
            )
            .controller!
            .text,
        'team',
      );
      await tester.tap(find.byKey(const ValueKey('contact-team')));
      await tester.pumpAndSettle();
      var replacementLoads = 0;
      await tester.pumpWidget(
        PebbleApp(
          locale: const Locale('en'),
          loadAccounts: () async => [],
          loadContacts:
              ({query, required favoriteOnly, required offset}) async {
                replacementLoads++;
                return const SavedContactPage(contacts: [], hasMore: false);
              },
        ),
      );
      await tester.pumpAndSettle();
      expect(replacementLoads, 1);
      expect(
        find.text('The contact list has changed. Close and select again.'),
        findsOneWidget,
      );
      expect(find.text('Literal <script>notes</script>'), findsNothing);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.text('No matching contacts'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
