import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/gmail_provider.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/outlook_provider.dart';
import 'package:pebble/src/core/pending_remote.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

import 'outlook_sync_e2e_test.dart' show splitSchema;

class FakeImap implements ImapWriteProvider {
  final setFlagsCalls = <(String, int, bool?, bool?)>[];
  final moves = <(String, int, String, String?)>[];
  final deletes = <(String, int)>[];
  int moveResult = 999;

  @override
  Future<void> setFlags(String mailbox, int uid, {bool? isRead, bool? isStarred}) async {
    setFlagsCalls.add((mailbox, uid, isRead, isStarred));
  }

  @override
  Future<void> setFlagsBulk(String mailbox, List<int> uids, bool isRead) async {}

  @override
  Future<int> moveMessageWithDedup(String source, int uid, String dest, String? header) async {
    moves.add((source, uid, dest, header));
    return moveResult;
  }

  @override
  Future<void> deleteMessage(String mailbox, int uid) async {
    deletes.add((mailbox, uid));
  }
}

class FakeConnector implements MailConnector {
  FakeConnector({this.gmail, this.outlook, this.imap});
  final GmailProvider? gmail;
  final OutlookProvider? outlook;
  final ImapWriteProvider? imap;
  var released = 0;

  @override
  Future<GmailProvider> connectGmail(String accountId) async => gmail!;
  @override
  Future<OutlookProvider> connectOutlook(String accountId) async => outlook!;
  @override
  Future<ImapWriteProvider> connectImap(String accountId) async => imap!;
  @override
  Future<void> releaseImap(ImapWriteProvider provider) async => released++;
}

MailMessage makeMessage({
  String id = 'm1',
  String remoteId = 'r1',
  String accountId = 'acct',
}) => MailMessage(
  id: id,
  accountId: accountId,
  remoteId: remoteId,
  messageIdHeader: '<m1@x>',
  inReplyTo: null,
  referencesHeader: null,
  threadId: 't1',
  subject: 's',
  snippet: '',
  fromAddress: 'a@example.com',
  fromName: '',
  toList: const [],
  ccList: const [],
  bccList: const [],
  bodyText: '',
  bodyHtmlRaw: '',
  hasAttachments: false,
  isRead: false,
  isStarred: false,
  isDraft: false,
  date: 0,
  remoteVersion: null,
  isDeleted: false,
  deletedAt: null,
  createdAt: 0,
  updatedAt: 0,
);

