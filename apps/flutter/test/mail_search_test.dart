import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';

import 'mailbox_test.dart' as fixture;
import 'starred_test.dart' show starPage;
import 'support/reader_fixture.dart';

void main() {
  testWidgets(
    'search ignores prior scopes and opens the indexed mail in its folder',
    (tester) async {
      tester.view.physicalSize = const Size(390, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final pending = Completer<MessagePage>();
      final searches = <(String?, String)>[];
      final readers = <(String, String?, String)>[];
      await tester.pumpWidget(
        PebbleApp(
          locale: const Locale('en'),
          loadAccounts: fixture.accounts,
          loadFolders: fixture.folders,
          loadMessages: fixture.messages,
          searchMessages: ({required accountId, required query}) {
            searches.add((accountId, query));
            return accountId == null ? pending.future : Future.value(starPage);
          },
          loadMessageDetail:
              ({
                required accountId,
                folderId,
                required messageId,
                required privacyMode,
              }) async {
                readers.add((accountId, folderId, messageId));
                return readerDetail(
                  id: messageId,
                  accountId: accountId,
                  folderId: folderId,
                );
              },
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Search'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('mail-search-query')),
        ' budget ',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('mail-search-submit')));
      await tester.pumpAndSettle();
      expect(searches, [(null, 'budget')]);
      await tester.tap(find.byKey(const ValueKey('mail-search-scope')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('search-account-work')));
      await tester.pumpAndSettle();
      pending.complete(starPage);
      await tester.pumpAndSettle();
      final hit = find.byKey(const ValueKey('search-message-archived'));
      expect(hit, findsNothing);
      await tester.tap(find.byKey(const ValueKey('mail-search-submit')));
      await tester.pumpAndSettle();
      expect(searches.last, ('work', 'budget'));
      await tester.ensureVisible(hit);
      await tester.tap(hit);
      await tester.pumpAndSettle();
      expect(find.byType(MessageDetailPage), findsOneWidget);
      expect(readers, [('work', 'archive', 'archived')]);
    },
  );
}
