import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/message_html_view.dart';
import 'package:pebble/rust_api.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../test/support/reader_fixture.dart';
import 'message_reader_test.dart' show revealMessageBody, waitFor;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'native move picker preserves the reader on cancel and returns after scoped success',
    (tester) async {
      final calls = <(String, String?, String, String)>[];
      await tester.pumpWidget(
        CupertinoApp(
          home: Builder(
            builder: (context) => CupertinoPageScaffold(
              child: Center(
                child: CupertinoButton(
                  key: const ValueKey('open-reader'),
                  onPressed: () => Navigator.push<void>(
                    context,
                    CupertinoPageRoute<void>(
                      builder: (_) => MessageDetailPage(
                        accountId: 'work',
                        folderId: 'archive',
                        messageId: 'message',
                        loadMessageDetail: ({
                          required accountId,
                          folderId,
                          required messageId,
                          required privacyMode,
                        }) async => readerDetail(folderId: folderId),
                        loadMoveFolders: (account) async => [
                          FolderSummary(
                            id: 'archive',
                            accountId: account,
                            name: 'Archive',
                          ),
                          FolderSummary(
                            id: 'projects',
                            accountId: account,
                            name: 'Projects',
                          ),
                          const FolderSummary(
                            id: 'foreign',
                            accountId: 'other',
                            name: 'Other account',
                          ),
                        ],
                        editingAuthorized: () => true,
                        moveMessage:
                            ({
                              required accountId,
                              folderId,
                              required messageId,
                              required targetFolderId,
                            }) async {
                              calls.add((
                                accountId,
                                folderId,
                                messageId,
                                targetFolderId,
                              ));
                              return const MailLifecycleUpdate(
                                queued: false,
                                unreadCount: 0,
                              );
                            },
                      ),
                    ),
                  ),
                  child: const Text('Open reader'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('open-reader')));
      await tester.pump(const Duration(milliseconds: 500));
      await revealMessageBody(tester);
      await waitFor(
        tester,
        () =>
            find.byType(WebViewWidget).evaluate().isNotEmpty &&
            find.byType(CupertinoActivityIndicator).evaluate().isEmpty,
      );
      final body = tester.state(find.byType(MessageHtmlView));
      final controller = WebViewController.fromPlatform(
        tester
            .widget<WebViewWidget>(find.byType(WebViewWidget))
            .platform
            .params
            .controller,
      );
      await tester.tap(find.byKey(const ValueKey('message-move')));
      await tester.pumpAndSettle();
      expect(find.text('Projects'), findsOneWidget);
      expect(find.text('Other account'), findsNothing);
      expect(find.byKey(const ValueKey('move-folder-archive')), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(
        identical(body, tester.state(find.byType(MessageHtmlView))),
        isTrue,
      );
      expect(await controller.getTitle(), 'Pebble message');
      expect(await controller.currentUrl(), 'about:blank');
      expect(calls, isEmpty);
      await tester.tap(find.byKey(const ValueKey('message-move')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('move-folder-projects')));
      await tester.pumpAndSettle();
      expect(calls, [('work', 'archive', 'message', 'projects')]);
      expect(find.byType(MessageDetailPage), findsNothing);
      expect(find.text('Open reader'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
