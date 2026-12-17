import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/main.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/rust_api.dart';

import '../test/mailbox_test.dart' show work, first, emptyPage, emptyBoard;

class _ReadOnly extends ProfileMailActions {
  @override
  Future<bool> authorize({
    String? expectedDirectory,
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) async => false;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Mac Sent has no unread styling and same Inbox copy stays unread',
    (t) async {
      expect(Platform.isMacOS, true);
      final actions = _ReadOnly();
      const sent = FolderSummary(
        id: 'sent',
        accountId: 'work',
        name: 'Sent',
        role: 'sent',
      );
      final tmp = await Directory.systemTemp.createTemp(
        'pebble-sent-synthetic-',
      );
      addTearDown(() => tmp.delete(recursive: true));
      await t.pumpWidget(
        PebbleApp(
          locale: const Locale('en'),
          syncActions: actions,
          loadSyncAccounts: () async => (directory: tmp.path, accounts: [work]),
          loadFolders: (_) async => [sent],
          loadMessages: ({accountId, folderId, required offset}) async =>
              offset == 0
              ? const MessagePage(messages: [first], hasMore: false)
              : emptyPage,
          loadBoard: emptyBoard,
        ),
      );
      await t.pumpAndSettle();
      Future<void> tap(Finder f) async {
        await t.ensureVisible(f.first);
        await t.tap(f.first);
        await t.pumpAndSettle();
      }

      await tap(find.byKey(const ValueKey('account-work')));
      expect(
        t
            .widget<MailboxMessageRow>(find.byType(MailboxMessageRow).first)
            .hideReadState,
        false,
      );
      await tap(find.byKey(const ValueKey('choose-folder')));
      await tap(find.byKey(const ValueKey('folder-sent')));
      final row = t.widget<MailboxMessageRow>(
        find.byType(MailboxMessageRow).first,
      );
      expect(row.hideReadState, true);
      expect(row.message.isRead, false);
      expect(
        find.descendant(
          of: find.byType(MailboxMessageRow),
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.label == 'Unread',
          ),
        ),
        findsNothing,
      );
      await t.pumpWidget(const SizedBox.shrink());
      actions.dispose();
    },
  );
}
