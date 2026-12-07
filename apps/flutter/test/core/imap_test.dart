import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/imap_reconcile.dart';
import 'package:pebble/src/core/imap_sync.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/store_write.dart';

FolderRemoteMessageState localState(
  String id,
  String remoteId, {
  bool isRead = false,
  bool isStarred = false,
  int updatedAt = 1000,
}) => FolderRemoteMessageState(
  id: id,
  remoteId: remoteId,
  isRead: isRead,
  isStarred: isStarred,
  updatedAt: updatedAt,
);

void main() {
  group('ImapConfig.fromJson', () {
    Map<String, dynamic> base(Map<String, dynamic> extra) => {
      'host': 'imap.example.com',
      'port': 993,
      'username': 'u@example.com',
      'password': 'secret',
      ...extra,
    };
    test('security variants and legacy use_tls', () {
      expect(ImapConfig.fromJson(base({'security': 'Tls'})).security, ImapSecurity.tls);
      expect(ImapConfig.fromJson(base({'security': 'starttls'})).security, ImapSecurity.startTls);
      expect(ImapConfig.fromJson(base({'security': 'Plain'})).security, ImapSecurity.plain);
      expect(ImapConfig.fromJson(base({'use_tls': false})).security, ImapSecurity.plain);
      expect(ImapConfig.fromJson(base({'use_tls': true})).security, ImapSecurity.tls);
      expect(ImapConfig.fromJson(base({})).security, ImapSecurity.tls);
    });
    test('proxy is optional', () {
      final withProxy = ImapConfig.fromJson(base({
        'proxy': {'host': '127.0.0.1', 'port': 7890},
      }));
      expect(withProxy.proxyHost, '127.0.0.1');
      expect(withProxy.proxyPort, 7890);
      expect(ImapConfig.fromJson(base({})).proxyHost, isNull);
    });
  });

  group('error classification', () {
    test('retryable connection errors', () {
      expect(isRetryableImapConnectionError(ImapMailException('Not connected')), isTrue);
      expect(isRetryableImapConnectionError('Connection reset by peer'), isTrue);
      expect(isRetryableImapConnectionError('read timed out'), isTrue);
      expect(isRetryableImapConnectionError('Invalid credentials'), isFalse);
    });
    test('expired token errors count as retryable', () {
      expect(isExpiredAccessTokenError('invalid_grant: token revoked'), isTrue);
      expect(isRetryableImapConnectionError('Access token has expired'), isTrue);
    });
    test('missing mailbox errors', () {
      expect(isMissingImapMailboxError('Mailbox does not exist'), isTrue);
      expect(isMissingImapMailboxError('NO No such mailbox'), isTrue);
      expect(isMissingImapMailboxError('connection reset'), isFalse);
    });
    test('token-shaped passwords and ID-command hosts', () {
      expect(looksLikeAccessToken('eyJhbGciOiJIUzI1NiJ9.payload.sig'), isTrue);
      expect(looksLikeAccessToken('app-password'), isFalse);
      expect(needsIdCommand('imap.163.com'), isTrue);
      expect(needsIdCommand('imap.qq.com'), isTrue);
      expect(needsIdCommand('imap.gmail.com'), isFalse);
    });
  });

  group('folder cursor', () {
    test('serializes with explicit nulls and parses back', () {
      final cursor = ImapFolderCursor(uidvalidity: 42, lastUid: 7);
      final state = serializeImapFolderCursor(cursor);
      expect(jsonDecode(state), {
        'uidvalidity': 42,
        'last_uid': 7,
        'highest_modseq': null,
      });
      final parsed = parseImapFolderCursor(state);
      expect(parsed.uidvalidity, 42);
      expect(parsed.lastUid, 7);
      expect(parsed.highestModseq, isNull);
      expect(parseImapFolderCursor(null).lastUid, isNull);
      expect(parseImapFolderCursor('not json').uidvalidity, isNull);
    });
    test('UIDVALIDITY change resets uid and modseq', () {
      final cursor = ImapFolderCursor(
        uidvalidity: 1,
        lastUid: 99,
        highestModseq: 55,
      );
      final prepared = prepareImapFolderCursorForStatus(cursor, 2, 60);
      expect(prepared.uidvalidity, 2);
      expect(prepared.lastUid, isNull);
      expect(prepared.highestModseq, isNull);
    });
    test('same UIDVALIDITY keeps uid and adopts modseq', () {
      final cursor = ImapFolderCursor(
        uidvalidity: 1,
        lastUid: 99,
        highestModseq: 55,
      );
      final prepared = prepareImapFolderCursorForStatus(cursor, 1, 60);
      expect(prepared.lastUid, 99);
      expect(prepared.highestModseq, 60);
    });
  });

  group('sync helpers', () {
    test('history page ranges page backwards', () {
      expect(historyPageRanges(0, 200), isEmpty);
      expect(historyPageRanges(5, 200), [(1, 5)]);
      expect(historyPageRanges(450, 200), [(251, 450), (51, 250), (1, 50)]);
      expect(historyPageRanges(200, 200), [(1, 200)]);
    });
    test('incremental fetch uids filter, sort and dedupe', () {
      expect(incrementalFetchUids(10, [12, 10, 11, 12, 9]), [11, 12]);
      expect(incrementalFetchUids(null, [3, 1]), [3, 1]);
      expect(shouldSearchIncrementalUids(5, null), isTrue);
      expect(shouldSearchIncrementalUids(5, 6), isTrue);
      expect(shouldSearchIncrementalUids(5, 5), isFalse);
    });
    test('folder selection and poll scope', () {
      FolderRecord folder(String remoteId, String? role) => FolderRecord(
        id: remoteId,
        accountId: 'a',
        remoteId: remoteId,
        name: remoteId,
        role: role,
      );
      expect(shouldIncludeDiscoveredImapFolder(folder('Work', null), null), isTrue);
      expect(shouldIncludeDiscoveredImapFolder(folder('Work', null), {'Work'}), isTrue);
      expect(shouldIncludeDiscoveredImapFolder(folder('Work', null), {'Other'}), isFalse);
      expect(shouldIncludeDiscoveredImapFolder(folder('INBOX', null), {'Other'}), isTrue);
      expect(shouldPollImapFolderForScope(folder('INBOX', 'inbox'), ImapPollScope.realtime), isTrue);
      expect(shouldPollImapFolderForScope(folder('Sent', 'sent'), ImapPollScope.realtime), isFalse);
      expect(shouldPollImapFolderForScope(folder('Sent', 'sent'), ImapPollScope.full), isTrue);
      expect(shouldPollImapFolderForScope(folder('__local_archive__', 'archive'), ImapPollScope.full), isFalse);
    });
    test('idle wait clamp', () {
      expect(recommendedIdleWaitSecs(10), 60);
      expect(recommendedIdleWaitSecs(900), 900);
      expect(recommendedIdleWaitSecs(3600), 1740);
    });
  });

  group('reconcile math', () {
    test('flag diff applies remote state, skipping recent local edits', () {
      final local = [
        localState('m1', '101', updatedAt: 1000),
        localState('m2', '102', isRead: true, updatedAt: 1000),
        localState('m3', '103', updatedAt: 4950), // edited 50s ago
        localState('m4', 'not-a-uid', updatedAt: 1000),
      ];
      final remote = <(int, bool, bool)>[
        (101, true, false),
        (102, true, true),
        (103, true, true),
      ];
      final changes = computeFlagDiff(local, remote, now: 5000);
      expect(changes, [
        (id: 'm1', isRead: true, isStarred: null),
        (id: 'm2', isRead: null, isStarred: true),
      ]);
    });
    test('deletion diff returns local ids missing on the server', () {
      final local = [
        localState('m1', '101'),
        localState('m2', '102'),
        localState('m3', 'x'),
      ];
      expect(detectDeletions(local, [101, 105]), ['m2']);
    });
    test('condstore skip requires a known, unchanged modseq', () {
      expect(canSkipReconcile(0, 0), isFalse);
      expect(canSkipReconcile(5, 5), isTrue);
      expect(canSkipReconcile(5, 6), isFalse);
    });
  });
}
