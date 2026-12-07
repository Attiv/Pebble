import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/attachments.dart';
import 'package:pebble/src/core/compose.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

import 'outlook_sync_e2e_test.dart' show splitSchema;

class FakeTransport implements PreparedSendTransport {
  Object? error;
  OutgoingMessage? seen;
  @override
  Future<void> send(OutgoingMessage outgoing) async {
    seen = outgoing;
    final e = error;
    if (e != null) throw e;
  }
}

void main() {
  late Directory dir;
  late PebbleStoreWriter store;
  late String attachmentsDir;
  late String dbPath;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_compose_test');
    attachmentsDir = '${dir.path}/attachments';
    await Directory(attachmentsDir).create(recursive: true);
    dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.execute(
      'INSERT INTO accounts (id, email, display_name, provider, created_at, updated_at) '
      "VALUES ('acct', 'me@example.com', 'Me', 'imap', 0, 0)",
    );
    db.dispose();
    store = PebbleStoreWriter.open(dbPath);
  });

  tearDown(() async {
    store.close();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  AccountSummary account(String provider) => AccountSummary(
    id: 'acct',
    email: 'me@example.com',
    displayName: 'Me',
    provider: provider,
  );

  OutgoingMessage outgoing() => OutgoingMessage(
    from: const EmailAddress(name: 'Me', address: 'me@example.com'),
    to: const [EmailAddress(address: 'you@example.com')],
    subject: 'Hi',
    bodyText: 'Hello body',
  );

  group('filename sanitizing', () {
    test('sanitizeStoredFilename follows filename.rs', () {
      expect(sanitizeStoredFilename('a/b\\c.txt'), 'c.txt');
      expect(sanitizeStoredFilename('..'), 'attachment');
      expect(sanitizeStoredFilename('.'), 'attachment');
      expect(sanitizeStoredFilename('CON.txt'), 'attachment');
      expect(sanitizeStoredFilename('a..b.txt'), 'a.b.txt');
      expect(sanitizeStoredFilename('  report?.pdf '), 'report_.pdf');
      expect(sanitizeStoredFilename('plain.txt'), 'plain.txt');
    });
    test('uniqueSavePath numbers collisions', () {
      expect(uniqueSavePath('/x/f.txt', 0), '/x/f.txt');
      expect(uniqueSavePath('/x/f.txt', 1), '/x/f (1).txt');
      expect(uniqueSavePath('/x/f.txt', 2), '/x/f (2).txt');
    });
  });

  group('staging', () {
    test('stageLocalAttachmentRecords copies and records', () async {
      final source = File('${dir.path}/my file?.bin');
      await source.writeAsBytes([1, 2, 3, 4]);
      final records = stageLocalAttachmentRecords(attachmentsDir, 'msg-1', [source.path]);
      expect(records, hasLength(1));
      final record = records.single;
      expect(record.filename, 'my file_.bin');
      expect(record.mimeType, 'application/octet-stream');
      expect(record.size, 4);
      expect(record.messageId, 'msg-1');
      expect(File(record.localPath!).readAsBytesSync(), [1, 2, 3, 4]);
      expect(record.localPath, contains('/msg-1/'));
    });
    test('missing source cleans up earlier staged files', () async {
      final source = File('${dir.path}/ok.bin');
      await source.writeAsBytes([9]);
      expect(
        () => stageLocalAttachmentRecords(
          attachmentsDir,
          'msg-2',
          [source.path, '${dir.path}/nope.bin'],
        ),
        throwsA(isA<AttachmentIoError>()),
      );
      final messageDir = Directory('$attachmentsDir/msg-2');
      final leftovers = messageDir.existsSync()
          ? messageDir.listSync(recursive: true).whereType<File>().toList()
          : const [];
      expect(leftovers, isEmpty);
    });
    test('compose staging round trip with path validation', () {
      final staged = stageComposeAttachmentBytes(attachmentsDir, '../evil?.txt', [5, 6]);
      expect(staged, contains('/compose_staging/'));
      expect(staged, endsWith('/evil_.txt'));
      expect(File(staged).readAsBytesSync(), [5, 6]);
      cleanupStagedComposeAttachmentPath(attachmentsDir, staged);
      expect(File(staged).existsSync(), isFalse);
      expect(
        () => cleanupStagedComposeAttachmentPath(attachmentsDir, '${dir.path}/random.txt'),
        throwsA(anything),
      );
    });
    test('exportDocument refuses profile-internal targets', () async {
      final profile = Directory('${dir.path}/profile');
      await profile.create();
      exportDocument(profile.path, '${dir.path}/out.bin', [1, 2]);
      expect(File('${dir.path}/out.bin').readAsBytesSync(), [1, 2]);
      expect(
        () => exportDocument(profile.path, '${profile.path}/in.bin', [1]),
        throwsA(isA<AttachmentValidationError>()),
      );
    });
    test('validateAttachmentPaths allows temp files only in allowed roots', () async {
      final temp = File('${Directory.systemTemp.path}/pebble_validate_ok.txt');
      await temp.writeAsString('x');
      final validated = validateAttachmentPaths([temp.path], attachmentsDir);
      expect(validated.single, temp.resolveSymbolicLinksSync());
      expect(
        () => validateAttachmentPaths(['/etc/hosts'], attachmentsDir),
        throwsA(isA<AttachmentIoError>()),
      );
      await temp.delete();
    });
  });

  group('durable send flow', () {
    test('prepare stages an outbox placeholder and in-progress send op', () {
      final prepared = prepareOutgoingSendLocally(store, attachmentsDir, account('imap'), outgoing());
      final folders = store.listFoldersFull('acct');
      final outbox = folders.firstWhere((f) => f.remoteId == '__local_outbox__');
      final sent = folders.firstWhere((f) => f.remoteId == '__local_sent__');
      expect(outbox.name, 'Outbox');
      expect(outbox.role, isNull);
      expect(sent.role, 'sent');
      expect(store.getMessageFolderIds(prepared.message.id), [outbox.id]);
      final op = store.listPendingMailOps('acct').single;
      expect(op.id, prepared.opId);
      expect(op.opType, 'send');
      expect(op.status, PendingMailOpStatus.inProgress);
      final payload = jsonDecode(op.payloadJson) as Map<String, dynamic>;
      expect(payload['op'], 'send');
      final inner = payload['payload'] as Map<String, dynamic>;
      expect(inner['local_finalize'], 'move_to_sent');
      expect(inner['sent_folder_id'], sent.id);
      expect(prepared.message.remoteId, startsWith('local-outbox-'));
      expect(prepared.message.messageIdHeader, endsWith('@pebble.local>'));
    });

    test('gmail accounts prepare a delete-placeholder finalize', () {
      final prepared = prepareOutgoingSendLocally(store, attachmentsDir, account('gmail'), outgoing());
      expect(prepared.deletePlaceholderAfterSend, isTrue);
      expect(prepared.sentFolderId, isNull);
      final payload = jsonDecode(store.listPendingMailOps('acct').single.payloadJson) as Map<String, dynamic>;
      expect((payload['payload'] as Map)['local_finalize'], 'delete_placeholder');
    });

    test('successful smtp-style send moves the placeholder to Sent', () async {
      final transport = FakeTransport();
      final report = await sendOutgoingMessage(store, attachmentsDir, account('imap'), outgoing(), transport);
      expect(report.disposition, SendDisposition.sent);
      expect(transport.seen?.subject, 'Hi');
      final folders = store.listFoldersFull('acct');
      final sent = folders.firstWhere((f) => f.remoteId == '__local_sent__');
      expect(store.getMessageFolderIds(report.messageId), [sent.id]);
      final op = store.listPendingMailOps('acct').single;
      expect(op.status, PendingMailOpStatus.done);
    });

    test('successful gmail-style send deletes the placeholder', () async {
      final report = await sendOutgoingMessage(store, attachmentsDir, account('gmail'), outgoing(), FakeTransport());
      expect(report.disposition, SendDisposition.sent);
      expect(store.getMessage(report.messageId), isNull);
      expect(store.listPendingMailOps('acct'), isEmpty);
    });

    test('network failure stops the op as outcome unknown', () async {
      final transport = FakeTransport()..error = SendNetworkError('connection closed after DATA');
      final report = await sendOutgoingMessage(store, attachmentsDir, account('imap'), outgoing(), transport);
      expect(report.disposition, SendDisposition.outcomeUnknown);
      final op = store.listPendingMailOps('acct').single;
      expect(op.status, PendingMailOpStatus.failed);
      expect(op.attempts, maxPendingMailOpAttempts);
      expect(op.lastError, startsWith('Remote send outcome is unknown:'));
      expect(store.getMessage(report.messageId), isNotNull);
    });

    test('definite failure discards the placeholder and rethrows', () async {
      final transport = FakeTransport()..error = StateError('550 rejected');
      await expectLater(
        sendOutgoingMessage(store, attachmentsDir, account('imap'), outgoing(), transport),
        throwsA(isA<StateError>()),
      );
      expect(store.listPendingMailOps('acct'), isEmpty);
      final check = sqlite3.open(dbPath, mode: OpenMode.readOnly);
      final count = check.select('SELECT COUNT(*) AS c FROM messages').first['c'];
      check.dispose();
      expect(count, 0);
    });
  });
}
