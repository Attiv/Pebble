import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/imap_sync.dart';
import 'package:pebble/src/core/mime_parser.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:pebble/src/core/thread.dart';
import 'package:sqlite3/sqlite3.dart';

import 'outlook_sync_e2e_test.dart' show splitSchema;

ParsedMessage fakeMessage(String header, String subject) => ParsedMessage(
  messageIdHeader: header,
  subject: subject,
  fromAddress: 'a@example.com',
  fromName: 'A',
  toList: const [],
  ccList: const [],
  bccList: const [],
  date: 1705314600,
  bodyText: 'body of $subject',
  bodyHtml: '',
  snippet: 'body of $subject',
  hasAttachments: false,
  attachments: const [],
);

class FakeMailbox {
  FakeMailbox({required this.uidValidity, required this.modseq});
  int uidValidity;
  int modseq;
  final Map<int, ParsedMessage> messages = {};
  final Map<int, (bool, bool)> flags = {};

  List<int> get uids => messages.keys.toList()..sort();
}

class FakeImapProvider implements ImapSyncProvider {
  final mailboxes = <String, FakeMailbox>{
    'INBOX': FakeMailbox(uidValidity: 777, modseq: 10),
    'Sent': FakeMailbox(uidValidity: 555, modseq: 3),
  };
  int connectCount = 0;

  @override
  ImapConfig get config => const ImapConfig(
    host: 'fake',
    port: 993,
    username: 'u',
    password: 'p',
  );

  @override
  Future<void> connect() async => connectCount++;
  @override
  Future<void> connectWithFreshToken() async => connectCount++;
  @override
  Future<void> connectRefreshingExpiredToken() async => connectCount++;
  @override
  Future<void> disconnect() async {}

  @override
  Future<List<FolderRecord>> listFolders(String accountId) async => [
    FolderRecord(
      id: newId(),
      accountId: accountId,
      remoteId: 'INBOX',
      name: 'INBOX',
      role: 'inbox',
      isSystem: true,
      sortOrder: 0,
    ),
    FolderRecord(
      id: newId(),
      accountId: accountId,
      remoteId: 'Sent',
      name: 'Sent',
      role: 'sent',
      isSystem: true,
      sortOrder: 2,
    ),
  ];

  FakeMailbox _box(String mailbox) => mailboxes[mailbox]!;

  @override
  Future<ImapMailboxStatus> getMailboxStatus(String mailbox) async {
    final box = _box(mailbox);
    return ImapMailboxStatus(
      exists: box.messages.length,
      uidValidity: box.uidValidity,
      highestModseq: box.modseq,
      uidNext: box.uids.isEmpty ? 1 : box.uids.last + 1,
    );
  }

  @override
  Future<List<(int, ParsedMessage)>> fetchMessagesRaw(
    String mailbox,
    int? sinceUid,
    int limit,
  ) async {
    final box = _box(mailbox);
    var uids = box.uids;
    if (sinceUid != null) {
      uids = uids.where((u) => u > sinceUid).toList();
    } else if (uids.length > limit) {
      uids = uids.sublist(uids.length - limit);
    }
    return [for (final uid in uids) (uid, box.messages[uid]!)];
  }

  @override
  Future<List<(int, ParsedMessage)>> fetchMessagesPage(
    String mailbox,
    int startSeq,
    int endSeq,
  ) async {
    final box = _box(mailbox);
    final uids = box.uids;
    if (startSeq > uids.length) return const [];
    final end = endSeq > uids.length ? uids.length : endSeq;
    return [
      for (var seq = startSeq; seq <= end; seq++)
        (uids[seq - 1], box.messages[uids[seq - 1]]!),
    ];
  }

  @override
  Future<List<(int, bool, bool)>> fetchFlags(
    String mailbox,
    List<int> uids,
  ) async {
    final flags = _box(mailbox).flags;
    return [
      for (final uid in uids)
        if (flags[uid] != null) (uid, flags[uid]!.$1, flags[uid]!.$2),
    ];
  }

  @override
  Future<(List<(int, bool, bool)>, int)> fetchFlagsWithModseq(
    String mailbox,
    List<int> uids,
  ) async => (await fetchFlags(mailbox, uids), _box(mailbox).modseq);

  @override
  Future<List<int>> fetchAllUids(String mailbox) async => _box(mailbox).uids;

  @override
  Future<int> selectExists(String mailbox) async =>
      _box(mailbox).messages.length;

  @override
  Future<int?> getHighestModseq(String mailbox) async => _box(mailbox).modseq;

