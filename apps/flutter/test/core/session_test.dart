import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/flags.dart';
import 'package:pebble/src/core/gmail_provider.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/outlook_provider.dart';
import 'package:pebble/src/core/pending.dart';
import 'package:pebble/src/core/pending_remote.dart';
import 'package:pebble/src/core/raw_message.dart';
import 'package:pebble/src/core/session.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

List<String> splitSchema(String sql) {
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in sql.split('\n')) {
    if (line.trimLeft().startsWith('--')) continue;
    buffer.writeln(line);
    final trimmed = line.trimRight();
    if (trimmed.toUpperCase().startsWith('CREATE TRIGGER')) inTrigger = true;
    if (trimmed.endsWith(';')) {
      if (inTrigger && !trimmed.toUpperCase().endsWith('END;')) continue;
      inTrigger = false;
      statements.add(buffer.toString());
      buffer.clear();
    }
  }
  final rest = buffer.toString().trim();
  if (rest.isNotEmpty) statements.add(rest);
  return statements;
}

MailMessage makeMessage(
  String id,
  String accountId,
  String remoteId, {
  bool isRead = false,
}) {
  return MailMessage(
    id: id,
    accountId: accountId,
    remoteId: remoteId,
    subject: 'Subject $id',
    snippet: 'snippet',
    fromAddress: 'sender@example.com',
    fromName: 'Sender',
    bodyText: 'body',
    bodyHtmlRaw: '',
    hasAttachments: false,
    isRead: isRead,
    isStarred: false,
    isDraft: false,
    date: 1000,
    isDeleted: false,
    createdAt: 1,
    updatedAt: 1,
  );
}

class FakeConnector extends MailConnector {
  GmailProvider? gmailProvider;
  Object? gmailError;

  @override
  Future<GmailProvider> connectGmail(String accountId) async {
    if (gmailError != null) throw gmailError!;
    return gmailProvider!;
  }

  @override
  Future<OutlookProvider> connectOutlook(String accountId) =>
      throw StateError('no outlook');

  @override
  Future<ImapWriteProvider> connectImap(String accountId) =>
      throw StateError('no imap');
}

GmailProvider okGmail() {
  return GmailProvider(
    'token',
    client: MockClient((request) async => http.Response('{}', 200)),
  );
}

class Fixture {
  late final Directory dir;
  late final PebbleStoreWriter store;
  final connector = FakeConnector();
  late final MailSession session;

