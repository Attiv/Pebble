import 'dart:convert';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/backup_page.dart';
import 'package:pebble/compose_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';

// The only acceptable inputs come from macos_portable_backup_export_test;
// this refuses an existing profile and never signs in a Google account.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const sim = String.fromEnvironment('PEBBLE_DISPOSABLE_SIMULATOR'),
      meta = String.fromEnvironment('META_B64'),
      portable = String.fromEnvironment('PORTABLE_B64');
  testWidgets(
    'iPhone imports Mac export over settings-only inventory, then receives and sends without reconnect',
    (t) async {
      final dir = await loadProfileDirectory();
      expect(sim, matches(RegExp(r'^[A-Fa-f0-9-]{36}$')));
      expect(dir, contains('/CoreSimulator/Devices/$sim/'));
      expect(meta, isNotEmpty);
      expect(portable, isNotEmpty);
      expect(
        await profileChannel.invokeMethod<bool>('canCreateFirstProfile'),
        true,
        reason: 'Never use an existing profile',
      );
      await profileChannel.invokeMethod<void>('createFirstProfile');
      final actions = ProfileMailActions();
      addTearDown(actions.dispose);
      expect(await actions.authorize(expectedDirectory: dir), true);
      Finder k(String s) => find.byKey(ValueKey(s));
      Future<void> wait(Finder f) async {
        final end = DateTime.now().add(const Duration(seconds: 60));
        while (f.evaluate().isEmpty && DateTime.now().isBefore(end)) {
          await t.pump(const Duration(milliseconds: 80));
        }
        expect(f, findsOneWidget);
      }

      Future<void> press(Finder f) async {
        await wait(f);
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pumpAndSettle();
      }

      Future<void> show(Widget w) async {
        await t.pumpWidget(CupertinoApp(key: UniqueKey(), home: w));
        await t.pumpAndSettle();
      }

      var selected = meta;
      await show(
        BackupPage(
          actions: actions,
          pickBackup: ({required maximumBytes, types = const []}) async =>
              (name: 'synthetic.json', bytes: base64Decode(selected)),
        ),
      );
      Future<void> selectFile() async => press(k('pick-settings-backup'));
      Future<void> commit() async {
        await press(k('restore-previewed-backup'));
        await press(find.widgetWithText(CupertinoDialogAction, 'Confirm'));
      }

      await selectFile();
      await wait(find.textContaining('Settings only: no mail server'));
      await commit();
      await wait(
        find.textContaining(
          '0 mailboxes have local sign-in settings; 6 need sign-in',
        ),
      );
      expect(k('download-restored-mail'), findsNothing);
      expect(k('manage-restored-logins'), findsOneWidget);
      final before = await listAccountsFromProfile(profileDir: dir);
      expect(before.every((a) => a.needsReconnectAfterRestore), true);
      selected = portable;
      await selectFile();
      await wait(find.textContaining('encrypted sign-ins for 3 of 6'));
      Future<void> enterPassword(String value) async {
        await t.ensureVisible(k('restore-backup-passphrase'));
        await t.enterText(k('restore-backup-passphrase'), value);
        FocusManager.instance.primaryFocus?.unfocus();
        await t.pumpAndSettle();
      }

      await enterPassword('deliberately-wrong-fixture');
      await commit();
      await wait(find.textContaining('Restore did not complete.'));
      expect(
        (await listAccountsFromProfile(profileDir: dir))
            .every((a) => a.needsReconnectAfterRestore),
        true,
      );
      await selectFile();
      await enterPassword('fixture-backup-only');
      await commit();
      await wait(
        find.textContaining(
          '3 mailboxes have local sign-in settings; 3 need sign-in',
        ),
      );
      final restored = await listAccountsFromProfile(profileDir: dir);
      expect(
        restored.map((a) => a.id).toSet(),
        before.map((a) => a.id).toSet(),
      );
      expect(
        restored.where((a) => a.needsReconnectAfterRestore).map((a) => a.id),
        unorderedEquals(['fixture-gmail1', 'fixture-gmail2', 'fixture-gmail3']),
      );
      expect(
        (await listMessagesFromProfile(
          profileDir: dir,
          limit: 25,
          offset: 0,
        )).messages,
        isEmpty,
      );
      await press(k('download-restored-mail'));
      await wait(
        find.textContaining('Requested sync for 3 mailboxes; 0 did not sync'),
      );
      Future<MessageDetail> detail(
        String id,
        String subject, {
        String? folder,
      }) async {
        final page = await listMessagesFromProfile(
          profileDir: dir,
          accountId: id,
          folderId: folder,
          limit: 50,
          offset: 0,
        );
        final msg = page.messages.singleWhere((m) => m.subject == subject);
        return (await getMessageDetailFromProfile(
          profileDir: dir,
          accountId: id,
          folderId: folder,
          messageId: msg.id,
          privacyMode: MessagePrivacyMode.strict,
        ))!;
      }

      for (final u in ['imap', 'imap2', 'imap3']) {
        expect(
          (await detail('fixture-$u', 'Initial $u')).bodyHtml,
          contains('Synthetic initial body.'),
        );
      }
      for (final u in ['gmail1', 'gmail2', 'gmail3']) {
        expect(
          (await listMessagesFromProfile(
            profileDir: dir,
            accountId: 'fixture-$u',
            limit: 5,
            offset: 0,
          )).messages,
          isEmpty,
        );
      }
      final account = restored.singleWhere((a) => a.id == 'fixture-imap');
      const subject = 'Restored migration self-delivery',
          body = 'Synthetic after migration, over TLS.';
      await t.pumpWidget(
        CupertinoApp(
          key: UniqueKey(),
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh')],
          localizationsDelegates: GlobalCupertinoLocalizations.delegates,
          home: ComposePage(
            directory: dir,
            account: account,
            actions: actions,
            initial: const ComposeDraft(
              to: ['imap@example.invalid'],
              cc: [],
              bcc: [],
              subject: subject,
              bodyText: body,
              attachments: [],
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await press(find.text('发送'));
      await press(find.widgetWithText(CupertinoDialogAction, '发送'));
      await wait(find.text('邮件已发送。'));
      final folders = await listFoldersFromProfile(
        profileDir: dir,
        accountId: account.id,
      );
      final sent = folders.where((f) => f.role == 'sent');
      expect(sent, isNotEmpty);
      var saved = false;
      for (final f in sent) {
        final page = await listMessagesFromProfile(
          profileDir: dir,
          accountId: account.id,
          folderId: f.id,
          limit: 50,
          offset: 0,
        );
        if (page.messages.any((m) => m.subject == subject)) {
          expect(
            (await detail(account.id, subject, folder: f.id)).bodyHtml,
            contains(body),
          );
          saved = true;
        }
      }
      expect(saved, true);
      await actions.syncAccount(profileDirectory: dir, accountId: account.id);
      expect((await detail(account.id, subject)).bodyHtml, contains(body));
      await t.pumpWidget(const SizedBox.shrink());
    },
    skip: !Platform.isIOS || sim.isEmpty,
  );
}
