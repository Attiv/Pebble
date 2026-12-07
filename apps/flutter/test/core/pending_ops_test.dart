import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/pending.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

import 'outlook_sync_e2e_test.dart' show splitSchema;

class FixtureError implements Exception {
  FixtureError(this.message);
  final String message;
  @override
  String toString() => message;
}

void main() {
  late Directory dir;
  late PebbleStoreWriter store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_pending_test');
    final dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.execute(
      'INSERT INTO accounts (id, email, display_name, provider, created_at, updated_at) '
      "VALUES ('account', 'a@example.com', 'A', 'imap', 0, 0)",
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

  String insertOp(String messageId, String opType) => store.insertPendingMailOp(
    'account',
    messageId,
    opType,
    '{"payload":{"is_read":true}}',
  );

  PendingMailOp onlyOp() => store.listPendingMailOps('account').single;

  test('retry delay doubles and caps at one hour', () {
    expect(pendingMailRetryDelaySecs(1), 60);
    expect(pendingMailRetryDelaySecs(2), 120);
    expect(pendingMailRetryDelaySecs(3), 240);
    expect(pendingMailRetryDelaySecs(7), 3600);
    expect(pendingMailRetryDelaySecs(8), 3600);
  });

  test('move receipt is validated and survives reopen', () {
    final id = insertOp('message', 'archive');
    expect(pendingMoveRemoteId(onlyOp()), isNull);
    store.markPendingMailOpMoved(id, '884');
    final op = onlyOp();
    expect(pendingMoveRemoteId(op), '884');
    expect(pendingRemoteSucceeded(op), isTrue);
    final malformed = PendingMailOp(
      id: op.id,
      accountId: op.accountId,
      messageId: op.messageId,
      opType: op.opType,
      payloadJson: '{"remote_succeeded":true,"moved_remote_id":" "}',
      status: op.status,
      attempts: op.attempts,
      lastError: op.lastError,
      createdAt: op.createdAt,
      updatedAt: op.updatedAt,
      nextRetryAt: op.nextRetryAt,
    );
    expect(() => pendingMoveRemoteId(malformed), throwsA(isA<PendingValidationError>()));
    expect(pendingRemoteSucceeded(malformed), isTrue);
  });

  test('remote success without a destination id is a valid receipt', () {
    final id = insertOp('message', 'delete_permanent');
    expect(pendingRemoteSucceeded(onlyOp()), isFalse);
    store.markPendingMailOpRemoteSucceeded(id);
    final op = onlyOp();
    expect(pendingRemoteSucceeded(op), isTrue);
    expect(pendingMoveRemoteId(op), isNull);
  });

  test('queue helper wraps the standard envelope', () {
    final message = MailMessage(
      id: 'm1',
      accountId: 'account',
      remoteId: 'r-1',
      messageIdHeader: null,
      inReplyTo: null,
      referencesHeader: null,
      threadId: null,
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
    queuePendingMailOp(store, message, 'update_flags', {'is_read': true});
    final envelope = jsonDecode(onlyOp().payloadJson) as Map<String, dynamic>;
    expect(envelope['provider_account_id'], 'account');
    expect(envelope['remote_id'], 'r-1');
    expect(envelope['op'], 'update_flags');
    expect(envelope['payload'], {'is_read': true});
  });

  test('empty batch does not dispatch', () async {
    final pass = await processPendingMailOps(store, (op) async {
      throw StateError('must not dispatch');
    });
    expect(pass, PendingMailOpsPass(completed: 0, changed: false));
  });

  test('batch is bounded and persists in-progress before dispatch', () async {
    for (var i = 0; i < 21; i++) {
      insertOp('message-$i', 'update_flags');
    }
    var calls = 0;
    Future<void> replay(PendingMailOp op) async {
      final stored = store
          .listPendingMailOps('account')
          .firstWhere((row) => row.id == op.id);
      expect(stored.status, PendingMailOpStatus.inProgress);
      expect(stored.attempts, 0);
      expect(stored.payloadJson, op.payloadJson);
      calls++;
    }

    final first = await processPendingMailOps(store, replay);
    expect(first, PendingMailOpsPass(completed: 20, changed: true));
    final second = await processPendingMailOps(store, replay);
    expect(second, PendingMailOpsPass(completed: 1, changed: true));
    expect(calls, 21);
    expect(
      store.listPendingMailOps('account').every(
        (row) => row.status == PendingMailOpStatus.done && row.lastError == null,
      ),
      isTrue,
    );
  });

  test('retryable failure keeps backoff and is not redispatched early', () async {
    insertOp('message', 'update_flags');
    final before = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final pass = await processPendingMailOps(store, (op) async {
      throw FixtureError('fixture unavailable');
    });
    expect(pass, PendingMailOpsPass(completed: 0, changed: true));
    final row = onlyOp();
    expect(row.status, PendingMailOpStatus.failed);
    expect(row.attempts, 1);
    expect(row.lastError, 'fixture unavailable');
    final retryAt = row.nextRetryAt!;
    final after = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    expect(retryAt >= before + 60 && retryAt <= after + 60, isTrue);
    final idle = await processPendingMailOps(store, (op) async {
      throw StateError('must not dispatch');
    });
    expect(idle, PendingMailOpsPass(completed: 0, changed: false));
  });

  test('unsupported provider completes the op', () async {
    insertOp('message', 'update_flags');
    final pass = await processPendingMailOps(store, (op) async {
      throw UnsupportedProviderError('fixture unsupported');
    });
    expect(pass, PendingMailOpsPass(completed: 1, changed: true));
    final row = onlyOp();
    expect(row.status, PendingMailOpStatus.done);
    expect(row.attempts, 0);
    expect(row.lastError, isNull);
    expect(row.nextRetryAt, isNull);
  });

  test('unknown send outcome stops without automatic retries', () async {
    insertOp('message', 'send');
    final pass = await processPendingMailOps(store, (op) async {
      throw ReplayOutcomeUnknown(FixtureError('fixture interrupted'));
    });
    expect(pass, PendingMailOpsPass(completed: 0, changed: true));
    store.resetInProgressPendingMailOps();
    final row = store.listActivePendingMailOps(limit: 10).single;
    expect(row.status, PendingMailOpStatus.failed);
    expect(row.attempts, maxPendingMailOpAttempts);
    expect(
      row.lastError,
      'Remote send outcome is unknown: fixture interrupted. '
      'Check Sent before dismissing or sending again.',
    );
    expect(row.nextRetryAt, isNull);
    expect(store.listRetryablePendingMailOps(20), isEmpty);
  });

  test('sender identity block stops with its message', () async {
    insertOp('message', 'send');
    await processPendingMailOps(store, (op) async {
      throw ReplaySenderBlocked(FixtureError('fixture different mailbox'));
    });
    final row = onlyOp();
    expect(row.status, PendingMailOpStatus.failed);
    expect(row.attempts, maxPendingMailOpAttempts);
    expect(
      row.lastError,
      'Sender identity requires attention; no message was sent. '
      'fixture different mailbox',
    );
  });

  test('one retry failure does not block other queued operations', () async {
    insertOp('retry', 'update_flags');
    insertOp('success', 'update_flags');
    final pass = await processPendingMailOps(store, (op) async {
      if (op.messageId == 'retry') throw FixtureError('fixture unavailable');
    });
    expect(pass, PendingMailOpsPass(completed: 1, changed: true));
    final summary = store.pendingMailOpsSummary();
    expect(summary.failedCount, 1);
    expect(summary.totalActiveCount, 1);
    expect(store.dismissFailedPendingMailOps(), 1);
    expect(store.pendingMailOpsSummary().failedCount, 0);
  });

  test('startup recovery replays only safe interrupted operations', () async {
    final flags = insertOp('flags', 'update_flags');
    final knownSend = insertOp('known-send', 'send');
    final unknownSend = insertOp('unknown-send', 'send');
    for (final id in [flags, knownSend, unknownSend]) {
      store.markPendingMailOpInProgress(id);
    }
    store.markPendingMailOpRemoteSucceeded(knownSend);
    store.resetInProgressPendingMailOps();
    var calls = 0;
    final pass = await processPendingMailOps(store, (op) async {
      expect(op.id, isNot(unknownSend));
      if (op.id == knownSend) {
        final payload = jsonDecode(op.payloadJson) as Map<String, dynamic>;
        expect(payload['remote_succeeded'], isTrue);
      } else {
        expect(op.id, flags);
      }
      calls++;
    });
    expect(pass.completed, 2);
    expect(calls, 2);
    expect(store.pendingMailOpsSummary().failedCount, 1);
    final stopped = store
        .listPendingMailOps('account')
        .firstWhere((row) => row.id == unknownSend);
    expect(stopped.lastError, contains('Send outcome is unknown after interruption'));
  });

  test('send classification helpers', () async {
    expect(
      classifyRemoteSendError(FixtureError('x'), isNetwork: true),
      isA<ReplayOutcomeUnknown>(),
    );
    expect(
      classifyRemoteSendError(FixtureError('x'), isNetwork: false),
      isA<ReplayRetryable>(),
    );
    expect(
      () => classifyRemoteSendReceiptWrite(FixtureError('disk full')),
      throwsA(isA<ReplayOutcomeUnknown>()),
    );
    classifyRemoteSendReceiptWrite(null);
    await expectLater(
      replayPreparedSend(
        outgoingFromAddress: 'other@example.com',
        verifiedFromAddress: 'me@example.com',
        send: () async {},
        isNetworkError: (_) => false,
      ),
      throwsA(isA<ReplaySenderBlocked>()),
    );
    await expectLater(
      replayPreparedSend(
        outgoingFromAddress: 'ME@example.com',
        verifiedFromAddress: 'me@example.com',
        send: () async => throw FixtureError('connection closed after DATA'),
        isNetworkError: (_) => true,
      ),
      throwsA(isA<ReplayOutcomeUnknown>()),
    );
  });
}
