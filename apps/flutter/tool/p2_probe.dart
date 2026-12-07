import 'dart:io';

import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/store.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

/// P2 write-layer probe: exercises PebbleStoreWriter against a throwaway
/// copy of a real profile and asserts the outcomes the Rust store would
/// produce. Usage: dart run tool/p2_probe.dart <profile_dir>
int failures = 0;

void expect(String name, bool ok, [Object? detail]) {
  stdout.writeln('${ok ? 'PASS' : 'FAIL'} $name${detail == null ? '' : ' :: $detail'}');
  if (!ok) failures++;
}

Future<void> main(List<String> args) async {
  final profileDir = args[0];
  final sep = Platform.pathSeparator;
  final dbPath = '$profileDir${sep}db${sep}pebble.db';

  final reader = PebbleStore.openReadOnly(dbPath);
  final writer = PebbleStoreWriter.open(dbPath);
  final raw = sqlite3.open(dbPath, mode: OpenMode.readOnly);

  final account = reader.listAccounts().first;
  final now = PebbleStoreWriter.nowSeconds();

  // Folder upsert: insert, then re-insert with a new name.
  final folderId = writer.insertFolder(
    FolderRecord(
      id: 'p2-folder-1',
      accountId: account.id,
      remoteId: 'P2Test',
      name: 'P2 Test',
      sortOrder: 999,
    ),
  );
  expect('folder insert id', folderId == 'p2-folder-1');
  final folderId2 = writer.insertFolder(
    FolderRecord(
      id: 'p2-folder-other',
      accountId: account.id,
      remoteId: 'P2Test',
      name: 'P2 Test Renamed',
      sortOrder: 998,
    ),
  );
  expect('folder upsert keeps id', folderId2 == 'p2-folder-1');
  final folders = reader.listFolders(account.id);
  final p2folder = folders.where((f) => f.id == 'p2-folder-1').toList();
  expect(
    'folder renamed once',
    p2folder.length == 1 && p2folder.first.name == 'P2 Test Renamed',
  );

  MailMessage msg({required String subject, bool isRead = false}) =>
      MailMessage(
        id: 'p2-msg-1',
        accountId: account.id,
        remoteId: 'p2-remote-1',
        messageIdHeader: '<p2@example.com>',
        subject: subject,
        snippet: 'snip',
        fromAddress: 'a@example.com',
        fromName: 'A',
        toList: const [EmailAddress(name: 'Me', address: 'me@example.com')],
        bodyText: 'hello',
        bodyHtmlRaw: '<p>hello</p>',
        hasAttachments: false,
        isRead: isRead,
        isStarred: false,
        isDraft: false,
        date: now,
        isDeleted: false,
        createdAt: now,
        updatedAt: now,
      );

  writer.insertMessage(msg(subject: 'P2 original'), ['p2-folder-1']);
  expect(
    'existing remote ids',
    writer.getExistingRemoteIds(account.id, ['p2-remote-1', 'nope']).contains('p2-remote-1'),
  );
  expect(
    'find by remote',
    writer.findMessageIdByRemote(account.id, 'p2-remote-1') == 'p2-msg-1',
  );

  writer.replaceSyncedMessage(msg(subject: 'P2 replaced'), [
    'p2-folder-1',
  ], [
    const MailAttachmentRecord(
      id: 'p2-att-1',
      messageId: 'p2-msg-1',
      filename: 'a.txt',
      mimeType: 'text/plain',
      size: 3,
      isInline: false,
    ),
  ]);
  final detail = reader.getMessageDetail('p2-msg-1');
  expect(
    'replace updates subject + attachments',
    detail != null &&
        detail.subject == 'P2 replaced' &&
        detail.attachments.length == 1,
  );
  final pending = raw.select(
    'SELECT operation FROM search_pending WHERE message_id = ?',
    ['p2-msg-1'],
  );
  expect(
    'search_pending index marker',
    pending.length == 1 && pending.first['operation'] == 'index',
    pending,
  );

  writer.updateMessageFlags('p2-msg-1', isRead: true);
  expect(
    'flags update',
    reader.getMessageDetail('p2-msg-1')?.isRead == true,
  );

  writer.setSyncCursor(account.id, 'p2-cursor-42');
  expect('sync cursor', writer.getSyncCursor(account.id) == 'p2-cursor-42');
  writer.setFolderSyncState(account.id, 'p2-folder-1', 'state-x');
  expect(
    'folder sync state',
    writer.getFolderSyncState(account.id, 'p2-folder-1') == 'state-x',
  );

  final inbox = folders.firstWhere((f) => f.role == 'inbox');
  writer.moveMessageToFolderWithRemoteId('p2-msg-1', inbox.id);
  expect(
    'move replaces folder set',
    writer.getMessageFolderIds('p2-msg-1').join(',') == inbox.id,
  );

  writer.removeMessageFromFolder('p2-msg-1', inbox.id);
  expect(
    'remove last folder soft-deletes',
    reader.getMessageDetail('p2-msg-1') == null,
  );
  writer.addMessageToFolder('p2-msg-1', inbox.id);
  expect(
    'add folder revives',
    reader.getMessageDetail('p2-msg-1') != null,
  );

  writer.softDeleteMessage('p2-msg-1');
  final pending2 = raw.select(
    'SELECT operation FROM search_pending WHERE message_id = ?',
    ['p2-msg-1'],
  );
  expect(
    'soft delete queues remove',
    pending2.length == 1 && pending2.first['operation'] == 'remove',
  );

  raw.dispose();
  writer.close();
  reader.close();
  stdout.writeln(failures == 0 ? 'ALL PASS' : 'FAILURES=$failures');
  if (failures > 0) exitCode = 1;
}