  @override
  Future<bool> supportsIdle() async => false;
  @override
  Future<bool> supportsCondstore() async => true;
  @override
  Future<ImapIdleEvent> idleWait(String mailbox, Duration timeout) async =>
      const ImapIdleEvent(ImapIdleEventKind.timeout);
}

void main() {
  test('IMAP worker: initial sync, incremental poll, reconcile, UIDVALIDITY swap', () async {
    final dir = await Directory.systemTemp.createTemp('pebble_imap_e2e');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.execute(
      'INSERT INTO accounts (id, email, display_name, provider, created_at, updated_at) '
      "VALUES ('acct', 'i@example.com', 'I', 'imap', 0, 0)",
    );
    db.dispose();

    final provider = FakeImapProvider();
    final inbox = provider.mailboxes['INBOX']!;
    inbox.messages[101] = fakeMessage('<m101@x>', 'One');
    inbox.messages[102] = fakeMessage('<m102@x>', 'Two');
    inbox.flags[101] = (false, false);
    inbox.flags[102] = (false, false);

    final store = PebbleStoreWriter.open(dbPath);
    final worker = ImapSyncWorker(
      accountId: 'acct',
      provider: provider,
      store: store,
      attachmentsDir: '${dir.path}/attachments',
    );

    await worker.initialSync();
    var folders = store.listFoldersFull('acct');
    final inboxFolder = folders.firstWhere((f) => f.role == 'inbox');
    expect(folders.any((f) => f.remoteId == '__local_archive__'), isTrue);
    var stored = store.listRemoteIdsByFolder('acct', inboxFolder.id);
    expect(stored.map((s) => s.remoteId), containsAll(['101', '102']));
    var cursor = parseImapFolderCursor(
      store.getFolderSyncState('acct', inboxFolder.id),
    );
    expect(cursor.uidvalidity, 777);
    expect(cursor.lastUid, 102);
    expect(cursor.highestModseq, 10);
    final id101 = stored.firstWhere((s) => s.remoteId == '101').id;
    final id102 = stored.firstWhere((s) => s.remoteId == '102').id;

    // Incremental poll picks up the new message only.
    inbox.messages[103] = fakeMessage('<m103@x>', 'Three');
    inbox.flags[103] = (false, false);
    await worker.pollNewMessagesForScope(ImapPollScope.full);
    stored = store.listRemoteIdsByFolder('acct', inboxFolder.id);
    expect(stored.length, 3);
    cursor = parseImapFolderCursor(
      store.getFolderSyncState('acct', inboxFolder.id),
    );
    expect(cursor.lastUid, 103);
    final id103 = stored.firstWhere((s) => s.remoteId == '103').id;

    // Flag reconcile: age the rows so the 60s guard does not skip them,
    // flip 101 to read on the server, bump the modseq.
    final aging = sqlite3.open(dbPath);
    aging.execute('UPDATE messages SET updated_at = updated_at - 3600');
    aging.dispose();
    inbox.flags[101] = (true, false);
    inbox.modseq = 11;
    await worker.reconcileFolder(inboxFolder);
    expect(store.getMessage(id101)?.isRead, isTrue);
    cursor = parseImapFolderCursor(
      store.getFolderSyncState('acct', inboxFolder.id),
    );
    expect(cursor.highestModseq, 11);

    // Deletion diff: 102 disappears on the server.
    inbox.messages.remove(102);
    inbox.flags.remove(102);
    inbox.modseq = 12;
    await worker.reconcileFolder(inboxFolder);
    expect(store.getMessage(id102)?.isDeleted, isTrue);

    // UIDVALIDITY change: the mailbox generation is swapped. The
    // message with the same Message-ID keeps its local id and flags;
    // the vanished one is removed outright.
    inbox.uidValidity = 888;
    inbox.modseq = 20;
    inbox.messages.clear();
    inbox.messages[201] = fakeMessage('<m101@x>', 'One (new generation)');
    inbox.messages[202] = fakeMessage('<m202@x>', 'Fresh');
    inbox.flags[201] = (false, false);
    inbox.flags[202] = (false, false);
    await worker.pollFolderOnce(inboxFolder);
    final swapped = store.getMessage(id101);
    expect(swapped?.remoteId, '201');
    expect(swapped?.isRead, isTrue);
    expect(store.getMessage(id103), isNull);
    stored = store.listRemoteIdsByFolder('acct', inboxFolder.id);
    expect(stored.map((s) => s.remoteId), containsAll(['201', '202']));
    cursor = parseImapFolderCursor(
      store.getFolderSyncState('acct', inboxFolder.id),
    );
    expect(cursor.uidvalidity, 888);
    expect(cursor.lastUid, 202);

    store.close();
  });
}
