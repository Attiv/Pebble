import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/backup.dart';
import 'package:pebble/src/core/imap_sync.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/oauth_interactive.dart';
import 'package:pebble/src/core/store.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:pebble/src/core/sync_runtime.dart';

import 'backup_test.dart' show fixture;
import 'imap_sync_e2e_test.dart' show FakeImapProvider, fakeMessage;

AddAccountRequest manual(String email) => AddAccountRequest(
  email: email,
  displayName: 'Fixture',
  provider: 'imap',
  imapHost: 'imap.example.invalid',
  imapPort: 993,
  smtpHost: 'smtp.example.invalid',
  smtpPort: 465,
  username: email,
  password: 'fixture-only',
  imapSecurity: 'tls',
  smtpSecurity: 'tls',
);

Future<void> download(PebbleStoreWriter store, Directory dir, String id) async {
  final provider = FakeImapProvider();
  final inbox = provider.mailboxes['INBOX']!;
  for (final uid in [101, 102]) {
    inbox.messages[uid] = fakeMessage(
      '<$id.$uid@example.invalid>',
      'Synthetic mail $uid',
    );
    inbox.flags[uid] = (false, false);
  }
  await ImapSyncWorker(
    accountId: id,
    provider: provider,
    store: store,
    attachmentsDir: '${dir.path}/attachments',
  ).initialSync();
}

void main() {
  test('six mailboxes: settings restore, safe reconnect, fake IMAP catchup and reopen', () async {
    final dir = await Directory.systemTemp.createTemp('pebble-six-restored-');
    addTearDown(() => dir.delete(recursive: true));
    final (source, sc, sk) = await fixture(dir, 'source');
    final (dest, dc, dk) = await fixture(dir, 'destination');
    addTearDown(source.close);
    addTearDown(dest.close);
    final reader = PebbleStore.openReadOnly('${dir.path}/destination.db');
    addTearDown(reader.close);
    final before = BackupCoreService(store: source, creds: sc, crypto: sk);
    final after = BackupCoreService(store: dest, creds: dc, crypto: dk);
    final sa = AccountAdminService(source, sc, sk);
    final da = AccountAdminService(dest, dc, dk);
    final ids = <String>[];
    for (int i = 0; i < 6; i++) {
      final row = await sa.addAccount(manual('fixture$i@example.invalid'));
      ids.add(row.id);
      await download(source, dir, row.id);
      expect(source.listFullMessagesByAccount(row.id, 100, 0), hasLength(2));
    }
    final metadata = await before.buildBackupData(null);
    final payload = jsonDecode(utf8.decode(metadata)) as Map<String, dynamic>;
    expect(payload.containsKey('messages'), isFalse);
    expect(utf8.decode(metadata), isNot(contains('Synthetic mail')));
    await after.restoreBackupData(metadata, null);
    expect(reader.listAccounts().length, 6);
    expect(
      reader.listAccounts().every((a) => a.needsReconnectAfterRestore),
      isTrue,
    );
    expect(ids.every((id) => !dest.accountHasMessages(id)), isTrue);
    for (int i = 0; i < 6; i++) {
      final reconnected = await da.addAccount(
        manual('fixture$i@example.invalid'),
      );
      expect(reconnected.id, ids[i]);
    }
    expect(reader.listAccounts(), hasLength(6));
    expect(
      reader.listAccounts().every((a) => a.needsFirstSyncAfterRestore),
      isTrue,
    );
    // An empty successful server pass is complete too; an error must keep
    // the retry guidance. Do not force an existing user to start networking.
    final handler = SyncPassEventHandler(
      store: dest,
      accountId: ids[0],
      control: WorkerControl(),
      emit: (_) {},
      manualPhaseRequired: false,
      unreadTotal: () => 0,
    );
    handler.onProgress(ids[0], 'started', 'initial');
    handler.onProgress(ids[0], 'error', 'initial');
    expect(
      reader
          .listAccounts()
          .firstWhere((a) => a.id == ids[0])
          .needsFirstSyncAfterRestore,
      isTrue,
    );
    handler.onProgress(ids[0], 'started', 'initial');
    handler.onProgress(ids[0], 'completed', 'initial');
    expect(
      reader
          .listAccounts()
          .firstWhere((a) => a.id == ids[0])
          .needsFirstSyncAfterRestore,
      isFalse,
    );
    for (final id in ids) {
      await download(dest, dir, id);
    }
    await after.restoreBackupData(
      metadata,
      null,
    ); // Must not remove cached mail or credentials.
    final reopened = PebbleStore.openReadOnly('${dir.path}/destination.db');
    addTearDown(reopened.close);
    expect(reopened.listAccounts(), hasLength(6));
    expect(
      reopened.listAccounts().every(
        (a) => !a.needsReconnectAfterRestore && !a.needsFirstSyncAfterRestore,
      ),
      isTrue,
    );
    for (final id in ids) {
      expect(dest.listFullMessagesByAccount(id, 100, 0), hasLength(2));
    }
    expect(
      dest.reconnectablePlaceholder('imap', 'fixture0@example.invalid'),
      isNull,
    );

    final (enc, ec, ek) = await fixture(dir, 'with-creds');
    addTearDown(enc.close);
    final withCreds = await before.buildBackupData('test-only-passphrase');
    await BackupCoreService(
      store: enc,
      creds: ec,
      crypto: ek,
    ).restoreBackupData(withCreds, 'test-only-passphrase');
    final encReader = PebbleStore.openReadOnly('${dir.path}/with-creds.db');
    addTearDown(encReader.close);
    expect(encReader.listAccounts().length, 6);
    expect(
      encReader.listAccounts().every(
        (a) => a.needsFirstSyncAfterRestore && !a.needsReconnectAfterRestore,
      ),
      isTrue,
    );
  });

  test(
    'only a unique verified same-provider OAuth placeholder can be linked',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'pebble-oauth-restored-',
      );
      addTearDown(() => dir.delete(recursive: true));
      final (store, cs, crypto) = await fixture(dir, 'store');
      addTearDown(store.close);
      final core = BackupCoreService(store: store, creds: cs, crypto: crypto);
      final admin = AccountAdminService(store, cs, crypto);
      Map<String, dynamic> box(String id, String email) => {
        'id': id,
        'email': email,
        'provider': 'gmail',
        'display_name': id,
      };
      await core.restoreBackupData(
        serializeBackup({
          'version': 3,
          'contacts': [],
          'accounts': [
            box('one', 'one@example.invalid'),
            box('ambig1', 'two@example.invalid'),
            box('ambig2', 'two@example.invalid'),
          ],
        }),
        null,
      );
      expect(
        store.reconnectablePlaceholder('outlook', 'one@example.invalid'),
        isNull,
      );
      expect(
        store.reconnectablePlaceholder('gmail', 'two@example.invalid'),
        isNull,
      );
      final record = await registerVerifiedOAuthAccount(
        admin,
        store,
        'gmail',
        'Test',
        null,
        const OAuthMailboxIdentity(
          subject: 'verified-test-subject',
          email: 'one@example.invalid',
        ),
        StoredOAuthAuthData(accessToken: 'fixture-only'),
      );
      expect(record.id, 'one');
      expect(store.listFullAccounts(), hasLength(3));
      expect(
        store.reconnectablePlaceholder('gmail', 'one@example.invalid'),
        isNull,
      );
    },
  );
}
