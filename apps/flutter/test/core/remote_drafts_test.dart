import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/gmail_provider.dart';
import 'package:pebble/src/core/outlook_provider.dart';
import 'package:pebble/src/core/raw_message.dart';
import 'package:pebble/src/core/remote_drafts.dart';

String base64UrlNoPad(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

void main() {
  group('remote draft primitives', () {
    test('opaque ids stay in one path segment', () {
      final url = childUrl('https://example.invalid/drafts/', 'id/with?query#fragment');
      expect(url.path, '/drafts/id%2Fwith%3Fquery%23fragment');
      expect(url.query, isEmpty);
      expect(url.fragment, isEmpty);
    });
    test('summary previews truncate with an ellipsis', () {
      final summary = remoteSummary('draft', '汉' * 2000, ['a' * 500, for (var i = 0; i < 19; i++) 'x@example.invalid']);
      expect(summary.subject.endsWith('…'), isTrue);
      expect(summary.subject.runes.length, 513);
      expect(summary.to, hasLength(10));
      expect(summary.to.first.endsWith('…'), isTrue);
    });
    test('remote id validation', () {
      for (final id in ['', '.', '..', 'bad\nheader', ' space']) {
        expect(() => validateRemoteId(id), throwsA(isA<MailValidationError>()), reason: id);
      }
      validateRemoteId('draft-123');
    });
    test('base64url decoding is strict', () {
      expect(decodeDraftBase64url('SGk'), utf8.encode('Hi'));
      expect(decodeDraftBase64url('SGk='), utf8.encode('Hi'));
      for (final value in ['a', 'A!AA', 'SG k', 'SGk\n', 'A===', 'AAAA+']) {
        expect(
          () => decodeDraftBase64url(value),
          throwsA(isA<MailValidationError>()),
          reason: value,
        );
      }
    });
    test('mime recovery preserves recipients, reply reference and attachments', () {
      final mime = utf8.encode(
        'To: to@example.invalid\r\nCc: cc@example.invalid\r\nBcc: hidden@example.invalid\r\n'
        'In-Reply-To: <reply@example.invalid>\r\nSubject: Copy\r\nMIME-Version: 1.0\r\n'
        'Content-Type: multipart/mixed; boundary=x\r\n\r\n--x\r\n'
        'Content-Type: text/plain; charset=utf-8\r\n\r\nBody\r\n--x\r\n'
        'Content-Type: application/pdf\r\nContent-Disposition: attachment; filename=report.pdf\r\n'
        'Content-Transfer-Encoding: base64\r\n\r\ncGRm\r\n--x--\r\n',
      );
      final snapshot = parseRemoteMime(Uint8List.fromList(mime));
      expect(snapshot.draft.to.single.address, 'to@example.invalid');
      expect(snapshot.draft.cc.single.address, 'cc@example.invalid');
      expect(snapshot.draft.bcc.single.address, 'hidden@example.invalid');
      expect(snapshot.draft.inReplyTo, contains('reply@example.invalid'));
      expect(snapshot.attachments.single.data, utf8.encode('pdf'));
      expect(snapshot.draft.attachmentPaths, isEmpty);
    });
  });

  group('gmail remote drafts', () {
    final rawMime = utf8.encode(
      'To: recipient@example.invalid\r\nBcc: private@example.invalid\r\nSubject: Remote\r\n\r\nBody',
    );
    GmailProvider providerReturning(Object? Function(Uri url) handler) {
      return GmailProvider(
        'token',
        client: MockClient((request) async {
          final result = handler(request.url);
          if (result == null) return http.Response('not found', 404);
          return http.Response(jsonEncode(result), 200);
        }),
      );
    }

    test('snapshot uses the draft container and refuses non-drafts', () async {
      Map<String, dynamic> envelope(String id, List<String> labels, String raw) => {
            'id': id,
            'message': {'id': 'different-message-id', 'labelIds': labels, 'raw': raw},
          };
      final ok = providerReturning(
        (url) => envelope('draft-id', ['DRAFT'], base64UrlNoPad(rawMime)),
      );
      final snapshot = await gmailRemoteDraftSnapshot(ok, 'draft-id');
      expect(snapshot.draft.bcc.single.address, 'private@example.invalid');
      expect(snapshot.draft.id, isNull);
      final wrongId = providerReturning(
        (url) => envelope('message-id', ['DRAFT'], base64UrlNoPad(rawMime)),
      );
      await expectLater(
        gmailRemoteDraftSnapshot(wrongId, 'draft-id'),
        throwsA(isA<MailValidationError>()),
      );
      final sent = providerReturning(
        (url) => envelope('draft-id', ['SENT'], base64UrlNoPad(rawMime)),
      );
      await expectLater(
        gmailRemoteDraftSnapshot(sent, 'draft-id'),
        throwsA(isA<MailValidationError>()),
      );
      final broken = providerReturning(
        (url) => envelope('draft-id', ['DRAFT'], 'broken!'),
      );
      await expectLater(
        gmailRemoteDraftSnapshot(broken, 'draft-id'),
        throwsA(isA<MailValidationError>()),
      );
    });

    test('page lists summaries and skips vanished drafts', () async {
      final provider = providerReturning((url) {
        if (url.path.endsWith('/drafts')) {
          return {
            'drafts': [
              {'id': 'd1'},
              {'id': 'gone'},
            ],
          };
        }
        if (url.path.endsWith('/drafts/gone')) return null;
        return {
          'id': 'd1',
          'message': {
            'id': 'm1',
            'labelIds': ['DRAFT'],
            'payload': {
              'headers': [
                {'name': 'Subject', 'value': 'Hello =?GB2312?B?1tDOxA==?='},
                {'name': 'To', 'value': 'a@example.invalid'},
              ],
            },
          },
        };
      });
      final page = await gmailRemoteDraftPage(provider, null);
      expect(page.drafts, hasLength(1));
      expect(page.drafts.single.subject, 'Hello 中文');
      expect(page.drafts.single.to, ['a@example.invalid']);
      expect(page.nextPage, isNull);
    });
  });

  group('outlook remote drafts', () {
    test('continuation keeps the complete url but stays on the drafts endpoint', () {
      final valid = outlookDraftPageUrl(null).replace(
        queryParameters: {
          ...outlookDraftPageUrl(null).queryParameters,
          r'$skip': '47',
        },
      );
      expect(outlookDraftPageUrl(valid.toString()), valid);
      final bad = [
        valid.toString().replaceAll('graph.microsoft.com', 'example.invalid'),
        valid.toString().replaceAll('/me/', '/users/foreign/'),
        valid.toString().replaceAll('/drafts/', '/inbox/'),
        '$valid&\$top=999',
        '$valid&\$expand=attachments',
        '$valid#fragment',
      ];
      for (final url in bad) {
        expect(
          () => outlookDraftPageUrl(url),
          throwsA(isA<MailValidationError>()),
          reason: url,
        );
      }
    });

    test('snapshot keeps envelope bcc and refuses changed versions', () async {
      final mime = utf8.encode('To: to@example.invalid\r\nSubject: No Bcc in MIME\r\n\r\nBody');
      OutlookProvider providerWith(List<String> changeKeys) {
        var confirmations = 0;
        return OutlookProvider(
          'token',
          'acct',
          client: MockClient((request) async {
            if (request.url.path.endsWith(r'$value')) {
              return http.Response.bytes(mime, 200);
            }
            final key = changeKeys[confirmations++];
            return http.Response(
              jsonEncode({
                'id': 'draft',
                'isDraft': true,
                'changeKey': key,
                'bccRecipients': [
                  {
                    'emailAddress': {'address': 'private@example.invalid'},
                  },
                ],
              }),
              200,
            );
          }),
        );
      }

      final snapshot = await outlookRemoteDraftSnapshot(providerWith(['v1', 'v1']), 'draft');
      expect(snapshot.draft.bcc.single.address, 'private@example.invalid');
      await expectLater(
        outlookRemoteDraftSnapshot(providerWith(['v1', 'v2']), 'draft'),
        throwsA(isA<MailValidationError>()),
      );
    });

    test('page filters non-drafts and validates ids', () async {
      final provider = OutlookProvider(
        'token',
        'acct',
        client: MockClient((request) async => http.Response(
              jsonEncode({
                'value': [
                  {
                    'id': 'd1',
                    'subject': 'Kept',
                    'isDraft': true,
                    'toRecipients': [
                      {
                        'emailAddress': {'address': 'a@example.invalid'},
                      },
                    ],
                  },
                  {'id': 'd2', 'subject': 'Sent', 'isDraft': false},
                ],
              }),
              200,
            )),
      );
      final page = await outlookRemoteDraftPage(provider, null);
      expect(page.drafts, hasLength(1));
      expect(page.drafts.single.subject, 'Kept');
      expect(page.drafts.single.to, ['a@example.invalid']);
    });
  });
}
