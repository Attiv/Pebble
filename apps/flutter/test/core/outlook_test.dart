import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/folder_roles.dart';
import 'package:pebble/src/core/outlook_provider.dart';
import 'package:pebble/src/core/outlook_sync.dart';

Map<String, dynamic> completeMessage(String id, {String subject = 'Hi'}) => {
  'id': id,
  'subject': subject,
  'bodyPreview': 'preview text',
  'body': {'contentType': 'text', 'content': 'body text'},
  'from': {
    'emailAddress': {'name': 'Alice', 'address': 'alice@example.com'},
  },
  'toRecipients': [
    {
      'emailAddress': {'name': 'Bob', 'address': 'bob@example.com'},
    },
  ],
  'ccRecipients': <dynamic>[],
  'isRead': false,
  'flag': {'flagStatus': 'notFlagged'},
  'isDraft': false,
  'receivedDateTime': '2024-01-15T10:30:00Z',
  'internetMessageId': '<$id@example.com>',
  'conversationId': 'conv-$id',
  'hasAttachments': false,
  'categories': <dynamic>[],
};

void main() {
  group('validateGraphContinuationUrl', () {
    test('accepts a Graph delta link', () {
      const url =
          'https://graph.microsoft.com/v1.0/me/mailFolders/f1/messages/delta?\$deltatoken=abc';
      expect(validateGraphContinuationUrl(url), url);
    });
    test('rejects http, other hosts, credentials, ports and other paths', () {
      for (final url in [
        'http://graph.microsoft.com/v1.0/me/mailFolders',
        'https://evil.example.com/v1.0/me/mailFolders',
        'https://user@graph.microsoft.com/v1.0/me/mailFolders',
        'https://graph.microsoft.com:8443/v1.0/me/mailFolders',
        'https://graph.microsoft.com/v1.0/users/u1/messages',
      ]) {
        expect(
          () => validateGraphContinuationUrl(url),
          throwsA(isA<OutlookException>()),
          reason: url,
        );
      }
    });
  });

  group('parseGraphDatetime', () {
    test('parses Zulu timestamps with and without fractions', () {
      expect(parseGraphDatetime('2024-01-15T10:30:00Z'), 1705314600);
      expect(parseGraphDatetime('2024-01-15T10:30:00.987Z'), 1705314600);
    });
    test('rejects malformed values', () {
      expect(parseGraphDatetime('not a date'), isNull);
      expect(parseGraphDatetime('2024-01-15'), isNull);
      expect(parseGraphDatetime('2024-01-15T10:30Z'), isNull);
    });
  });

  group('base64StandardDecodeOutlook', () {
    test('decodes canonical values', () {
      expect(base64StandardDecodeOutlook('aGVsbG8='), utf8.encode('hello'));
      expect(base64StandardDecodeOutlook('YQ=='), utf8.encode('a'));
      expect(base64StandardDecodeOutlook('YWI='), utf8.encode('ab'));
      expect(base64StandardDecodeOutlook('YWJj'), utf8.encode('abc'));
      expect(base64StandardDecodeOutlook(''), isEmpty);
    });
    test('rejects bad length, bad alphabet, bad padding, trailing bits', () {
      for (final input in ['aGVsbG8', 'aGVsbG*=', 'Y===', 'YQ=A', 'ab==']) {
        expect(
          () => base64StandardDecodeOutlook(input),
          throwsA(isA<OutlookException>()),
          reason: input,
        );
      }
    });
  });

  group('delta cursor state', () {
    test('serializes as JSON keyed by folder remote id and parses back', () {
      const link = 'https://graph.microsoft.com/v1.0/me/x?\$deltatoken=t';
      final state = serializeOutlookDeltaCursor('f-inbox', link);
      expect(state, jsonEncode({'outlook_delta:f-inbox': link}));
      expect(parseOutlookDeltaCursor('f-inbox', state), link);
      expect(parseOutlookDeltaCursor('f-other', state), isNull);
    });
    test('parses the bare-URL legacy form and rejects empties', () {
      const link = 'https://graph.microsoft.com/v1.0/me/x?\$deltatoken=t';
      expect(parseOutlookDeltaCursor('f-inbox', link), link);
      expect(parseOutlookDeltaCursor('f-inbox', null), isNull);
      expect(parseOutlookDeltaCursor('f-inbox', '  '), isNull);
      expect(parseOutlookDeltaCursor('f-inbox', '{"other": 1}'), isNull);
    });
    test('cursor only advances with zero failures', () {
      expect(canAdvanceOutlookDeltaCursor(0), isTrue);
      expect(canAdvanceOutlookDeltaCursor(2), isFalse);
    });
  });

  group('folder mapping', () {
    test('hides outbox and conversation history by name or well-known name', () {
      expect(shouldHideOutlookFolder('Outbox', null), isTrue);
      expect(shouldHideOutlookFolder(null, 'outbox'), isTrue);
      expect(shouldHideOutlookFolder('发件箱', null), isTrue);
      expect(shouldHideOutlookFolder('Conversation History', null), isTrue);
      expect(shouldHideOutlookFolder(null, 'conversationhistory'), isTrue);
      expect(shouldHideOutlookFolder('Inbox', 'inbox'), isFalse);
    });
    test('well-known names win, display names fall back to detection', () {
      final sent = graphFolderToFolder({
        'id': 'f1',
        'displayName': 'Whatever',
        'wellKnownName': 'sentitems',
      }, 'acct');
      expect(sent.role, 'sent');
      expect(sent.sortOrder, 2);
      expect(sent.isSystem, isTrue);
      final drafts = graphFolderToFolder({
        'id': 'f2',
        'displayName': 'My Drafts',
      }, 'acct');
      expect(drafts.role, 'drafts');
      final plain = graphFolderToFolder({
        'id': 'f3',
        'displayName': 'Projects',
      }, 'acct');
      expect(plain.role, isNull);
      expect(plain.sortOrder, 100);
      expect(plain.isSystem, isFalse);
    });
    test('detectFolderRole uses the leaf component', () {
      expect(detectFolderRole('收件箱'), 'inbox');
      expect(detectFolderRole('INBOX.Sent'), 'sent');
      expect(detectFolderRole('Projects/已删除'), 'trash');
      expect(detectFolderRole('Junk Email'), 'spam');
      expect(folderRoleSortOrder('trash'), 5);
      expect(folderRoleSortOrder(null), 100);
    });
  });

  group('graph message conversion', () {
    test('complete-fields check requires every selected field', () {
      expect(graphMessageHasCompleteFields(completeMessage('m1')), isTrue);
      final missingBody = completeMessage('m1')..remove('body');
      expect(graphMessageHasCompleteFields(missingBody), isFalse);
      final partialBody = completeMessage('m1');
      partialBody['body'] = {'contentType': 'text'};
      expect(graphMessageHasCompleteFields(partialBody), isFalse);
      final partialFrom = completeMessage('m1');
      partialFrom['from'] = {
        'emailAddress': {'name': 'Alice'},
      };
      expect(graphMessageHasCompleteFields(partialFrom), isFalse);
      final nullBody = completeMessage('m1');
      nullBody['body'] = null;
      expect(graphMessageHasCompleteFields(nullBody), isTrue);
    });
    test('converts fields, html body, flag and conversation id', () {
      final gm = completeMessage('m1');
      gm['body'] = {'contentType': 'HTML', 'content': '<p>hi</p>'};
      gm['flag'] = {'flagStatus': 'flagged'};
      gm['isRead'] = true;
      final msg = graphMessageToMessage(gm, 'acct');
      expect(msg.remoteId, 'm1');
      expect(msg.bodyHtmlRaw, '<p>hi</p>');
      expect(msg.bodyText, '');
      expect(msg.isStarred, isTrue);
      expect(msg.isRead, isTrue);
      expect(msg.threadId, 'conv-m1');
      expect(msg.messageIdHeader, '<m1@example.com>');
      expect(msg.date, 1705314600);
      expect(msg.fromName, 'Alice');
      expect(msg.fromAddress, 'alice@example.com');
      expect(msg.toList.single.address, 'bob@example.com');
      expect(msg.snippet, 'preview text');
    });
  });

  group('resolveOutlookDeltaPage', () {
    test('tombstones become deletions', () async {
      final page = await resolveOutlookDeltaPage({
        'value': [
          {
            'id': 'gone',
            '@removed': {'reason': 'deleted'},
          },
          completeMessage('kept'),
        ],
        '@odata.deltaLink':
            'https://graph.microsoft.com/v1.0/me/x?\$deltatoken=t',
      }, 'acct', (_) async => null);
      expect(page.deletedRemoteIds, ['gone']);
      expect(page.messages.single.remoteId, 'kept');
      expect(page.deltaLink, contains('deltatoken'));
    });
    test('incomplete messages are completed via fetch; vanished ones delete', () async {
      final incomplete = completeMessage('m2')..remove('body');
      final page = await resolveOutlookDeltaPage({
        'value': [incomplete, {'id': 'm3', 'subject': 'partial'}],
      }, 'acct', (remoteId) async {
        if (remoteId == 'm2') return completeMessage('m2');
        return null;
      });
      expect(page.messages.single.remoteId, 'm2');
      expect(page.deletedRemoteIds, ['m3']);
    });
    test('entries without an id are an error', () async {
      await expectLater(
        resolveOutlookDeltaPage({
          'value': [
            {'subject': 'no id'},
          ],
        }, 'acct', (_) async => null),
        throwsA(isA<OutlookException>()),
      );
    });
  });

  group('collectOutlookDeltaPages', () {
    OutlookDeltaPage page({
      List<String> ids = const [],
      String? next,
      String? delta,
    }) => OutlookDeltaPage(
      messages: [
        for (final id in ids) graphMessageToMessage(completeMessage(id), 'a'),
      ],
      deletedRemoteIds: const [],
      nextLink: next,
      deltaLink: delta,
    );

    test('follows next links until the delta link', () async {
      const next = 'https://graph.microsoft.com/v1.0/me/x?\$skiptoken=1';
      const delta = 'https://graph.microsoft.com/v1.0/me/x?\$deltatoken=2';
      final batch = await collectOutlookDeltaPages('f', null, (folderId, cursor) async {
        if (cursor == null) return page(ids: ['a'], next: next);
        expect(cursor, next);
        return page(ids: ['b'], delta: delta);
      });
      expect(batch.messages.map((m) => m.remoteId), ['a', 'b']);
      expect(batch.deltaLink, delta);
    });
    test('rejects repeated continuation URLs', () async {
      const next = 'https://graph.microsoft.com/v1.0/me/x?\$skiptoken=1';
      await expectLater(
        collectOutlookDeltaPages('f', null, (_, cursor) async => page(next: next)),
        throwsA(isA<OutlookException>()),
      );
    });
    test('expiry recovery restarts without a cursor', () async {
      const delta = 'https://graph.microsoft.com/v1.0/me/x?\$deltatoken=9';
      var calls = 0;
      final (batch, recovered) = await collectOutlookDeltaPagesWithExpiryRecovery(
        'f',
        'https://graph.microsoft.com/v1.0/me/x?\$deltatoken=old',
        (folderId, cursor) async {
          calls++;
          if (cursor != null) {
            throw SyncCursorExpiredException('rejected');
          }
          return page(ids: ['fresh'], delta: delta);
        },
      );
      expect(recovered, isTrue);
      expect(calls, 2);
      expect(batch.messages.single.remoteId, 'fresh');
    });
    test('delta response errors map 410 and syncStateNotFound to expiry', () {
      expect(
        outlookDeltaResponseError(410, ''),
        isA<SyncCursorExpiredException>(),
      );
      expect(
        outlookDeltaResponseError(400, '{"error":{"code":"syncStateNotFound"}}'),
        isA<SyncCursorExpiredException>(),
      );
      expect(outlookDeltaResponseError(500, 'boom'), isA<OutlookException>());
    });
  });

  test('attachment items keep only file attachments with content', () {
    final data = graphAttachmentItemsToData([
      {
        'id': 'a1',
        '@odata.type': '#microsoft.graph.fileAttachment',
        'name': 'note.txt',
        'contentType': 'text/plain',
        'contentBytes': base64Encode(utf8.encode('file body')),
        'isInline': false,
      },
      {
        'id': 'a2',
        '@odata.type': '#microsoft.graph.itemAttachment',
        'name': 'nested',
      },
    ]);
    expect(data.length, 1);
    expect(data.single.meta.filename, 'note.txt');
    expect(utf8.decode(data.single.data), 'file body');
    expect(data.single.meta.size, 9);
  });
}