void main() {
  late Directory dir;
  late PebbleStoreWriter store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_remote_test');
    final dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.execute(
      'INSERT INTO accounts (id, email, display_name, provider, created_at, updated_at) '
      "VALUES ('acct', 'a@example.com', 'A', 'gmail', 0, 0)",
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

  FolderRecord addFolder(String remoteId, String role, int sortOrder) {
    final folder = FolderRecord(
      id: 'folder-$remoteId',
      accountId: 'acct',
      remoteId: remoteId,
      name: remoteId,
      role: role,
      isSystem: true,
      sortOrder: sortOrder,
    );
    store.insertFolder(folder);
    return folder;
  }

  group('mutation helpers', () {
    test('already-absent detection and classification', () async {
      expect(remoteDeleteIsAlreadyAbsent(Exception('Failed (status 404): x')), isTrue);
      expect(remoteDeleteIsAlreadyAbsent(Exception('Message not found')), isTrue);
      expect(remoteDeleteIsAlreadyAbsent(Exception('status 500')), isFalse);
      await classifyRemoteDeleteResult(
        Future<void>.error(Exception('status 404')),
        true,
      );
      await expectLater(
        classifyRemoteDeleteResult(Future<void>.error(Exception('status 404')), false),
        throwsA(anything),
      );
    });
    test('queue helpers mark the op failed immediately', () {
      final message = makeMessage();
      final outcome = queuePendingRemoteOp(
        store,
        message,
        'archive',
        {'x': 1},
        'boom',
      );
      expect(outcome, RemoteMutationOutcome.queued);
      expect(remoteMutationAllowsLocalCommit(outcome), isFalse);
      final op = store.listPendingMailOps('acct').single;
      expect(op.status, PendingMailOpStatus.failed);
      expect(op.attempts, 1);
      expect(op.lastError, 'boom');
      final outcome2 = queuePendingRemoteOpForLocalCommit(
        store,
        message,
        'archive',
        null,
        'boom',
      );
      expect(outcome2, RemoteMutationOutcome.queuedLocalCommit);
      expect(remoteMutationAllowsLocalCommit(outcome2), isTrue);
      expect(queuedRemoteError('archive', 'boom'),
          'Remote archive failed and was queued for retry: boom');
    });
  });

  group('gmail dispatch', () {
    late List<http.Request> requests;
    late FakeConnector connector;

    GmailProvider gmailWith(int Function(http.Request) statusFor) {
      requests = [];
      final client = MockClient((request) async {
        requests.add(request);
        final status = statusFor(request);
        return http.Response(
          status == 200 ? '{}' : '{"error":{"message":"nope"}}',
          status,
        );
      });
      return GmailProvider('token', client: client);
    }

    test('update_flags derives UNREAD/STARRED label changes', () async {
      connector = FakeConnector(gmail: gmailWith((_) => 200));
      await replayRemoteMutation(
        connections: connector,
        store: store,
        providerType: 'gmail',
        message: makeMessage(),
        opType: 'update_flags',
        payload: {'is_read': true, 'is_starred': true},
      );
      final body = jsonDecode(requests.single.body) as Map<String, dynamic>;
      expect(body['addLabelIds'], ['STARRED']);
      expect(body['removeLabelIds'], ['UNREAD']);
    });

    test('archive defaults to removing INBOX', () async {
      connector = FakeConnector(gmail: gmailWith((_) => 200));
      await replayRemoteMutation(
        connections: connector,
        store: store,
        providerType: 'gmail',
        message: makeMessage(),
        opType: 'archive',
        payload: {},
      );
      final body = jsonDecode(requests.single.body) as Map<String, dynamic>;
      expect(body['removeLabelIds'], ['INBOX']);
      expect(body['addLabelIds'], isEmpty);
    });

    test('restore from trash untrashes; from elsewhere re-adds INBOX', () async {
      final trash = addFolder('TRASH', 'trash', 5);
      store.replaceSyncedMessage(makeMessage(), [trash.id], const []);
      connector = FakeConnector(gmail: gmailWith((_) => 200));
      await replayRemoteMutation(
        connections: connector,
        store: store,
        providerType: 'gmail',
        message: makeMessage(),
        opType: 'restore',
        payload: {},
      );
      expect(requests.single.url.path, endsWith('/untrash'));
    });

    test('permanent delete of an absent message counts as success', () async {
      connector = FakeConnector(gmail: gmailWith((_) => 404));
      final result = await replayRemoteMutation(
        connections: connector,
        store: store,
        providerType: 'gmail',
        message: makeMessage(),
        opType: 'delete_permanent',
        payload: {},
      );
      expect(result, isNull);
      await expectLater(
        replayRemoteMutation(
          connections: connector,
          store: store,
          providerType: 'gmail',
          message: makeMessage(),
          opType: 'delete',
          payload: {},
        ),
        throwsA(isA<GmailException>()),
      );
    });
  });

  group('outlook dispatch', () {
    FakeConnector outlookConnector(List<http.Request> requests) {
      final client = MockClient((request) async {
        requests.add(request);
        if (request.url.path.endsWith('/move')) {
          return http.Response('{"id":"om-new"}', 201);
        }
        return http.Response('{}', 200);
      });
      return FakeConnector(
        outlook: OutlookProvider('token', 'acct', client: client),
      );
    }

    test('archive moves and commits the new remote id locally', () async {
      addFolder('archive-remote', 'archive', 3);
      store.replaceSyncedMessage(makeMessage(remoteId: 'om1'), const [], const []);
      final requests = <http.Request>[];
      final result = await replayRemoteMutation(
        connections: outlookConnector(requests),
        store: store,
        providerType: 'outlook',
        message: makeMessage(remoteId: 'om1'),
        opType: 'archive',
        payload: {},
      );
      expect(result, isNull);
      expect(store.getMessage('m1')?.remoteId, 'om-new');
      final body = jsonDecode(requests.single.body) as Map<String, dynamic>;
      expect(body['destinationId'], 'archive-remote');
    });

    test('move_to_folder returns the new id without committing it', () async {
      addFolder('target-remote', 'inbox', 0);
      store.replaceSyncedMessage(makeMessage(remoteId: 'om1'), const [], const []);
      final requests = <http.Request>[];
      final result = await replayRemoteMutation(
        connections: outlookConnector(requests),
        store: store,
        providerType: 'outlook',
        message: makeMessage(remoteId: 'om1'),
        opType: 'move_to_folder',
        payload: {'target_folder_remote_id': 'target-remote'},
      );
      expect(result, 'om-new');
      expect(store.getMessage('m1')?.remoteId, 'om1');
    });
  });

  group('imap dispatch', () {
    test('update_flags resolves the folder from the payload', () async {
      final imap = FakeImap();
      final connector = FakeConnector(imap: imap);
      await replayRemoteMutation(
        connections: connector,
        store: store,
        providerType: 'imap',
        message: makeMessage(remoteId: '42'),
        opType: 'update_flags',
        payload: {'folder_remote_id': 'INBOX', 'is_read': true},
      );
      expect(imap.setFlagsCalls, [('INBOX', 42, true, null)]);
      expect(connector.released, 1);
    });

    test('delete moves to the trash folder; permanent deletes', () async {
      addFolder('INBOX', 'inbox', 0);
      addFolder('Trash', 'trash', 5);
      final inbox = store.listFoldersFull('acct').firstWhere((f) => f.role == 'inbox');
      store.replaceSyncedMessage(makeMessage(remoteId: '42'), [inbox.id], const []);
      final imap = FakeImap()..moveResult = 77;
      final connector = FakeConnector(imap: imap);
      final result = await replayRemoteMutation(
        connections: connector,
        store: store,
        providerType: 'imap',
        message: makeMessage(remoteId: '42'),
        opType: 'delete',
        payload: {},
      );
      expect(result, '77');
      expect(imap.moves.single.$3, 'Trash');
      final permanent = await replayRemoteMutation(
        connections: connector,
        store: store,
        providerType: 'imap',
        message: makeMessage(remoteId: '42'),
        opType: 'delete_permanent',
        payload: {'source_folder_remote_id': 'INBOX'},
      );
      expect(permanent, isNull);
      expect(imap.deletes, [('INBOX', 42)]);
    });

    test('pop3 mutations are local-only no-ops', () async {
      final connector = FakeConnector();
      final result = await replayRemoteMutation(
        connections: connector,
        store: store,
        providerType: 'pop3',
        message: makeMessage(),
        opType: 'archive',
        payload: {},
      );
      expect(result, isNull);
    });

    test('unknown op type is an internal error', () async {
      await expectLater(
        replayRemoteMutation(
          connections: FakeConnector(),
          store: store,
          providerType: 'gmail',
          message: makeMessage(),
          opType: 'bogus',
          payload: {},
        ),
        throwsA(
          isA<MailInternalError>().having(
            (e) => e.message,
            'message',
            'Unsupported pending mail op type: bogus',
          ),
        ),
      );
    });
  });
}
