import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/mime_parser.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/snippet.dart';
import 'package:pebble/src/core/sync_common.dart';
import 'package:pebble/src/core/thread.dart';

Uint8List raw(String text) => Uint8List.fromList(utf8.encode(text));

MailMessage msg({
  String? mid,
  String? irt,
  String? refs,
}) => MailMessage(
  id: 'x',
  accountId: 'acct1',
  remoteId: '1',
  messageIdHeader: mid,
  inReplyTo: irt,
  referencesHeader: refs,
  subject: 'Test',
  snippet: '',
  fromAddress: 'a@b.com',
  fromName: 'A',
  bodyText: '',
  bodyHtmlRaw: '',
  hasAttachments: false,
  isRead: false,
  isStarred: false,
  isDraft: false,
  date: 0,
  isDeleted: false,
  createdAt: 0,
  updatedAt: 0,
);

void main() {
  group('normalizeSubject', () {
    test('strips prefixes recursively', () {
      expect(normalizeSubject('Re: Hello'), 'Hello');
      expect(normalizeSubject('RE: Hello'), 'Hello');
      expect(normalizeSubject('Fwd: Hello'), 'Hello');
      expect(normalizeSubject('Fw: Hello'), 'Hello');
      expect(normalizeSubject('Re: Re: Hello'), 'Hello');
      expect(normalizeSubject('Re: Fwd: Hello'), 'Hello');
      expect(normalizeSubject('回复: Hello'), 'Hello');
      expect(normalizeSubject('转发: Hello'), 'Hello');
      expect(normalizeSubject('Hello'), 'Hello');
      expect(normalizeSubject('  Hello  '), 'Hello');
    });
  });

  group('computeThreadId', () {
    test('new thread falls back to own message id', () {
      expect(
        computeThreadId(msg(mid: '<new@example.com>'), const {}),
        '<new@example.com>',
      );
    });
    test('reply uses in-reply-to mapping', () {
      expect(
        computeThreadId(
          msg(
            mid: '<reply@example.com>',
            irt: '<original@example.com>',
            refs: '<original@example.com>',
          ),
          const {'<original@example.com>': 'thread-abc'},
        ),
        'thread-abc',
      );
    });
    test('references checked last to first', () {
      expect(
        computeThreadId(
          msg(
            mid: '<reply2@example.com>',
            irt: '<nonexistent@example.com>',
            refs: '<root@example.com> <intermediate@example.com>',
          ),
          const {'<root@example.com>': 'thread-xyz'},
        ),
        'thread-xyz',
      );
    });
  });

  group('snippet', () {
    test('strips style blocks and css', () {
      final result = stripHtmlForSnippet(
        '<html><head><style>body, p { margin: 0; padding: 0; }</style></head>'
        '<body><p>Hello World</p></body></html>',
      );
      expect(result.contains('margin'), isFalse);
      expect(result.contains('Hello World'), isTrue);
    });
    test('decodes entities', () {
      expect(
        stripHtmlForSnippet('<p>A &amp; B &lt; C &gt; D</p>'),
        contains('A & B < C > D'),
      );
    });
    test('truncates at 200 chars with ellipsis', () {
      final snippet = makeSnippet('word ' * 50);
      expect(snippet.endsWith('...'), isTrue);
      expect(snippet.substring(0, snippet.length - 3).runes.length, 200);
    });
  });

  group('parseRawEmail', () {
    test('preserves raw UTF-8 and MIME subjects without guessing Latin-1', () {
      String read(String subject) =>
          parseRawEmail(raw('Subject: $subject\r\n\r\nBody')).subject;
      expect(read('Re: 中文周报 📬'), 'Re: 中文周报 📬');
      expect(read('Re: déjà vu'), 'Re: déjà vu');
      expect(read('=?iso-8859-1?Q?caf=E9?='), 'café');
      expect(read('=?UTF-8?B?5Lit?=\r\n =?UTF-8?B?5paH?='), '中文');
      expect(read('Re: =?GB2312?B?1tDOxA==?='), 'Re: 中文');
    });

    test('invalid encodings and hidden header breaks stay literal', () {
      for (final subject in [
        'café',
        '=?utf-8?B?!!!?=',
        '=?utf-8?Q?Hello=0D=0ABcc:_hidden?=',
        '=?utf-8?B?/w==?=',
      ]) {
        expect(decodeMailSubject(subject), subject);
      }
    });

    test('simple email', () {
      final parsed = parseRawEmail(
        raw(
          'From: Alice <alice@example.com>\r\n'
          'To: Bob <bob@example.com>\r\n'
          'Subject: Hello World\r\n'
          'Message-ID: <abc123@example.com>\r\n'
          'Date: Thu, 01 Jan 2015 00:00:00 +0000\r\n'
          '\r\n'
          'This is the body of the email.',
        ),
      );
      expect(parsed.subject, 'Hello World');
      expect(parsed.fromAddress, 'alice@example.com');
      expect(parsed.fromName, 'Alice');
      expect(parsed.toList.length, 1);
      expect(parsed.toList.first.address, 'bob@example.com');
      expect(parsed.messageIdHeader, '<abc123@example.com>');
      expect(parsed.date, 1420070400);
      expect(parsed.bodyText.contains('body of the email'), isTrue);
      expect(parsed.snippet.isNotEmpty, isTrue);
    });

    test('html alternative', () {
      final parsed = parseRawEmail(
        raw(
          'From: Sender <sender@example.com>\r\n'
          'To: Recipient <recv@example.com>\r\n'
          'Subject: HTML Email\r\n'
          'MIME-Version: 1.0\r\n'
          'Content-Type: multipart/alternative; boundary="boundary42"\r\n'
          '\r\n'
          '--boundary42\r\n'
          'Content-Type: text/plain; charset=utf-8\r\n'
          '\r\n'
          'Plain text part\r\n'
          '--boundary42\r\n'
          'Content-Type: text/html; charset=utf-8\r\n'
          '\r\n'
          '<p>HTML part</p>\r\n'
          '--boundary42--\r\n',
        ),
      );
      expect(parsed.subject, 'HTML Email');
      expect(parsed.bodyText.isNotEmpty, isTrue);
      expect(parsed.bodyHtml.isNotEmpty, isTrue);
    });

    test('in-reply-to and references', () {
      final parsed = parseRawEmail(
        raw(
          'From: Bob <bob@example.com>\r\n'
          'To: Alice <alice@example.com>\r\n'
          'Subject: Re: Hello World\r\n'
          'Message-ID: <reply123@example.com>\r\n'
          'In-Reply-To: <abc123@example.com>\r\n'
          'References: <abc123@example.com>\r\n'
          'Date: Thu, 01 Jan 2015 01:00:00 +0000\r\n'
          '\r\n'
          'Replying to your email.',
        ),
      );
      expect(parsed.inReplyTo, contains('abc123@example.com'));
      expect(parsed.referencesHeader, contains('abc123@example.com'));
    });

    test('snippet strips css from html-only email', () {
      final parsed = parseRawEmail(
        raw(
          'From: sender@example.com\r\n'
          'To: recv@example.com\r\n'
          'Subject: HTML Only\r\n'
          'MIME-Version: 1.0\r\n'
          'Content-Type: text/html; charset=utf-8\r\n'
          '\r\n'
          '<html><head><style>body, p { margin: 0; padding: 0; }</style></head>'
          '<body><p>Your verification code is 123456</p></body></html>',
        ),
      );
      expect(parsed.snippet.contains('margin'), isFalse);
      expect(parsed.snippet.contains('verification code'), isTrue);
    });

    test('calendar part without attachment shape is kept', () {
      final parsed = parseRawEmail(
        raw(
          'From: Organizer <boss@example.com>\r\n'
          'To: reader@example.com\r\n'
          'Subject: Invitation: Quarterly review\r\n'
          'MIME-Version: 1.0\r\n'
          'Content-Type: multipart/alternative; boundary="invite42"\r\n'
          '\r\n'
          '--invite42\r\n'
          'Content-Type: text/plain; charset=utf-8\r\n'
          '\r\n'
          'When: Monday 14:00\r\n'
          '--invite42\r\n'
          'Content-Type: text/calendar; method=REQUEST; charset=utf-8\r\n'
          '\r\n'
          'BEGIN:VCALENDAR\r\n'
          'METHOD:REQUEST\r\n'
          'BEGIN:VEVENT\r\n'
          'SUMMARY:Quarterly review\r\n'
          'DTSTART:20261102T060000Z\r\n'
          'END:VEVENT\r\n'
          'END:VCALENDAR\r\n'
          '--invite42--\r\n',
        ),
      );
      expect(parsed.hasAttachments, isTrue);
      final invite = parsed.attachments.firstWhere(
        (a) => a.meta.mimeType == 'text/calendar',
      );
      expect(invite.meta.filename, 'invite.ics');
      expect(invite.meta.isInline, isFalse);
      expect(utf8.decode(invite.data), contains('BEGIN:VEVENT'));
    });
  });

  group('sanitizeFilename', () {
    test('strips paths and unsafe chars', () {
      expect(sanitizeFilename('../../etc/passwd'), 'passwd');
      expect(sanitizeFilename('a<b>c:d.txt'), 'a_b_c_d.txt');
      expect(sanitizeFilename('..'), 'unnamed_attachment');
      expect(sanitizeFilename('CON'), 'unnamed_attachment');
      expect(sanitizeFilename('report.pdf'), 'report.pdf');
    });
  });

  group('SyncBackoff', () {
    test('circuit opens at 5 failures and success resets', () {
      final backoff = SyncBackoff();
      expect(backoff.isCircuitOpen, isFalse);
      for (var i = 0; i < 5; i++) {
        backoff.recordFailure();
      }
      expect(backoff.isCircuitOpen, isTrue);
      backoff.recordSuccess();
      expect(backoff.failureCount, 0);
      expect(backoff.currentDelay, Duration.zero);
    });
  });
}
