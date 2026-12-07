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
    'board columns ignore obsolete replies and keep scoped reader context',
    (tester) async {
      tester.view.physicalSize = const Size(390, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final todo = Completer<MessagePage>();
      final loads = <(String?, BoardColumn, int)>[];
      final opens = <(String, String?, String)>[];
      var waitingCalls = 0;
      await tester.pumpWidget(
        PebbleApp(
          locale: const Locale('en'),
          loadAccounts: fixture.accounts,
          loadFolders: fixture.folders,
          loadMessages: fixture.messages,
          loadBoard:
              ({required accountId, required column, required offset}) async {
                loads.add((accountId, column, offset));
                if (column == BoardColumn.todo) return todo.future;
                if (++waitingCalls == 1) throw StateError('/private/board.db');
                return starPage;
              },
          loadMessageDetail:
              ({
                required accountId,
                folderId,
                required messageId,
                required privacyMode,
              }) async {
                opens.add((accountId, folderId, messageId));
                return readerDetail(
                  id: messageId,
                  accountId: accountId,
                  folderId: folderId,
                );
              },
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('account-work')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Board'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('board-column-waiting')));
      await tester.pumpAndSettle();
      todo.complete(starPage);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('board-card-archived')), findsNothing);
      expect(find.textContaining('board.db'), findsNothing);
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(loads, [
        ('work', BoardColumn.todo, 0),
        ('work', BoardColumn.waiting, 0),
        ('work', BoardColumn.waiting, 0),
      ]);
      await tester.tap(find.byKey(const ValueKey('board-card-archived')));
      await tester.pumpAndSettle();
      expect(find.byType(MessageDetailPage), findsOneWidget);
      expect(opens, [('work', 'archive', 'archived')]);
    },
  );
}
