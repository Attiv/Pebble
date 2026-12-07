import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';

import '../test/support/reader_fixture.dart';
import '../test/starred_test.dart' show star, starPage;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'native account stars retain archived reader context and list scope',
    (tester) async {
      final pages = <(String?, int)>[];
      final details = <(String, String?, String)>[];
      await tester.pumpWidget(
        PebbleApp(
          locale: const Locale('en'),
          loadAccounts: () async => [readerAccount],
          loadFolders: (accountId) async => [
            FolderSummary(id: 'archive', accountId: accountId, name: 'Archive'),
          ],
          loadMessages: ({accountId, folderId, required offset}) async =>
              const MessagePage(messages: [], hasMore: false),
          loadStarredMessages: ({required accountId, required offset}) async {
            pages.add((accountId, offset));
            return starPage;
          },
          loadMessageDetail:
              ({
                required accountId,
                folderId,
                required messageId,
                required privacyMode,
              }) async {
                details.add((accountId, folderId, messageId));
                return readerDetail(
                  id: messageId,
                  accountId: accountId,
                  folderId: folderId,
                  bodyHtml: '<p>Local synthetic archived star</p>',
                );
              },
        ),
      );
      await tester.pumpAndSettle();
      expect(pages, isEmpty);
      await tester.tap(find.byKey(const ValueKey('account-work')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('choose-folder')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('view-starred')));
      await tester.pumpAndSettle();
      expect(pages, [('work', 0)]);
      await tester.ensureVisible(find.byKey(ValueKey('message-${star.id}')));
      await tester.tap(find.byKey(ValueKey('message-${star.id}')));
      await tester.pumpAndSettle();
      expect(details, [('work', 'archive', 'archived')]);
      expect(find.byType(MessageDetailPage), findsOneWidget);
      await tester.tap(find.byType(CupertinoNavigationBarBackButton));
      await tester.pumpAndSettle();
      expect(find.text('Mail view: Starred'), findsOneWidget);
      expect(find.text('Archived star'), findsOneWidget);
      await tester.tap(find.text('Refresh'));
      await tester.pumpAndSettle();
      expect(pages, [('work', 0), ('work', 0)]);
      expect(details.length, 1);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );
}
