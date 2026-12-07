import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/drafts.dart';
import 'package:pebble/src/core/gmail_provider.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/outlook_provider.dart';
import 'package:pebble/src/core/raw_message.dart';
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

class Fixture {
  late final Directory dir;
  late final String attachmentsDir;
  late final PebbleStoreWriter store;

  Future<void> setUp() async {
    dir = await Directory.systemTemp.createTemp('pebble_drafts_test');
    attachmentsDir = '${dir.path}/attachments';
    await Directory(attachmentsDir).create(recursive: true);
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
      "VALUES ('imap-acct', 'me@imap.example', 'Me Imap', 'imap', 1, 1), "
      "('gmail-acct', 'me@gmail.example', 'Me Gmail', 'gmail', 2, 2), "
      "('outlook-acct', 'me@outlook.example', 'Me Outlook', 'outlook', 3, 3)",
    );
    db.dispose();
    store = PebbleStoreWriter.open(dbPath);
    for (final accountId in ['imap-acct', 'gmail-acct', 'outlook-acct']) {
      store.insertFolder(FolderRecord(
        id: 'folder-drafts-$accountId',
        accountId: accountId,
        remoteId: 'DRAFTS',
        name: 'Drafts',
        role: 'drafts',
        sortOrder: 1,
      ));
    }
  }

  Future<void> tearDown() async {
    try {
      store.close();
    } catch (_) {}
    await dir.delete(recursive: true);
  }

  int rawCount(String sql) {
    final db = sqlite3.open('${dir.path}/pebble.db', mode: OpenMode.readOnly);
    final value = db.select(sql).first.values.first as int;
    db.dispose();
    return value;
  }
}

class FakeDraftOps implements RemoteDraftOperations {
  final List<String> calls = [];
  Object? createError;
  Object? updateError;
  Object? deleteError;
  String createdId = 'remote-new';
  DraftMessage? lastDraft;

  @override
  Future<String> createDraft(DraftMessage draft) async {
    calls.add('create');
    lastDraft = draft;
    if (createError != null) throw createError!;
    return createdId;
  }

  @override
  Future<void> updateDraft(String draftId, DraftMessage draft) async {
    calls.add('update:$draftId');
    lastDraft = draft;
    if (updateError != null) throw updateError!;
  }

  @override
  Future<void> deleteDraft(String draftId) async {
    calls.add('delete:$draftId');
    if (deleteError != null) throw deleteError!;
  }
}

