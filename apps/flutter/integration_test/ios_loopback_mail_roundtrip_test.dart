import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/compose_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';

// Run only against a newly created, explicitly named disposable simulator plus
// tool/loopback_mail_fixture.py. No real address or non-loopback host is accepted.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const disposable = String.fromEnvironment('PEBBLE_DISPOSABLE_SIMULATOR');
  const imap = int.fromEnvironment('FIXTURE_IMAP'),
      pop = int.fromEnvironment('FIXTURE_POP'),
      smtp = int.fromEnvironment('FIXTURE_SMTP');
  testWidgets('恢复 → 两个原邮箱重连 → TLS 实际收信、发送、自收与已发送', (t) async {
    final directory = await loadProfileDirectory();
    expect(disposable, matches(RegExp(r'^[A-Fa-f0-9-]{36}$')));
    expect(directory, contains('/CoreSimulator/Devices/$disposable/'));
    for (final port in [imap, pop, smtp]) {
      expect(port, inInclusiveRange(1024, 65535));
    }
    expect(
      await profileChannel.invokeMethod<bool>('canCreateFirstProfile'),
      true,
      reason: 'Requires a fresh isolated simulator profile',
    );
    await profileChannel.invokeMethod<void>('createFirstProfile');
    final actions = ProfileMailActions();
    addTearDown(actions.dispose);
    expect(await actions.authorize(expectedDirectory: directory), true);
    const badPort = int.fromEnvironment('FIXTURE_UNTRUSTED_SMTP');
    if (badPort != 0) {
      await expectLater(
        SecureSocket.connect(
          '127.0.0.1',
          badPort,
          timeout: const Duration(seconds: 5),
        ),
        throwsA(isA<HandshakeException>()),
      );
      await expectLater(
        actions.testDraftSmtpConnection(
          profileDirectory: directory,
          request: const DraftConnectionSettings(
            host: '127.0.0.1',
            port: badPort,
            security: DraftConnectionSecurity.tls,
            username: 'imap@example.invalid',
            password: 'synthetic-mail-only',
          ),
        ),
        throwsA(anything),
      );
    }
    final preview = await actions.previewSettingsBackup(
      directory: directory,
      data: utf8.encode(
        jsonEncode({
          'version': 3,
          'contacts': [],
          'accounts': [
            for (final p in ['imap', 'pop3'])
              {
                'id': 'fixture-$p',
                'email': '$p@example.invalid',
                'display_name': 'Loop $p',
                'provider': p,
              },
          ],
        }),
      ),
      isCurrent: () => true,
    );
    await actions.restoreSettingsBackup(
      directory: directory,
      snapshot: preview.snapshot,
      isCurrent: () => true,
    );
    final initial = await listAccountsFromProfile(profileDir: directory);
    expect(initial.length, 2);
    expect(initial.every((a) => a.needsReconnectAfterRestore), true);
    Future<void> show(Widget child) async {
      await t.pumpWidget(
        CupertinoApp(
          key: UniqueKey(),
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh')],
          localizationsDelegates: GlobalCupertinoLocalizations.delegates,
          home: child,
        ),
      );
      await t.pumpAndSettle();
    }

    Finder key(String k) => find.byKey(ValueKey(k));
    Future<void> wait(Finder f) async {
      final end = DateTime.now().add(const Duration(seconds: 28));
      while (f.evaluate().isEmpty && DateTime.now().isBefore(end)) {
        await t.pump(const Duration(milliseconds: 100));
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

    Future<void> enter(String field, String v) async {
      final f = key('manual-account-$field');
      await t.ensureVisible(f);
      await t.enterText(f, v);
      await t.pumpAndSettle();
    }

    Future<MessageDetail> detail(
      String id,
      String subject, {
      String? folder,
    }) async {
      final page = await listMessagesFromProfile(
        profileDir: directory,
        accountId: id,
        folderId: folder,
        limit: 50,
        offset: 0,
      );
      final msg = page.messages.singleWhere((m) => m.subject == subject);
      return (await getMessageDetailFromProfile(
        profileDir: directory,
        accountId: id,
        folderId: folder,
        messageId: msg.id,
        privacyMode: MessagePrivacyMode.strict,
      ))!;
    }

    for (final p in ['imap', 'pop3']) {
      final id = 'fixture-$p', address = '$p@example.invalid';
      await show(AccountNamesPage(actions: actions));
      await press(key('account-names-$id'));
      await press(key('edit-account-smtp'));
      await press(key('reconnect-restored-smtp'));
      await enter('imap-host', '127.0.0.1');
      await enter('imap-port', '${p == 'imap' ? imap : pop}');
      await enter('smtp-host', '127.0.0.1');
      await enter('smtp-port', '$smtp');
      if (const bool.fromEnvironment('FIXTURE_STARTTLS')) {
        final choices = find.text('STARTTLS');
        expect(choices, findsNWidgets(2));
        await t.ensureVisible(choices.first);
        await t.tap(choices.first);
        await t.pumpAndSettle();
        await t.ensureVisible(choices.last);
        await t.tap(choices.last);
        await t.pumpAndSettle();
      }
      await enter('password', 'synthetic-mail-only');
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pumpAndSettle();
      await press(key('save-manual-account'));
      await wait(key('account-smtp-host'));
      final account = (await listAccountsFromProfile(profileDir: directory))
          .singleWhere((a) => a.id == id);
      expect(account.needsReconnectAfterRestore, false);
      Future<void> syncUi() async {
        final done = Completer<void>();
        await show(
          MailboxPage(
            accounts: AsyncSnapshot.withData(ConnectionState.done, [account]),
            selectedAccountId: id,
            selectedFolderId: null,
            view: MailboxView.folders,
            onSelectAccount: (_) {},
            onSelectFolder: (_) {},
            onSelectView: (_) {},
            onReload: () {},
            loadFolders: loadProfileFolders,
            loadMessages: loadProfileMessages,
            loadStarredMessages: loadProfileStarredMessages,
            loadSnoozedMessages: loadProfileSnoozedMessages,
            onOpenMessage: (_) {},
            locale: const Locale('zh'),
            actions: actions,
            profileDirectory: directory,
            onSync: () {
              actions
                  .syncAccount(profileDirectory: directory, accountId: id)
                  .then(done.complete, onError: done.completeError);
            },
          ),
        );
        final f = key('sync-selected-mailbox');
        await wait(f);
        await press(f);
        await done.future.timeout(const Duration(seconds: 50));
      }

      await syncUi();
      expect(
        (await detail(id, 'Initial $p')).bodyHtml,
        contains('Synthetic initial body.'),
      );
      final subject = 'Roundtrip $p', body = 'Loopback receipt body $p.';
      await show(
        ComposePage(
          directory: directory,
          account: account,
          actions: actions,
          initial: ComposeDraft(
            to: [address],
            cc: [],
            bcc: [],
            subject: subject,
            bodyText: body,
            attachments: [],
          ),
        ),
      );
      await press(find.text('发送'));
      await press(find.widgetWithText(CupertinoDialogAction, '发送'));
      await wait(find.text('邮件已发送。'));
      final sentFolders = (await listFoldersFromProfile(
        profileDir: directory,
        accountId: id,
      )).where((f) => f.role == 'sent');
      expect(sentFolders, isNotEmpty);
      final sentMatches = <MessageDetail>[];
      for (final f in sentFolders) {
        final page = await listMessagesFromProfile(
          profileDir: directory,
          accountId: id,
          folderId: f.id,
          limit: 50,
          offset: 0,
        );
        if (page.messages.any((m) => m.subject == subject)) {
          sentMatches.add(await detail(id, subject, folder: f.id));
        }
      }
      expect(sentMatches.single.bodyHtml, contains(body));
      await syncUi();
      expect((await detail(id, subject)).bodyHtml, contains(body));
      expect((await listAccountsFromProfile(profileDir: directory)).length, 2);
    }
  }, skip: !Platform.isIOS || disposable.isEmpty || imap == 0);
}
