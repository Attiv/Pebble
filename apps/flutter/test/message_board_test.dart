import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';

import 'support/reader_fixture.dart';

void main() {
  testWidgets('reader can add a scoped message to a local board column', (
    tester,
  ) async {
    final calls = <BoardColumn>[];
    var authorized = false;
    await tester.pumpWidget(
      CupertinoApp(
        home: MessageDetailPage(
          accountId: 'work',
          folderId: 'archive',
          messageId: 'message',
          loadMessageDetail: ({
            required accountId,
            folderId,
            required messageId,
            required privacyMode,
          }) async => readerDetail(folderId: folderId),
          updateBoardCard: ({required column}) async => calls.add(column),
          editingAuthorized: () => authorized,
          authorizeEditing: () async {
            authorized = true;
            return true;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('message-add-to-board')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reader-board-waiting')));
    await tester.pumpAndSettle();
    expect(find.text('Allow board changes?'), findsOneWidget);
    await tester.tap(find.text('Allow changes'));
    await tester.pumpAndSettle();

    expect(calls, [BoardColumn.waiting]);
    expect(find.text('Board updated.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('cancelling reader board placement does not write', (
    tester,
  ) async {
    var writes = 0;
    await tester.pumpWidget(
      CupertinoApp(
        home: MessageDetailPage(
          accountId: 'work',
          folderId: 'archive',
          messageId: 'message',
          loadMessageDetail: ({
            required accountId,
            folderId,
            required messageId,
            required privacyMode,
          }) async => readerDetail(folderId: folderId),
          updateBoardCard: ({required column}) async => writes++,
          editingAuthorized: () => true,
          authorizeEditing: () async => true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('message-add-to-board')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(writes, 0);
  });
}
