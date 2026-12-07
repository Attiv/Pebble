import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/compose.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/outlook_provider.dart';
import 'package:pebble/src/core/smtp.dart';

/// Minimal scripted SMTP server for protocol tests.
class FakeSmtpServer {
  FakeSmtpServer(this.handler);
  final Future<void> Function(LineChannel channel) handler;
  ServerSocket? _server;
  int get port => _server!.port;

  Future<void> start() async {
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen((socket) {
      final channel = LineChannel(socket);
      handler(channel).whenComplete(() => socket.destroy());
    });
  }

  Future<void> stop() async => _server?.close();
}

class LineChannel {
  LineChannel(this.socket) {
    socket.listen((data) {
      _rawBytes.addAll(data);
      _buffer.addAll(data);
      _drain();
    });
  }

  final Socket socket;
  final List<int> _buffer = [];
  final List<String> _lines = [];
  final List<Completer<String>> _waiters = [];
  final List<int> _rawBytes = [];

  void _drain() {
    while (true) {
      var idx = -1;
      for (var i = 0; i + 1 < _buffer.length; i++) {
        if (_buffer[i] == 0x0d && _buffer[i + 1] == 0x0a) {
          idx = i;
          break;
        }
      }
      if (idx < 0) return;
      final line = utf8.decode(_buffer.sublist(0, idx));
      _buffer.removeRange(0, idx + 2);
      if (_waiters.isNotEmpty) {
        _waiters.removeAt(0).complete(line);
      } else {
        _lines.add(line);
      }
    }
  }

  Future<String> readLine() {
    if (_lines.isNotEmpty) return Future.value(_lines.removeAt(0));
    final completer = Completer<String>();
    _waiters.add(completer);
    return completer.future.timeout(const Duration(seconds: 10));
  }

  /// Read raw bytes until the SMTP DATA terminator (CRLF.CRLF),
  /// returning everything including the terminator.
  Future<String> readDataBlock() async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 10)) {
      final all = utf8.decode(_rawBytes, allowMalformed: true);
      final end = all.indexOf('\r\n.\r\n');
      if (end >= 0) return all.substring(0, end + 5);
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final all = utf8.decode(_rawBytes, allowMalformed: true);
    final tail = all.length > 300 ? all.substring(all.length - 300) : all;
    throw TimeoutException('DATA block never terminated; tail: ${tail.replaceAll('\r', '<CR>').replaceAll('\n', '<LF>')}');
  }

  void send(String line) => socket.write('$line\r\n');
}

String decodeEncodedWords(String header) {
  final wordPattern = RegExp(r'=\?utf-8\?b\?([A-Za-z0-9+/=]+)\?=', caseSensitive: false);
  return header.replaceAllMapped(wordPattern, (m) => utf8.decode(base64Decode(m.group(1)!)));
}