void main() {
  late Fixture fx;
  setUp(() async {
    fx = Fixture();
    await fx.setUp();
  });
  tearDown(() => fx.tearDown());

  DraftMessage sampleDraft({List<String> attachments = const []}) => DraftMessage(
    to: const [EmailAddress(address: 'you@example.com')],
    subject: 'Draft subject',
    bodyText: 'Draft body text',
    attachmentPaths: attachments,
  );

  group('provenance', () {
    test('resolves none, remote-only, foreign and local cases', () {
      expect(resolveDraftProvenance(fx.store, 'imap-acct', null).localId, isNull);
      final remoteOnly = resolveDraftProvenance(fx.store, 'imap-acct', 'ghost');
      expect(remoteOnly.localId, isNull);
      expect(remoteOnly.remoteId, 'ghost');

      final localId = saveDraftLocally(
        fx.store, fx.attachmentsDir, 'imap-acct', sampleDraft(), null, null,
      );
      final resolved = resolveDraftProvenance(fx.store, 'imap-acct', localId);
      expect(resolved.localId, localId);
      expect(resolved.remoteId, isNull);
      expect(
        () => resolveDraftProvenance(fx.store, 'gmail-acct', localId),
        throwsA(isA<MailValidationError>()),
      );
    });
  });

  group('local drafts', () {
    test('save stages attachments in the drafts folder; replace cleans stale files', () async {
      final source = File('${fx.dir.path}/note.txt');
      await source.writeAsString('hello');
      final id = saveDraftLocally(
        fx.store, fx.attachmentsDir, 'imap-acct',
        sampleDraft(attachments: [source.path]), null, 'remote-1',
      );
      final stored = fx.store.getMessage(id)!;
      expect(stored.isDraft, isTrue);
      expect(stored.remoteId, 'remote-1');
      expect(stored.fromAddress, '');
      expect(fx.store.getMessageFolderIds(id), ['folder-drafts-imap-acct']);
      final records = fx.store.listAttachmentsByMessage(id);
      expect(records, hasLength(1));
      final stagedPath = records.single.localPath!;
      expect(File(stagedPath).existsSync(), isTrue);

      final id2 = saveDraftLocally(
        fx.store, fx.attachmentsDir, 'imap-acct', sampleDraft(), id, 'remote-1',
      );
      expect(id2, id);
      expect(fx.store.listAttachmentsByMessage(id), isEmpty);
      expect(File(stagedPath).existsSync(), isFalse);
      expect(fx.store.listLocalDrafts('imap-acct'), hasLength(1));
    });

    test('hard delete cascades attachments and queues search removal', () async {
      final source = File('${fx.dir.path}/a.bin');
      await source.writeAsBytes([1, 2]);
      final id = saveDraftLocally(
        fx.store, fx.attachmentsDir, 'imap-acct',
        sampleDraft(attachments: [source.path]), null, null,
      );
      deleteLocalDraft(fx.store, id);
      expect(fx.store.getMessage(id), isNull);
      expect(fx.rawCount('SELECT COUNT(*) FROM attachments'), 0);
      expect(
        fx.rawCount("SELECT COUNT(*) FROM search_pending WHERE message_id = '$id' AND operation = 'remove'"),
        greaterThan(0),
      );
    });

    test('link local draft to remote validates identity and state', () {
      final id = saveDraftLocally(
        fx.store, fx.attachmentsDir, 'imap-acct', sampleDraft(), null, null,
      );
      expect(
        () => fx.store.linkLocalDraftToRemote('imap-acct', id, ''),
        throwsA(isA<StateError>().having((e) => e.message, 'm', 'Missing remote draft identity')),
      );
      fx.store.linkLocalDraftToRemote('imap-acct', id, 'remote-7');
      expect(fx.store.getMessage(id)!.remoteId, 'remote-7');
      expect(
        () => fx.store.linkLocalDraftToRemote('gmail-acct', id, 'remote-8'),
        throwsA(isA<StateError>().having((e) => e.message, 'm', 'The local draft is no longer available')),
      );
    });
  });

  group('Gmail provider drafts', () {
    test('save, update and delete round trip', () async {
      final requests = <String>[];
      final client = MockClient((request) async {
        requests.add('${request.method} ${request.url.path}');
        if (request.method == 'POST') return http.Response('{"id": "gdraft1"}', 200);
        if (request.method == 'DELETE') return http.Response('', 404);
        return http.Response('{}', 200);
      });
      final provider = GmailProvider('token', client: client);
      final draft = sampleDraft()
        ..from = const EmailAddress(address: 'me@gmail.example');
      final id = await provider.saveDraft(draft);
      expect(id, 'gdraft1');
      await provider.updateDraft('gdraft1', draft);
      await provider.deleteDraft('gdraft1'); // 404 is success
      expect(requests, [
        'POST /gmail/v1/users/me/drafts',
        'PUT /gmail/v1/users/me/drafts/gdraft1',
        'DELETE /gmail/v1/users/me/drafts/gdraft1',
      ]);

      final failing = GmailProvider(
        'token',
        client: MockClient((_) async => http.Response('no', 500)),
      );
      await expectLater(
        failing.deleteDraft('x'),
        throwsA(isA<GmailException>().having(
          (e) => e.message, 'm', 'Failed to delete draft (status 500)',
        )),
      );
    });
  });

  group('Outlook provider drafts', () {
    test('save without attachments posts the draft message', () async {
      http.Request? captured;
      final provider = OutlookProvider(
        'token',
        'outlook-acct',
        client: MockClient((request) async {
          captured = request;
          return http.Response('{"id": "od1"}', 201);
        }),
      );
      final id = await provider.saveDraft(sampleDraft());
      expect(id, 'od1');
      final body = jsonDecode(captured!.body) as Map<String, dynamic>;
      expect(body['isDraft'], isTrue);
      expect((body['body'] as Map)['contentType'], 'Text');
    });

    test('save with a failing attachment upload deletes the created draft', () async {
      final log = <String>[];
      final provider = OutlookProvider(
        'token',
        'outlook-acct',
        client: MockClient((request) async {
          log.add('${request.method} ${request.url.path}');
          if (request.method == 'POST' && request.url.path.endsWith('/messages')) {
            return http.Response('{"id": "od2"}', 201);
          }
          if (request.method == 'POST') return http.Response('bad', 500);
          return http.Response('', 204);
        }),
      );
      final source = File('${fx.dir.path}/att.txt');
      await source.writeAsString('x');
      await expectLater(
        provider.saveDraft(sampleDraft(attachments: [source.path])),
        throwsA(isA<OutlookException>().having(
          (e) => e.message, 'm', startsWith('Failed to add draft attachment (status 500)'),
        )),
      );
      expect(log, contains('DELETE /v1.0/me/messages/od2'));
    });

    test('update uploads new attachments before deleting old ones', () async {
      final log = <String>[];
      final provider = OutlookProvider(
        'token',
        'outlook-acct',
        client: MockClient((request) async {
          final path = request.url.path;
          if (request.method == 'GET' && path.endsWith('/attachments')) {
            log.add('GET attachments');
            return http.Response(jsonEncode({
              'value': [
                {'id': 'old1', '@odata.type': '#microsoft.graph.fileAttachment'},
                {'id': 'item1', '@odata.type': '#microsoft.graph.itemAttachment'},
              ],
            }), 200);
          }
          if (request.method == 'PATCH') {
            log.add('PATCH');
            return http.Response('{}', 200);
          }
          if (request.method == 'POST') {
            log.add('POST upload');
            return http.Response('{"id": "new1"}', 201);
          }
          if (request.method == 'DELETE') {
            log.add('DELETE ${path.split('/').last}');
            return http.Response('', 204);
          }
          return http.Response('', 200);
        }),
      );
      final source = File('${fx.dir.path}/new.txt');
      await source.writeAsString('n');
      await provider.updateDraft('od3', sampleDraft(attachments: [source.path]));
      expect(log, ['PATCH', 'GET attachments', 'POST upload', 'DELETE old1']);
    });

    test('update upload failure rolls back new uploads and keeps old ones', () async {
      final log = <String>[];
      var uploads = 0;
      final provider = OutlookProvider(
        'token',
        'outlook-acct',
        client: MockClient((request) async {
          final path = request.url.path;
          if (request.method == 'GET') {
            return http.Response(jsonEncode({
              'value': [
                {'id': 'old1', '@odata.type': '#microsoft.graph.fileAttachment'},
              ],
            }), 200);
          }
          if (request.method == 'PATCH') return http.Response('{}', 200);
          if (request.method == 'POST') {
            uploads += 1;
            if (uploads == 1) return http.Response('{"id": "new1"}', 201);
            return http.Response('bad', 500);
          }
          if (request.method == 'DELETE') {
            log.add('DELETE ${path.split('/').last}');
            return http.Response('', 204);
          }
          return http.Response('', 200);
        }),
      );
      final a = File('${fx.dir.path}/a.txt');
      await a.writeAsString('a');
      final b = File('${fx.dir.path}/b.txt');
      await b.writeAsString('b');
      await expectLater(
        provider.updateDraft('od4', sampleDraft(attachments: [a.path, b.path])),
        throwsA(isA<OutlookException>()),
      );
      expect(log, ['DELETE new1']);
    });
  });

  group('DraftService flows', () {
    DraftService service(FakeDraftOps ops, {bool factoryFails = false}) {
      return DraftService(
        store: fx.store,
        attachmentsDir: fx.attachmentsDir,
        prepareOAuthTransport: (account) async {
          if (factoryFails) throw StateError('no oauth');
          return (ops, account.senderIdentity());
        },
      );
    }

    test('imap accounts save locally without touching the factory', () async {
      final ops = FakeDraftOps();
      final id = await service(ops).saveDraft('imap-acct', sampleDraft());
      expect(ops.calls, isEmpty);
      expect(fx.store.getMessage(id)!.isDraft, isTrue);
      expect(fx.store.getMessage(id)!.fromAddress, 'me@imap.example');
    });

    test('gmail save falls back locally when identity prep fails', () async {
      final ops = FakeDraftOps();
      final id = await service(ops, factoryFails: true).saveDraft('gmail-acct', sampleDraft());
      expect(ops.calls, isEmpty);
      expect(fx.store.getMessage(id), isNotNull);
    });

    test('gmail save goes remote-first and deletes the local fallback', () async {
      final ops = FakeDraftOps()..createdId = 'remote-42';
      final localId = saveDraftLocally(
        fx.store, fx.attachmentsDir, 'gmail-acct', sampleDraft(), null, null,
      );
      final result = await service(ops).saveDraft(
        'gmail-acct', sampleDraft(), existingDraftId: localId,
      );
      expect(result, 'remote-42');
      expect(ops.calls, ['create']);
      expect(fx.store.getMessage(localId), isNull);
    });

    test('gmail save falls back locally when the remote save fails', () async {
      final ops = FakeDraftOps()..createError = StateError('offline');
      final result = await service(ops).saveDraft('gmail-acct', sampleDraft());
      expect(ops.calls, ['create']);
      final stored = fx.store.getMessage(result)!;
      expect(stored.isDraft, isTrue);
      expect(stored.remoteId, '');
    });

    test('retaining save links the remote id onto the local copy', () async {
      final ops = FakeDraftOps()..createdId = 'remote-9';
      final localId = await service(ops).saveDraftRetainingLocalCopy('gmail-acct', sampleDraft());
      expect(ops.calls, ['create']);
      expect(fx.store.getMessage(localId)!.remoteId, 'remote-9');
    });

    test('retaining save survives a remote failure', () async {
      final ops = FakeDraftOps()..createError = StateError('offline');
      final localId = await service(ops).saveDraftRetainingLocalCopy('gmail-acct', sampleDraft());
      expect(fx.store.getMessage(localId)!.remoteId, '');
    });

    test('delete removes remote first, then local; remote failure aborts', () async {
      final ops = FakeDraftOps();
      final localId = saveDraftLocally(
        fx.store, fx.attachmentsDir, 'gmail-acct', sampleDraft(), null, 'remote-5',
      );
      await service(ops).deleteDraft('gmail-acct', localId);
      expect(ops.calls, ['delete:remote-5']);
      expect(fx.store.getMessage(localId), isNull);

      final localId2 = saveDraftLocally(
        fx.store, fx.attachmentsDir, 'gmail-acct', sampleDraft(), null, 'remote-6',
      );
      ops.deleteError = StateError('offline');
      await expectLater(
        service(ops).deleteDraft('gmail-acct', localId2),
        throwsA(isA<StateError>()),
      );
      expect(fx.store.getMessage(localId2), isNotNull);
    });
  });
}
