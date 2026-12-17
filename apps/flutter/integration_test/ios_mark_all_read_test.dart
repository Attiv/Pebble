import 'dart:io';
import 'dart:convert';

import 'package:pebble/src/core/imap_provider.dart' as im;
import 'package:pebble/src/core/imap_sync.dart' as sync;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/src/core/models.dart' as m;
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const id = String.fromEnvironment('PEBBLE_DISPOSABLE_SIMULATOR');
  testWidgets(
    'iPhone inbox button: consent, cancel, account, global, partial failure and durable flags',
    (t) async {
      final dir = await loadProfileDirectory();
      expect(id, matches(RegExp(r'^[a-fA-F0-9-]{36}$')));
      expect(dir, contains('/CoreSimulator/Devices/$id/'));
      expect(
        await profileChannel.invokeMethod<bool>('canCreateFirstProfile'),
        true,
        reason: 'Disallow testing an existing mailbox',
      );
      await profileChannel.invokeMethod<void>('createFirstProfile');
      final path = '$dir/db/pebble.db';
      final edit = await profileChannel.invokeMethod<bool>(
        'authorizeProfileEditing',
        {'profileDirectory': dir},
      );
      expect(edit, true);
      const port = int.fromEnvironment('FIXTURE_READALL_IMAP');
      expect(port, inInclusiveRange(1024, 65535));
      final profile = await openWritableMailProfile(profileDir: dir);
      try {
        final preview = await profile.previewSettingsBackup(
          data: utf8.encode(
            jsonEncode({
              'version': 3,
              'contacts': [],
              'accounts': [
                {
                  'id': 'a',
                  'provider': 'imap',
                  'display_name': 'Fixture a',
                  'email': 'a@example.invalid',
                },
              ],
            }),
          ),
        );
        await profile.restoreSettingsBackup(snapshot: preview.snapshot);
        final a = await profile.addManualAccount(
          request: const ManualAccountRequest(
            expectedRestoredAccountId: 'a',
            protocol: DraftIncomingProtocol.imap,
            email: 'a@example.invalid',
            displayName: 'Fixture a',
            username: 'fixture',
            password: 'synthetic-mail-only',
            imapHost: '127.0.0.1',
            imapPort: port,
            imapSecurity: DraftConnectionSecurity.tls,
            smtpHost: '127.0.0.1',
            smtpPort: port,
            smtpSecurity: DraftConnectionSecurity.tls,
          ),
        );
        expect(a.id, 'a');
      } finally {
        profile.dispose();
      }
      final seed = PebbleStoreWriter.open(path);
      try {
        for (final a in ['a', 'b']) {
          if (a == 'b') {
            seed.insertFullAccount(
              FullAccountRecord(
                id: a,
                email: '$a@example.invalid',
                displayName: 'Fixture $a',
                color: null,
                provider: 'pop3',
                createdAt: 1,
                updatedAt: 1,
                accountLabel: null,
                providerDisplayName: null,
              ),
            );
          }
          for (final f in [
            'inbox',
            'spam',
            'archive',
            'drafts',
            'trash',
            'Calendar',
          ]) {
            seed.insertFolder(
              m.FolderRecord(
                id: '$a-$f',
                accountId: a,
                remoteId: f == 'inbox'
                    ? 'INBOX'
                    : f == 'archive'
                    ? 'Archive'
                    : f,
                name: f,
                role: f == 'Calendar' ? null : f,
              ),
            );
          }
          final rows = {
            'inbox': a == 'a' ? 52 : 2,
            'spam': 1,
            'trash': 1,
            'drafts': 1,
            'Calendar': 1,
            'archive': 1,
            if (a == 'a') 'orphan': 1,
          };
          for (final entry in rows.entries) {
            for (var i = 0; i < entry.value; i++) {
              final key = '$a-${entry.key}-$i';
              seed.insertMessage(
                m.MailMessage(
                  id: key,
                  accountId: a,
                  remoteId: a == 'a' ? (i + 1).toString() : key,
                  subject: 'Test $key',
                  snippet: '',
                  fromAddress: 'fixture@example.invalid',
                  fromName: '',
                  bodyText: '',
                  bodyHtmlRaw: '',
                  hasAttachments: false,
                  isRead: false,
                  isStarred: i == 0,
                  isDraft: entry.key == 'drafts',
                  date: 300 - i,
                  isDeleted: false,
                  createdAt: 1,
                  updatedAt: 1,
                ),
                [if (entry.key != 'orphan') '$a-${entry.key}'],
              );
            }
          }
        }
      } finally {
        seed.close();
        await profileChannel.invokeMethod<void>('releaseProfileEditing', {
          'profileDirectory': dir,
        });
      }
      final actions = ProfileMailActions(
        loadSyncAccounts: () async =>
            (directory: dir, accounts: <AccountSummary>[]),
      );
      addTearDown(actions.dispose);
      var selected = 'a';
      final accounts = await listAccountsFromProfile(profileDir: dir);
      await t.pumpWidget(
        CupertinoApp(
          home: StatefulBuilder(
            builder: (context, set) => MailboxPage(
              profileDirectory: dir,
              actions: actions,
              accounts: AsyncSnapshot.withData(ConnectionState.done, accounts),
              selectedAccountId: selected.isEmpty ? null : selected,
              selectedFolderId: null,
              view: MailboxView.folders,
              locale: const Locale('en'),
              onSelectAccount: (v) => set(() => selected = v ?? ''),
              onSelectFolder: (_) {},
              onSelectView: (_) {},
              onReload: () {},
              loadMessages: loadProfileMessages,
              loadFolders: loadProfileFolders,
              loadStarredMessages: loadProfileStarredMessages,
              loadSnoozedMessages: loadProfileSnoozedMessages,
              loadUnreadCounts: loadProfileUnreadCounts,
              onOpenMessage: (_) {},
            ),
          ),
        ),
      );
      Future<void> seen(Finder f) async {
        for (var i = 0; i < 150 && f.evaluate().isEmpty; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        if (f.evaluate().isEmpty) {
          final text = t
              .widgetList<Text>(find.byType(Text))
              .map((w) => w.data ?? '')
              .where((s) => !s.startsWith('Test'))
              .take(22);
          debugPrint('Fixture UI: ${text.join(" / ")}');
        }
        expect(f, findsAtLeastNWidgets(1));
      }

      final button = find.byKey(const ValueKey('mark-all-mail-read'));
      Future<void> tap(Finder f) async {
        await seen(f);
        await t.ensureVisible(f.first);
        await t.pump(const Duration(milliseconds: 350));
        await t.tap(f.first);
        await t.pump(const Duration(milliseconds: 300));
      }

      int count(String account, String filter) {
        final db = sqlite3.open(path, mode: OpenMode.readOnly);
        try {
          return db.select(
                'SELECT count(*) AS n FROM messages WHERE account_id=? AND $filter',
                [account],
              ).first['n']
              as int;
        } finally {
          db.dispose();
        }
      }

      await tap(button);
      await tap(find.text('Cancel'));
      expect(actions.authorized, false);
      expect(count('a', 'is_read=1'), 0);
      await tap(button);
      await tap(find.text('Allow editing'));
      await tap(find.text('Cancel'));
      expect(count('a', 'is_read=1'), 0);
      expect(actions.authorized, true);
      await tap(button);
      await tap(find.text('Confirm'));
      await seen(find.textContaining('Marked 53 as read'));
      expect(find.textContaining('1 unchanged'), findsOneWidget);
      expect(count('a', 'is_read=1'), 53);
      expect(count('b', 'is_read=1'), 0);
      expect(count('a', "id='a-orphan-0' AND is_read=0"), 1);
      await tap(find.byKey(const ValueKey('all-mailboxes')));
      await tap(button);
      await tap(find.text('Confirm'));
      await seen(find.textContaining('Marked 3 as read'));
      expect(count('b', 'is_read=1'), 3);
      for (final account in ['a', 'b']) {
        for (final folder in ['spam', 'trash', 'drafts', 'Calendar']) {
          expect(
            count(
              account,
              "id='$account-$folder-0' AND is_read=0 AND is_starred=1",
            ),
            1,
          );
        }
      }
      final imap = im.ImapProvider(
        const im.ImapConfig(
          host: '127.0.0.1',
          port: port,
          username: 'fixture',
          password: 'synthetic-mail-only',
          security: im.ImapSecurity.tls,
        ),
      );
      await imap.connect();
      final local = PebbleStoreWriter.open(path);
      try {
        final inbox = local
                .listFoldersFull('a')
                .singleWhere((f) => f.role == 'inbox'),
            archive = local
                .listFoldersFull('a')
                .singleWhere((f) => f.role == 'archive');
        final flags = await imap.fetchFlags('INBOX', [
          for (int uid = 1; uid <= 52; uid++) uid,
        ]);
        expect(flags, hasLength(52));
        expect(flags.every((x) => x.$2), true);
        expect((await imap.fetchFlags('Archive', [1])).single.$2, true);
        final worker = sync.ImapSyncWorker(
          accountId: 'a',
          provider: imap,
          store: local,
          attachmentsDir: '$dir/attachments',
        );
        await worker.reconcileFolderOnce(inbox);
        await worker.reconcileFolderOnce(archive);
      } finally {
        local.close();
        await imap.disconnect();
      }
      final badge = await loadProfileUnreadCounts(
        directory: dir,
        accountId: null,
      );
      expect(badge.accounts.values.fold<int>(0, (sum, n) => sum + n), 0);
      final reloaded = await listMessagesFromProfile(
        profileDir: dir,
        limit: 100,
        offset: 0,
      );
      expect(reloaded.messages, hasLength(54));
      expect(reloaded.messages.every((m) => m.isRead), true);
      debugPrint(
        'READALL_IOS: cancel=unchanged; account=53 (beyond 50); global=+3; orphan isolated; excluded/other accounts/stars intact; TLS IMAP FETCH confirmed all 53, actual reconcile did not undo read, reopened DB=54 read inbox rows',
      );
    },
    skip: !Platform.isIOS || id.isEmpty,
  );
}