void main() {
  group('buildSmtpMessage (lettre structure)', () {
    test('validates recipients and sender', () {
      expect(
        () => buildSmtpMessage(
          from: const EmailAddress(address: 'me@example.com'),
          to: const [],
          cc: const [],
          bcc: const [],
          subject: 's',
          bodyText: 'b',
        ),
        throwsA(isA<StateError>().having((e) => e.message, 'm', 'No recipients')),
      );
      expect(
        () => buildSmtpMessage(
          from: const EmailAddress(address: 'me@example.com'),
          to: const ['not an address'],
          cc: const [],
          bcc: const [],
          subject: 's',
          bodyText: 'b',
        ),
        throwsA(isA<StateError>().having((e) => e.message, 'm', contains("Invalid to address"))),
      );
    });

    test('always builds multipart/alternative, html falls back to text', () {
      final raw = utf8.decode(buildSmtpMessage(
        from: const EmailAddress(name: 'Me', address: 'me@example.com'),
        to: const ['you@example.com'],
        cc: const [],
        bcc: const [],
        subject: 'Hello',
        bodyText: 'plain body',
        date: DateTime.utc(2026, 1, 2, 3, 4, 5),
      ));
      expect(raw, startsWith('From: Me <me@example.com>\r\n'));
      expect(raw, contains('To: you@example.com\r\n'));
      expect(raw, contains('Date: Fri, 02 Jan 2026 03:04:05 +0000\r\n'));
      expect(raw, contains('Content-Type: multipart/alternative;'));
      expect(raw, contains('Content-Type: text/plain; charset=utf-8'));
      expect(raw, contains('Content-Type: text/html; charset=utf-8'));
      // The html part falls back to the text body: two copies.
      expect('plain body'.allMatches(raw).length, 2);
    });

    test('sender wire name is encoded, envelope address unchanged', () {
      final raw = utf8.decode(buildSmtpMessage(
        from: const EmailAddress(name: '张三, "财务"', address: 'sender@example.com'),
        to: const ['to@example.com'],
        cc: const [],
        bcc: const [],
        subject: 'Subject',
        bodyText: 'Body',
      ));
      final fromLine = raw.split('\r\n').first;
      final decoded = decodeEncodedWords(fromLine).replaceAll('\r\n ', '');
      expect(decoded, 'From: 张三, "财务" <sender@example.com>');
    });

    test('attachments use the smtp mime table (css is octet-stream)', () async {
      final dir = await Directory.systemTemp.createTemp('pebble_smtp_test');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/style.css');
      await file.writeAsString('body{}');
      final raw = utf8.decode(buildSmtpMessage(
        from: const EmailAddress(address: 'me@example.com'),
        to: const ['you@example.com'],
        cc: const [],
        bcc: const [],
        subject: 's',
        bodyText: 'b',
        attachmentPaths: [file.path],
      ));
      expect(raw, contains('Content-Type: multipart/mixed;'));
      expect(raw, contains('Content-Type: application/octet-stream\r\n'));
      expect(raw, contains('Content-Disposition: attachment; filename="style.css"'));
      expect(smtpMimeTypeFromExtension('css'), 'application/octet-stream');
      expect(smtpMimeTypeFromExtension('PDF'), 'application/pdf');
    });

    test('config parsing and xoauth2 detection', () {
      final config = SmtpConfig.fromJson({
        'host': 'smtp.example.com',
        'port': 465,
        'username': 'u',
        'password': 'eyJtoken',
        'security': 'starttls',
        'accept_invalid_certs': true,
        'proxy': {'host': '127.0.0.1', 'port': 1080},
      });
      expect(config.security, ImapSecurity.startTls);
      expect(config.acceptInvalidCerts, isTrue);
      expect(config.proxyHost, '127.0.0.1');
      expect(SmtpSender(config).useXoauth2, isTrue);
      final plain = SmtpConfig.fromJson({'host': 'h', 'password': 'secret'});
      expect(plain.security, ImapSecurity.tls);
      expect(SmtpSender(plain).useXoauth2, isFalse);
    });
  });

  group('SMTP protocol against a local fixture (smtp.rs probe)', () {
    Future<FakeSmtpServer> startServer({required bool authAccepted, List<String>? capture}) async {
      final server = FakeSmtpServer((channel) async {
        channel.send('220 smtp fixture');
        final ehlo = await channel.readLine();
        if (!ehlo.startsWith('EHLO ')) throw StateError('expected EHLO, got $ehlo');
        channel.send('250-fixture');
        channel.send('250 AUTH PLAIN LOGIN');
        final auth = await channel.readLine();
        final expected = 'AUTH PLAIN ${base64Encode(utf8.encode('\x00fixture\x00test-secret'))}';
        if (auth != expected) throw StateError('unexpected AUTH line: $auth');
        if (!authAccepted) {
          channel.send('535 Invalid fixture login');
          return;
        }
        channel.send('235 Login accepted');
        var line = await channel.readLine();
        if (capture != null && line.startsWith('MAIL FROM')) {
          // Full send flow.
          capture.add(line);
          channel.send('250 OK');
          line = await channel.readLine();
          capture.add(line); // RCPT
          channel.send('250 OK');
          line = await channel.readLine();
          if (line != 'DATA') throw StateError('expected DATA, got $line');
          channel.send('354 End data with <CR><LF>.<CR><LF>');
          final block = await channel.readDataBlock();
          capture.add(block);
          channel.send('250 Queued');
          // The line reader queued the message's own lines while the
          // DATA block streamed in; drain them until QUIT arrives.
          var next = await channel.readLine();
          while (next != 'QUIT') {
            next = await channel.readLine();
          }
          channel.send('221 Bye');
          return;
        }
        if (line == 'NOOP') {
          channel.send('250 OK');
          line = await channel.readLine();
        }
        if (line != 'QUIT') throw StateError('expected QUIT, got $line');
        channel.send('221 Bye');
      });
      await server.start();
      addTearDown(server.stop);
      return server;
    }

    SmtpSender senderFor(int port) => SmtpSender(SmtpConfig(
      host: '127.0.0.1',
      port: port,
      username: 'fixture',
      password: 'test-secret',
      security: ImapSecurity.plain,
    ));

    test('testConnection authenticates, NOOPs and QUITs', () async {
      final server = await startServer(authAccepted: true);
      await senderFor(server.port).testConnection();
    });

    test('testConnection surfaces a rejected login as a check failure', () async {
      final server = await startServer(authAccepted: false);
      await expectLater(
        senderFor(server.port).testConnection(),
        throwsA(isA<SendNetworkError>().having((e) => e.message, 'm', startsWith('SMTP check failed'))),
      );
    });

    test('send submits envelope and dot-stuffed body', () async {
      final capture = <String>[];
      final server = await startServer(authAccepted: true, capture: capture);
      await senderFor(server.port).send(
        from: const EmailAddress(address: 'fixture@example.com'),
        to: const ['rcpt@example.com'],
        cc: const [],
        bcc: const [],
        subject: 'Probe',
        bodyText: 'first line\n.hidden line\nlast',
      );
      expect(capture[0], 'MAIL FROM:<fixture@example.com>');
      expect(capture[1], 'RCPT TO:<rcpt@example.com>');
      final block = capture[2];
      expect(block, contains('Subject: Probe'));
      expect(block, contains('..hidden line'));
      expect(block, endsWith('\r\n.\r\n'));
    });
  });

  group('Outlook sendMessage', () {
    test('posts sendMail JSON with nameless from; failure is network', () async {
      http.Request? captured;
      final client = MockClient((request) async {
        captured = request;
        return http.Response('', 202);
      });
      final provider = OutlookProvider('token', 'acct', client: client);
      final dir = await Directory.systemTemp.createTemp('pebble_outlook_send');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/a.txt');
      await file.writeAsBytes([104, 105]);
      await provider.sendMessage(OutgoingMessage(
        from: const EmailAddress(name: 'Me', address: 'me@example.com'),
        to: const [EmailAddress(name: 'You', address: 'you@example.com')],
        subject: 'Hi',
        bodyText: 'Body',
        attachmentPaths: [file.path],
      ));
      expect(captured!.url.path, endsWith('/sendMail'));
      final body = jsonDecode(captured!.body) as Map<String, dynamic>;
      final message = body['message'] as Map<String, dynamic>;
      final from = (message['from'] as Map)['emailAddress'] as Map;
      expect(from, {'address': 'me@example.com'});
      expect((message['body'] as Map)['contentType'], 'Text');
      final to = (message['toRecipients'] as List).single as Map;
      expect((to['emailAddress'] as Map)['name'], 'You');
      final attachment = (message['attachments'] as List).single as Map;
      expect(attachment['@odata.type'], '#microsoft.graph.fileAttachment');
      expect(attachment['name'], 'a.txt');
      expect(attachment['contentBytes'], base64Encode([104, 105]));

      final failing = OutlookProvider(
        'token',
        'acct',
        client: MockClient((_) async => http.Response('bad', 500)),
      );
      await expectLater(
        failing.sendMessage(OutgoingMessage(
          from: const EmailAddress(address: 'me@example.com'),
          to: const [EmailAddress(address: 'you@example.com')],
          subject: 'Hi',
          bodyText: 'Body',
        )),
        throwsA(isA<SendNetworkError>().having(
          (e) => e.message,
          'm',
          startsWith('Failed to send message via Outlook (status 500)'),
        )),
      );
    });
  });
}
