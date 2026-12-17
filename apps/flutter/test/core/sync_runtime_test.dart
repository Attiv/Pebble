import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/account_controls.dart';
import 'package:pebble/src/core/connector.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/raw_message.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:pebble/src/core/sync_common.dart';
import 'package:pebble/src/core/sync_runtime.dart';
import 'package:pebble/src/core/xoauth2.dart';
import 'package:sqlite3/sqlite3.dart';

List<String> splitSchema(String sql) {
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in sql.split('\n')) {
    if (line.trim().startsWith('--')) continue;
    buffer.writeln(line);
    if (line.contains('CREATE TRIGGER')) inTrigger = true;
    if (inTrigger) {
      if (line.trim() == 'END;') {
        statements.add(buffer.toString());
        buffer.clear();
        inTrigger = false;
      }
    } else if (line.trim().endsWith(';')) {
      statements.add(buffer.toString());
      buffer.clear();
    }
  }
  final rest = buffer.toString().trim();
  if (rest.isNotEmpty) statements.add(rest);
  return statements;
}

MailMessage message(String id, String accountId, {bool isRead = true}) =>
    MailMessage(
      id: id, accountId: accountId, remoteId: 'r-$id', subject: 'S',
      snippet: '', fromAddress: 'sender@example.com', fromName: 'Sender',
      bodyText: 'body', bodyHtmlRaw: '', hasAttachments: false,
      isRead: isRead, isStarred: false, isDraft: false, date: 100,
      isDeleted: false, createdAt: 100, updatedAt: 100,
    );

