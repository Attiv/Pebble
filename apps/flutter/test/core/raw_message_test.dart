import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/compose.dart';
import 'package:pebble/src/core/gmail_provider.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/raw_message.dart';

String decodeEncodedWords(String header) {
  final wordPattern = RegExp(r'=\?utf-8\?b\?([A-Za-z0-9+/=]+)\?=', caseSensitive: false);
  return header.replaceAllMapped(wordPattern, (m) {
    return utf8.decode(base64Decode(m.group(1)!));
  });
}

void main() {
  group('sender validation and From header (sender.rs)', () {
    test('round trips names through the From header', () {
      final longName = '张三团队 ' * 40;
      for (final name in ['张三', 'Doe, Jane', 'Jane "JJ" Doe', '', '   ', longName]) {
        final raw = fromHeader(EmailAddress(name: name, address: 'sender@example.com'));
        final lines = raw.split('\r\n');
        expect(lines.where((l) => l.startsWith('From:')), hasLength(1), reason: name);
        final decoded = decodeEncodedWords(raw).replaceAll('\r\n ', '');
        final expectedName = name.trim();
        if (expectedName.isEmpty) {
          expect(decoded, contains('From: sender@example.com'));
        } else if (expectedName == 'Doe, Jane') {
          expect(decoded, contains('"Doe, Jane" <sender@example.com>'));
        } else if (expectedName == 'Jane "JJ" Doe') {
          expect(decoded, contains('"Jane \\"JJ\\" Doe" <sender@example.com>'));
        } else {
          expect(decoded, contains('$expectedName <sender@example.com>'), reason: name);
        }
      }
    });
    test('rejects header injection and embedded mailboxes', () {
      for (final name in ['Bad\r\nBcc: other@example.com', 'Bad\x00name', 'Bad\nname']) {
        expect(
          () => senderMailboxParts(EmailAddress(name: name, address: 'sender@example.com')),
          throwsA(isA<MailValidationError>()),
          reason: name,
        );
      }
      for (final address in ['', 'Name <sender@example.com>', 'sender@example.com\r\nBcc: other@example.com']) {
        expect(
          () => senderMailboxParts(EmailAddress(address: address)),
          throwsA(isA<MailValidationError>()),
          reason: address,
        );
      }
    });
  });

  group('buildRawMessage (gmail.rs)', () {
    OutgoingMessage base({List<String> attachments = const []}) => OutgoingMessage(
      from: const EmailAddress(name: 'Me', address: 'me@example.com'),
      to: const [EmailAddress(name: 'You', address: 'you@example.com')],
      subject: 'Hello',
      bodyText: 'Body text',
      attachmentPaths: attachments,
    );

    test('plain text message shape', () {
      final raw = utf8.decode(buildRawMessage(base()));
      expect(raw, startsWith('From: Me <me@example.com>\r\n'));
      expect(raw, contains('To: You <you@example.com>\r\n'));
      expect(raw, contains('Subject: Hello\r\n'));
      expect(raw, contains('MIME-Version: 1.0\r\n'));
      expect(raw, contains('Content-Type: text/plain; charset=utf-8\r\n\r\nBody text\r\n'));
      expect(raw, isNot(contains('Cc:')));
      expect(raw, isNot(contains('Bcc:')));
    });

    test('bcc is included in the submission raw', () {
      final msg = OutgoingMessage(
        from: const EmailAddress(address: 'me@example.com'),
        to: const [EmailAddress(address: 'you@example.com')],
        bcc: const [EmailAddress(address: 'hidden@example.com')],
        subject: 's',
        bodyText: 'b',
      );
      final raw = utf8.decode(buildRawMessage(msg));
      expect(raw, contains('Bcc: hidden@example.com\r\n'));
    });

    test('rejects CRLF header injection', () {
      final badSubject = OutgoingMessage(
        from: const EmailAddress(address: 'me@example.com'),
        to: const [EmailAddress(address: 'you@example.com')],
        subject: 'Hi\r\nBcc: evil@example.com',
        bodyText: 'b',
      );
      expect(() => buildRawMessage(badSubject), throwsA(isA<MailValidationError>()));
      final badName = OutgoingMessage(
        from: const EmailAddress(address: 'me@example.com'),
        to: const [EmailAddress(name: 'You\nBcc: evil@example.com', address: 'you@example.com')],
        subject: 's',
        bodyText: 'b',
      );
      expect(() => buildRawMessage(badName), throwsA(isA<MailValidationError>()));
    });

    test('html body uses a per-message alternative boundary', () {
      OutgoingMessage htmlMsg() => OutgoingMessage(
        from: const EmailAddress(address: 'me@example.com'),
        to: const [EmailAddress(address: 'you@example.com')],
        subject: 's',
        bodyText: 'plain',
        bodyHtml: '<p>html</p>',
      );
      final a = utf8.decode(buildRawMessage(htmlMsg()));
      final b = utf8.decode(buildRawMessage(htmlMsg()));
      final boundaryOf = RegExp(r'boundary="(pebble-gmail-boundary-[^"]+)"');
      final ba = boundaryOf.firstMatch(a)!.group(1);
      final bb = boundaryOf.firstMatch(b)!.group(1);
      expect(ba, isNot(bb));
      expect(a, contains('Content-Type: text/html; charset=utf-8\r\n\r\n<p>html</p>'));
    });

    test('attachments: base64 wrapped at 76, mime guessed, unreadable skipped', () async {
      final dir = await Directory.systemTemp.createTemp('pebble_raw_test');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/notes.txt');
      await file.writeAsBytes(List.generate(200, (i) => i % 256));
      final raw = utf8.decode(buildRawMessage(base(attachments: [file.path, '${dir.path}/missing.bin'])));
      expect(raw, contains('Content-Type: multipart/mixed; boundary="pebble-mixed-boundary-'));
      expect(raw, contains('Content-Type: text/plain; name="notes.txt"'));
      expect(raw, contains('Content-Disposition: attachment; filename="notes.txt"'));
      final bodyLines = raw.split('\r\n');
      final b64Lines = bodyLines.where((l) => RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(l) && l.length > 40).toList();
      expect(b64Lines, isNotEmpty);
      expect(b64Lines.every((l) => l.length <= 76), isTrue);
      expect(raw, isNot(contains('missing.bin')));
    });

    test('non-ascii attachment filename gets fallback plus RFC 5987', () async {
      final dir = await Directory.systemTemp.createTemp('pebble_raw_test2');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/报告.pdf');
      await file.writeAsBytes([1, 2, 3]);
      final raw = utf8.decode(buildRawMessage(base(attachments: [file.path])));
      expect(raw, contains('Content-Type: application/pdf;'));
      expect(raw, contains("filename*=UTF-8''%E6%8A%A5%E5%91%8A.pdf"));
      expect(raw, contains('filename=".pdf"'));
    });

    test('CRLF attachment filename is rejected before reading', () {
      expect(
        () => buildRawMessage(base(attachments: ['/tmp/bad\r\nname.txt'])),
        throwsA(isA<MailValidationError>()),
      );
    });
  });

  group('Gmail sendMessage', () {
    test('posts base64url raw; failure is a network error', () async {
      http.Request? captured;
      final okClient = MockClient((request) async {
        captured = request;
        return http.Response('{"id":"sent1"}', 200);
      });
      final provider = GmailProvider('token', client: okClient);
      final msg = OutgoingMessage(
        from: const EmailAddress(address: 'me@example.com'),
        to: const [EmailAddress(address: 'you@example.com')],
        subject: 'Hi',
        bodyText: 'Body',
      );
      await provider.sendMessage(msg);
      expect(captured!.url.path, endsWith('/messages/send'));
      final body = jsonDecode(captured!.body) as Map<String, dynamic>;
      final rawText = utf8.decode(base64Url.decode(base64Url.normalize(body['raw'] as String)));
      expect(rawText, contains('Subject: Hi'));

      final failClient = MockClient((request) async => http.Response('quota', 500));
      final failing = GmailProvider('token', client: failClient);
      await expectLater(
        failing.sendMessage(msg),
        throwsA(
          isA<SendNetworkError>().having(
            (e) => e.message,
            'message',
            startsWith('Failed to send message via Gmail (status 500)'),
          ),
        ),
      );
    });
  });
}
