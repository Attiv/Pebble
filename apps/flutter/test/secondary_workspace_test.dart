import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/pebble_secondary.dart';
import 'package:pebble/rust_api.dart';

void main() {
  const reconnect = AccountSummary(
    id: 'reconnect',
    email: 'reconnect@example.invalid',
    displayName: 'Reconnect',
    provider: 'imap',
    needsReconnectAfterRestore: true,
  );
  const sync = AccountSummary(
    id: 'sync',
    email: 'sync@example.invalid',
    displayName: 'Ready',
    provider: 'imap',
    needsFirstSyncAfterRestore: true,
  );
  const normal = AccountSummary(
    id: 'normal',
    email: 'working@example.invalid',
    displayName: 'Working',
    provider: 'imap',
  );
  const empty = MessagePage(messages: [], hasMore: false);
  const letter = MessagePreview(
    id: 'demo',
    accountId: 'sync',
    subject: 'A cached letter',
    snippet: 'Synthetic content',
    fromAddress: 'demo@example.invalid',
    fromName: 'Demo',
    dateSeconds: 1700000000,
    isRead: true,
    isStarred: false,
    hasAttachments: false,
  );
  Future<void> inbox(
    WidgetTester tester,
    List<AccountSummary> accounts,
    String? selected,
    VoidCallback onSync, {
    bool cached = false,
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        key: UniqueKey(),
        home: MailboxPage(
          accounts: AsyncSnapshot.withData(ConnectionState.done, accounts),
          selectedAccountId: selected,
          selectedFolderId: null,
          view: MailboxView.folders,
          onSelectAccount: (_) {},
          onSelectFolder: (_) {},
          onSelectView: (_) {},
          onReload: () {},
          loadFolders: (_) async => [],
          loadMessages: ({accountId, folderId, required offset}) async => cached
              ? const MessagePage(messages: [letter], hasMore: false)
              : empty,
          loadStarredMessages: ({required accountId, required offset}) async =>
              empty,
          loadSnoozedMessages: ({required accountId, required offset}) async =>
              empty,
          onOpenMessage: (_) {},
          locale: const Locale('en'),
          onSync: onSync,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'restored empty inbox offers sync only for a connected selected mailbox',
    (tester) async {
      var calls = 0;
      await inbox(tester, [sync], 'sync', () => calls++);
      final download = find.text('Download server mail');
      expect(download, findsOneWidget);
      await tester.ensureVisible(download);
      await tester.tap(download);
      await tester.pump();
      expect(calls, 1);
      await inbox(tester, [reconnect], 'reconnect', () => calls++);
      expect(
        find.textContaining('Reconnect the original mailbox'),
        findsOneWidget,
      );
      expect(download, findsNothing);
      await inbox(tester, [sync, reconnect], null, () => calls++);
      expect(
        find.textContaining('For accounts without credentials'),
        findsOneWidget,
      );
      expect(download, findsNothing);
      await inbox(tester, [sync], 'sync', () => calls++, cached: true);
      expect(find.text('A cached letter'), findsOneWidget);
      expect(download, findsNothing);
      await inbox(tester, [normal], 'normal', () => calls++);
      expect(
        find.text('Sync this mailbox to download messages.'),
        findsOneWidget,
      );
      expect(download, findsNothing);
    },
  );
  testWidgets(
    'a wide workspace constrains content and keeps the navigation full width',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 850);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        CupertinoApp(
          home: PebbleWorkspacePage(
            area: PebbleArea.device,
            navigationBar: const CupertinoNavigationBar(middle: Text('Tools')),
            child: ListView(
              key: const ValueKey('work-content'),
              children: const [
                PebbleRouteIntro('本机工具', 'Local tools'),
                PebbleSectionCard(
                  title: 'Example',
                  children: [Text('Example content')],
                ),
              ],
            ),
          ),
        ),
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('work-content'))).width,
        840,
      );
      expect(tester.getSize(find.byType(CupertinoNavigationBar)).width, 1400);
      expect(tester.takeException(), isNull);
    },
  );
}