void main() {
  late Directory dir;
  late PebbleStoreWriter store;
  late PebbleMailConnector connector;
  late String accountId;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_sync_runtime');
    final dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.dispose();
    store = PebbleStoreWriter.open(dbPath);
    final crypto = PebbleCrypto.fromKeyHex('07' * 32);
    final creds = CredentialStore(store, crypto);
    final admin = AccountAdminService(store, creds, crypto);
    final account = await admin.addAccount(const AddAccountRequest(
      email: 'user@example.com',
      displayName: 'User',
      provider: 'imap',
      imapHost: 'imap.example.com',
      imapPort: 993,
      smtpHost: 'smtp.example.com',
      smtpPort: 465,
      username: '',
      password: 'secret',
      imapSecurity: 'tls',
      smtpSecurity: 'tls',
    ));
    accountId = account.id;
    connector = PebbleMailConnector(
      creds: creds,
      oauth: OAuthService(creds),
      xoauth2: XOAuth2Service(creds),
      configFor: (_) => throw StateError('no oauth in tests'),
    );
    store.insertFolder(FolderRecord(
      id: 'inbox-a', accountId: accountId, remoteId: 'INBOX', name: 'Inbox',
      role: 'inbox', isSystem: true, sortOrder: 0,
    ));
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  SyncPassEventHandler handler(
    WorkerControl control,
    List<MailSyncUpdate> events, {
    bool manualPhaseRequired = false,
  }) =>
      SyncPassEventHandler(
        store: store,
        accountId: accountId,
        control: control,
        emit: events.add,
        manualPhaseRequired: manualPhaseRequired,
        unreadTotal: () => store
            .getUnreadCountsByAccount()
            .values
            .fold(0, (a, b) => a + b),
      );

  test('non-IMAP receipts capture only requests pending at pass start', () {
    final control = WorkerControl();
    final events = <MailSyncUpdate>[];
    final h = handler(control, events);
    h.onProgress(accountId, 'started', 'initial');
    control.requested = 1;
    h.onProgress(accountId, 'completed', 'initial');
    expect(control.completed, (0, null));
    h.onProgress(accountId, 'started', 'poll');
    h.onProgress(accountId, 'completed', 'poll');
    expect(control.completed.$1, 1);
    expect(control.completed.$2, isNotNull);
    final receipt = control.completed;
    h.onProgress(accountId, 'started', 'poll');
    h.onProgress(accountId, 'error', 'poll');
    expect(control.completed, receipt);
  });

  test('automatic IMAP passes cannot acknowledge manual receipts', () {
    final control = WorkerControl()..requested = 1;
    final events = <MailSyncUpdate>[];
    final h = handler(control, events, manualPhaseRequired: true);
    for (final phase in ['initial', 'poll', 'reconcile']) {
      h.onProgress(accountId, 'started', phase);
      h.onProgress(accountId, 'completed', phase);
      expect(control.completed, (0, null));
    }
    h.onProgress(accountId, 'started', 'manual');
    control.requested = 2;
    h.onProgress(accountId, 'completed', 'manual');
    expect(control.completed.$1, 1);
    expect(control.completed.$2, isNotNull);
  });

  test('message events apply rules and count inbox notifications', () {
    store.insertRule(const RuleRecord(
      id: 'rule-1', name: 'fixture', priority: 0,
      conditions: '{"operator":"and","conditions":[]}',
      actions: '[{"type":"AddLabel","value":"First label"}]',
      isEnabled: true, createdAt: 0, updatedAt: 0,
    ));
    store.insertMessage(message('m1', accountId), ['inbox-a']);
    final control = WorkerControl();
    final events = <MailSyncUpdate>[];
    final h = handler(control, events);
    h.onProgress(accountId, 'started', 'manual');
    h.onMessage(StoredMessageEvent(
      message: store.getMessage('m1')!,
      folderIds: const ['inbox-a'],
      notify: true,
      reconciliation: false,
    ));
    expect(store.getMessageLabels('m1').single.name, 'First label');
    h.onProgress(accountId, 'completed', 'manual');
    final completed = events.whereType<SyncCompleted>().single;
    expect(completed.newMailCount, 1);
  });

  test('runtime start validation and manual trigger receipt', () async {
    store.insertMessage(message('m1', accountId, isRead: false), ['inbox-a']);
    final runtime = SyncRuntimeService(
      store: store,
      connector: connector,
      attachmentsDir: dir.path,
      passExecutor: (accountId, phase, handler) async {
        handler.onProgress(accountId, 'started', phase);
        handler.onProgress(accountId, 'completed', phase);
        return true;
      },
    );
    await expectLater(
      runtime.startSync(accountId, 5),
      throwsA(isA<MailValidationError>()),
    );
    final worker = await runtime.startSync(accountId, 15);
    await expectLater(
      runtime.startSync(accountId, 15),
      throwsA(isA<MailValidationError>()),
    );
    final run = runtime.runSync(worker, (_) => true);
    final unread = await runtime.triggerSync(worker);
    expect(unread, 1);
    await worker.stop();
    await run.timeout(const Duration(seconds: 5));
    await expectLater(
      runtime.networkOnline(worker),
      throwsA(isA<MailValidationError>()),
    );
  });

  test('manual sync during a timer-driven IMAP pass survives the previous timeout', () async {
    final polling = Completer<void>();
    final release = Completer<void>();
    final phases = <String>[];
    final runtime = SyncRuntimeService(
      store: store,
      connector: connector,
      attachmentsDir: dir.path,
      passExecutor: (id, phase, handler) async {
        phases.add(phase);
        handler.onProgress(id, 'started', phase);
        if (phase == 'poll' && !polling.isCompleted) {
          polling.complete();
          await release.future;
        }
        handler.onProgress(id, 'completed', phase);
        return true;
      },
    );
    final reserved = await runtime.startSync(accountId, 15);
    final worker = MailSyncWorker(
      accountId: accountId,
      interval: const Duration(milliseconds: 25),
      control: reserved.control,
    );
    final run = runtime.runSync(worker, (_) => true);
    try {
      await polling.future.timeout(const Duration(seconds: 2));
      final manual = runtime.triggerSync(worker);
      await Future<void>.delayed(Duration.zero);
      release.complete();
      expect(await manual.timeout(const Duration(seconds: 1)), 0);
      expect(phases.take(3), ['initial', 'poll', 'manual']);
    } finally {
      if (!release.isCompleted) release.complete();
      await worker.stop();
      await run;
    }
  });

  test('folder selection keeps the inbox and deletes deselected mail', () {
    final folders = [
      FolderRecord(
        id: 'inbox-a', accountId: accountId, remoteId: 'INBOX', name: 'Inbox',
        role: 'inbox', isSystem: true, sortOrder: 0,
      ),
      FolderRecord(
        id: 'sent-a', accountId: accountId, remoteId: 'Sent', name: 'Sent',
        role: 'sent', isSystem: true, sortOrder: 2,
      ),
    ];
    store.insertFolder(folders[1]);
    store.insertMessage(message('inbox-message', accountId), ['inbox-a']);
    store.insertMessage(message('sent-message', accountId), ['sent-a']);
    expect(selectedRemoteIdsForSettings(folders, null), ['INBOX', 'Sent']);
    expect(selectedRemoteIdsForSettings(folders, const []), ['INBOX']);
    final (settings, change) =
        applyImapSyncFolders(store, accountId, folders, const []);
    expect(settings.selectedRemoteIds, ['INBOX']);
    expect(change.deletedMessageIds, ['sent-message']);
    expect(store.getMessage('sent-message'), isNull);
    expect(store.getMessage('inbox-message'), isNotNull);
    expect(store.getSelectedImapFolderRemoteIds(accountId), ['INBOX']);
    expect(
      () => applyImapSyncFolders(store, accountId, folders, const ['unknown']),
      throwsA(isA<MailValidationError>()),
    );
  });

  test('account controls guard the original mailbox', () async {
    final runtime = SyncRuntimeService(
      store: store,
      connector: connector,
      attachmentsDir: dir.path,
    );
    final controls = AccountControlsService(
      store: store,
      connector: connector,
      runtime: runtime,
      attachmentsDir: dir.path,
    );
    await expectLater(
      controls.getXoauth2Status(accountId, 'other@example.com'),
      throwsA(isA<MailValidationError>()),
    );
    await expectLater(
      controls.setXoauth2Refresh(
        accountId, 'user@example.com',
        tenant: 'bad tenant!', clientId: 'client',
      ),
      throwsA(isA<MailValidationError>()),
    );
  });
}