  Future<void> setUp() async {
    dir = await Directory.systemTemp.createTemp('pebble_session_test');
    final dbPath = '${dir.path}/pebble.db';
    final db = sqlite3.open(dbPath);
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    for (final statement in splitSchema(schema)) {
      if (statement.trim().isEmpty) continue;
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.execute(
      'INSERT INTO accounts (id, email, display_name, provider, created_at, updated_at) '
      "VALUES ('pop-acct', 'me@pop.example', 'Me Pop', 'pop3', 1, 1), "
      "('gmail-acct', 'me@gmail.example', 'Me Gmail', 'gmail', 2, 2)",
    );
    db.dispose();
    store = PebbleStoreWriter.open(dbPath);
    void folder(String id, String accountId, String remoteId, String? role, int sort) {
      store.insertFolder(FolderRecord(
        id: id,
        accountId: accountId,
        remoteId: remoteId,
        name: id,
        role: role,
        sortOrder: sort,
      ));
    }

    folder('pop-inbox', 'pop-acct', 'INBOX', 'inbox', 0);
    folder('pop-archive', 'pop-acct', '__local_archive__', 'archive', 3);
    folder('pop-trash', 'pop-acct', '__local_trash__', 'trash', 5);
    folder('gmail-inbox', 'gmail-acct', 'INBOX', 'inbox', 0);
    folder('gmail-archive', 'gmail-acct', 'LabelArchive', 'archive', 3);
    folder('gmail-trash', 'gmail-acct', 'TRASH', 'trash', 5);
    folder('gmail-label', 'gmail-acct', 'LabelX', null, 10);
    session = MailSession(
      store: store,
      connector: connector,
      loadImapConfig: (id) async => throw StateError('no imap config'),
    );
  }

  Future<void> tearDown() async {
    try {
      store.close();
    } catch (_) {}
    await dir.delete(recursive: true);
  }
}

void main() {
  late Fixture fx;
  setUp(() async {
    fx = Fixture();
    await fx.setUp();
  });
  tearDown(() async => fx.tearDown());

  group('gmailMoveLabelDelta', () {
    test('inbox to label', () {
      final d = gmailMoveLabelDelta('INBOX', 'LabelX', null);
      expect(d.addLabels, ['LabelX']);
      expect(d.removeLabels, ['INBOX']);
    });
    test('label to label', () {
      final d = gmailMoveLabelDelta('LabelA', 'LabelB', null);
      expect(d.addLabels, ['LabelB']);
      expect(d.removeLabels, ['LabelA']);
    });
    test('label to spam', () {
      final d = gmailMoveLabelDelta('LabelA', 'SPAM', 'spam');
      expect(d.addLabels, ['SPAM']);
      expect(d.removeLabels, ['INBOX']);
    });
    test('unknown source falls back to removing INBOX', () {
      final d = gmailMoveLabelDelta(null, 'LabelX', null);
      expect(d.addLabels, ['LabelX']);
      expect(d.removeLabels, ['INBOX']);
    });
    test('archive only removes INBOX', () {
      final d = gmailMoveLabelDelta('LabelA', 'WHATEVER', 'archive');
      expect(d.addLabels, isEmpty);
      expect(d.removeLabels, ['INBOX']);
    });
  });

  group('validateRemoteTarget', () {
    test('pop3 is always local', () {
      final msg = makeMessage('m1', 'pop-acct', '');
      final source = fx.store.listFoldersFull('pop-acct').first;
      expect(validateRemoteTarget(msg, source, null, 'pop3'), isTrue);
    });
    test('gmail blank remote id is a validation error', () {
      final msg = makeMessage('m1', 'gmail-acct', '  ');
      final source = fx.store.listFoldersFull('gmail-acct').first;
      expect(
        () => validateRemoteTarget(msg, source, null, 'gmail'),
        throwsA(isA<MailValidationError>()),
      );
    });
    test('imap uid zero is a validation error', () {
      final msg = makeMessage('m1', 'gmail-acct', '0');
      final source = fx.store.listFoldersFull('gmail-acct').first;
      expect(
        () => validateRemoteTarget(msg, source, null, 'imap'),
        throwsA(isA<MailValidationError>()),
      );
    });
    test('local source folder is local-only', () {
      final msg = makeMessage('m1', 'gmail-acct', 'r1');
      final source = fx.store
          .listFoldersFull('pop-acct')
          .firstWhere((f) => f.id == 'pop-archive');
      expect(validateRemoteTarget(msg, source, null, 'gmail'), isTrue);
    });
  });

  group('scope resolution', () {
    test('default scope resolves the inbox membership', () {
      fx.store.insertMessage(makeMessage('m1', 'pop-acct', 'u1'), ['pop-inbox']);
      final (msg, folder, provider) = resolveMessageWriteScope(
        fx.store,
        const MessageWriteScope(accountId: 'pop-acct', messageId: 'm1'),
      );
      expect(msg.id, 'm1');
      expect(folder.id, 'pop-inbox');
      expect(provider, 'pop3');
    });
    test('message outside inbox is unavailable in the default scope', () {
      fx.store.insertMessage(makeMessage('m1', 'pop-acct', 'u1'), ['pop-archive']);
      expect(
        () => resolveMessageWriteScope(
          fx.store,
          const MessageWriteScope(accountId: 'pop-acct', messageId: 'm1'),
        ),
        throwsA(isA<MailValidationError>()),
      );
    });
    test('restore scope rejects a plain inbox message', () {
      fx.store.insertMessage(makeMessage('m1', 'pop-acct', 'u1'), ['pop-inbox']);
      expect(
        () => resolveMessageRestoreScope(
          fx.store,
          const MessageWriteScope(
            accountId: 'pop-acct',
            folderId: 'pop-inbox',
            messageId: 'm1',
          ),
        ),
        throwsA(isA<MailValidationError>()),
      );
    });
  });

  group('pop3 local flows', () {
    test('archive then restore via archiveOrRestore', () async {
      fx.store.insertMessage(makeMessage('m1', 'pop-acct', 'u1'), ['pop-inbox']);
      final archived = await fx.session.archiveOrRestore(
        const MessageWriteScope(accountId: 'pop-acct', messageId: 'm1'),
      );
      expect(archived.archived, isTrue);
      expect(archived.queued, isFalse);
      expect(fx.store.getMessageFolderIds('m1'), ['pop-archive']);
      final restored = await fx.session.archiveOrRestore(
        const MessageWriteScope(
          accountId: 'pop-acct',
          folderId: 'pop-archive',
          messageId: 'm1',
        ),
      );
      expect(restored.archived, isFalse);
      expect(fx.store.getMessageFolderIds('m1'), ['pop-inbox']);
    });
    test('delete moves to trash, delete from trash is permanent, restore works', () async {
      fx.store.insertMessage(makeMessage('m1', 'pop-acct', 'u1'), ['pop-inbox']);
      fx.store.insertMessage(makeMessage('m2', 'pop-acct', 'u2'), ['pop-inbox']);
      final deleted = await fx.session.deleteMessage(
        const MessageWriteScope(accountId: 'pop-acct', messageId: 'm1'),
      );
      expect(deleted.queued, isFalse);
      expect(fx.store.getMessageFolderIds('m1'), ['pop-trash']);
      final restored = await fx.session.restoreMessage(
        const MessageWriteScope(
          accountId: 'pop-acct',
          folderId: 'pop-trash',
          messageId: 'm1',
        ),
      );
      expect(restored.queued, isFalse);
      expect(fx.store.getMessageFolderIds('m1'), ['pop-inbox']);
      await fx.session.deleteMessage(
        const MessageWriteScope(accountId: 'pop-acct', messageId: 'm2'),
      );
      await fx.session.deleteMessage(
        const MessageWriteScope(
          accountId: 'pop-acct',
          folderId: 'pop-trash',
          messageId: 'm2',
        ),
      );
      expect(fx.store.getMessage('m2'), isNull);
    });
    test('moveToFolder moves membership locally', () async {
      fx.store.insertMessage(makeMessage('m1', 'pop-acct', 'u1'), ['pop-inbox']);
      final state = await fx.session.moveToFolder(
        const MessageWriteScope(accountId: 'pop-acct', messageId: 'm1'),
        'pop-archive',
      );
      expect(state.queued, isFalse);
      expect(fx.store.getMessageFolderIds('m1'), ['pop-archive']);
    });
  });

  group('gmail flag writes', () {
    test('applied writeback commits locally', () async {
      fx.connector.gmailProvider = okGmail();
      fx.store.insertMessage(makeMessage('g1', 'gmail-acct', 'gr1'), ['gmail-inbox']);
      final state = await fx.session.updateFlags(
        const MessageWriteScope(accountId: 'gmail-acct', messageId: 'g1'),
        isRead: true,
      );
      expect(state.queued, isFalse);
      expect(state.isRead, isTrue);
      expect(fx.store.getMessage('g1')!.isRead, isTrue);
      expect(fx.store.listRetryablePendingMailOps(20), isEmpty);
    });
    test('connect failure queues without a local commit', () async {
      fx.connector.gmailError = StateError('no token');
      fx.store.insertMessage(makeMessage('g1', 'gmail-acct', 'gr1'), ['gmail-inbox']);
      final state = await fx.session.updateFlags(
        const MessageWriteScope(accountId: 'gmail-acct', messageId: 'g1'),
        isRead: true,
      );
      expect(state.queued, isTrue);
      expect(fx.store.getMessage('g1')!.isRead, isFalse);
      // The queued op sits in backoff (next_retry_at in the future),
      // so it is not retryable yet; read it back directly.
      final db = sqlite3.open('${fx.dir.path}/pebble.db', mode: OpenMode.readOnly);
      final rows = db.select(
        "SELECT payload_json, status FROM pending_mail_ops WHERE op_type = 'update_flags'",
      );
      db.dispose();
      expect(rows, hasLength(1));
      expect(rows.single['payload_json'] as String, contains('UNREAD'));
      expect(rows.single['status'], 'failed');
    });
  });

  group('gmail archive queueing', () {
    test('remote failure queues and keeps the message in place', () async {
      fx.connector.gmailError = StateError('offline');
      fx.store.insertMessage(makeMessage('g1', 'gmail-acct', 'gr1'), ['gmail-inbox']);
      final state = await fx.session.archiveOrRestore(
        const MessageWriteScope(accountId: 'gmail-acct', messageId: 'g1'),
      );
      expect(state.queued, isTrue);
      expect(state.archived, isFalse);
      expect(fx.store.getMessageFolderIds('g1'), ['gmail-inbox']);
    });
  });

  group('retry pass', () {
    test('queued flag op replays and commits', () async {
      fx.connector.gmailProvider = okGmail();
      final msg = makeMessage('g1', 'gmail-acct', 'gr1');
      fx.store.insertMessage(msg, ['gmail-inbox']);
      queuePendingMailOp(fx.store, msg, 'update_flags', {
        'is_read': true,
        'folder_remote_id': 'INBOX',
      });
      final pass = await fx.session.retryMailMutations();
      expect(pass.completed, 1);
      expect(fx.store.getMessage('g1')!.isRead, isTrue);
      expect(fx.store.listRetryablePendingMailOps(20), isEmpty);
    });
    test('acknowledged send finalizes into the sent folder', () async {
      fx.store.insertFolder(const FolderRecord(
        id: 'pop-outbox',
        accountId: 'pop-acct',
        remoteId: '__local_outbox__',
        name: 'Outbox',
        sortOrder: 3,
      ));
      fx.store.insertFolder(const FolderRecord(
        id: 'pop-sent',
        accountId: 'pop-acct',
        remoteId: '__local_sent__',
        name: 'Sent',
        role: 'sent',
        sortOrder: 2,
      ));
      final msg = makeMessage('s1', 'pop-acct', 'local-outbox-s1', isRead: true);
      fx.store.insertMessage(msg, ['pop-outbox']);
      final opId = queuePendingMailOp(fx.store, msg, 'send', {
        'local_finalize': 'move_to_sent',
        'sent_folder_id': 'pop-sent',
      });
      // Unacknowledged sends are never finalized by the retry pass.
      final early = await fx.session.retryMailMutations();
      expect(early.completed, 0);
      expect(fx.store.getMessageFolderIds('s1'), ['pop-outbox']);
      fx.store.markPendingMailOpRemoteSucceeded(opId);
      final pass = await fx.session.retryMailMutations();
      expect(pass.completed, 1);
      expect(fx.store.getMessageFolderIds('s1'), ['pop-sent']);
    });
    test('acknowledged gmail send deletes the placeholder', () async {
      fx.store.insertFolder(const FolderRecord(
        id: 'gmail-outbox',
        accountId: 'gmail-acct',
        remoteId: '__local_outbox__',
        name: 'Outbox',
        sortOrder: 3,
      ));
      final msg = makeMessage('s2', 'gmail-acct', 'local-outbox-s2', isRead: true);
      fx.store.insertMessage(msg, ['gmail-outbox']);
      final opId = queuePendingMailOp(fx.store, msg, 'send', {
        'local_finalize': 'delete_placeholder',
      });
      fx.store.markPendingMailOpRemoteSucceeded(opId);
      final pass = await fx.session.retryMailMutations();
      expect(pass.completed, 1);
      expect(fx.store.getMessage('s2'), isNull);
    });
  });
}
