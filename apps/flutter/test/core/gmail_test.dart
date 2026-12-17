import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/gmail_provider.dart';
import 'package:pebble/src/core/gmail_sync.dart';
import 'package:pebble/src/core/models.dart';

FolderRecord folder(String remoteId, String? role, int sortOrder, String name) =>
    FolderRecord(
      id: 'id-$remoteId',
      accountId: 'acct',
      remoteId: remoteId,
      name: name,
      role: role,
      sortOrder: sortOrder,
    );

void main() {
  group('buildSyncLabelIds', () {
    test('orders by role priority and excludes hidden/local', () {
      final ids = buildSyncLabelIds([
        folder('Label_Projects', null, 5, 'Projects'),
        folder('TRASH', 'trash', 0, 'Trash'),
        folder('INBOX', 'inbox', 0, 'Inbox'),
        folder('STARRED', null, 1, 'Starred'),
        folder('__local_archive__', 'archive', 3, 'Archive'),
        folder('SENT', 'sent', 0, 'Sent'),
      ]);
      expect(ids, ['INBOX', 'SENT', 'TRASH', 'Label_Projects']);
    });
  });

  group('history mutations', () {
    final entries = <Map<String, dynamic>>[
      {
        'labelsAdded': [
          {
            'message': {'id': 'm1'},
            'labelIds': ['UNREAD', 'INBOX'],
          },
        ],
        'labelsRemoved': [
          {
            'message': {'id': 'm2'},
            'labelIds': ['UNREAD'],
          },
        ],
      },
      {
        'labelsRemoved': [
          {
            'message': {'id': 'm1'},
            'labelIds': ['UNREAD'],
          },
        ],
        'labelsAdded': [
          {
            'message': {'id': 'm2'},
            'labelIds': ['STARRED'],
          },
        ],
      },
    ];

    test('last event wins per message+label', () {
      final mutations = gmailHistoryLabelMutations(entries);
      final byKey = {
        for (final m in mutations) '${m.remoteId}/${m.labelId}': m.action,
      };
      expect(byKey['m1/UNREAD'], GmailHistoryLabelAction.remove);
      expect(byKey['m1/INBOX'], GmailHistoryLabelAction.add);
      expect(byKey['m2/UNREAD'], GmailHistoryLabelAction.remove);
      expect(byKey['m2/STARRED'], GmailHistoryLabelAction.add);
    });

    test('flag changes derive from final label state', () {
      final changes = gmailHistoryFlagChanges(entries);
      final byId = {for (final c in changes) c.remoteId: c};
      expect(byId['m1']?.isRead, isTrue);
      expect(byId['m2']?.isRead, isTrue);
      expect(byId['m2']?.isStarred, isTrue);
    });
  });

  group('base64urlDecode', () {
    test('decodes unpadded url-safe data', () {
      final original = utf8.encode('Hello, Gmail! <>?');
      final encoded = base64Url.encode(original).replaceAll('=', '');
      expect(base64urlDecode(encoded), original);
    });
  });

  group('gmailErrorMessage', () {
    test('extracts message and reason from JSON error bodies', () {
      final body = jsonEncode({
        'error': {
          'message': 'Request had insufficient authentication scopes.',
          'details': [
            {'reason': 'ACCESS_TOKEN_SCOPE_INSUFFICIENT'},
          ],
        },
      });
      final message = gmailErrorMessage('get profile', 403, body);
      expect(message, contains('ACCESS_TOKEN_SCOPE_INSUFFICIENT'));
      expect(message, contains('status 403'));
    });
  });

  group('GmailProvider.fetchSyncMessage', () {
    test('converts a full message JSON', () async {
      final textBody = base64Url
          .encode(utf8.encode('Plain body here'))
          .replaceAll('=', '');
      final messageJson = {
        'id': 'gm1',
        'threadId': 'th1',
        'labelIds': ['INBOX', 'UNREAD'],
        'snippet': 'API snippet',
        'internalDate': '1420070400000',
        'payload': {
          'mimeType': 'multipart/mixed',
          'headers': [
            {'name': 'Subject', 'value': 'Hi there =?UTF-8?B?5Lit5paH?='},
            {'name': 'From', 'value': 'Alice <alice@example.com>'},
            {'name': 'To', 'value': 'Bob <bob@example.com>, carol@example.com'},
            {'name': 'Message-ID', 'value': '<m1@example.com>'},
          ],
          'parts': [
            {
              'mimeType': 'text/plain',
              'headers': <dynamic>[],
              'body': {'size': 15, 'data': textBody},
            },
            {
              'mimeType': 'application/pdf',
              'filename': 'doc.pdf',
              'headers': <dynamic>[],
              'body': {'size': 4, 'attachmentId': 'att1'},
            },
          ],
        },
      };
      final attachmentJson = {
        'data': base64Url.encode([1, 2, 3, 4]).replaceAll('=', ''),
      };
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/attachments/att1')) {
          return http.Response(jsonEncode(attachmentJson), 200);
        }
        return http.Response(jsonEncode(messageJson), 200);
      });
      final provider = GmailProvider('token', client: client);
      final fetched = await provider.fetchSyncMessage('gm1', 'acct');

      final message = fetched.message;
      expect(message.remoteId, 'gm1');
      expect(message.subject, 'Hi there 中文');
      expect(message.fromAddress, 'alice@example.com');
      expect(message.fromName, 'Alice');
      expect(message.toList.length, 2);
      expect(message.toList[1].address, 'carol@example.com');
      expect(message.messageIdHeader, '<m1@example.com>');
      expect(message.date, 1420070400);
      expect(message.isRead, isFalse);
      expect(message.isStarred, isFalse);
      expect(message.snippet, 'API snippet');
      expect(message.bodyText, 'Plain body here');
      expect(message.hasAttachments, isTrue);
      expect(fetched.visibleLabelIds, ['INBOX']);
      expect(fetched.attachments.length, 1);
      expect(fetched.attachments.first.meta.filename, 'doc.pdf');
      expect(fetched.attachments.first.data, [1, 2, 3, 4]);
    });
  });
}
