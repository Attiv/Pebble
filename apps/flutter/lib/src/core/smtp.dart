/// SMTP sending; port of crates/pebble-mail/src/smtp.rs. The
/// message build mirrors lettre's structure (multipart/alternative
/// always, text/html falling back to the text body; multipart/
/// mixed wrapper when attachments exist) and the transport speaks
/// SMTP over dart:io sockets: implicit TLS, required STARTTLS, or
/// plain; PLAIN/LOGIN auth, or XOAUTH2 when the stored password is
/// an access token. SOCKS5 proxy settings are parsed but not
/// honoured (dart:io has no SOCKS support), matching the accepted
/// IMAP/POP3 gap. Transport failures are SendNetworkError (the
/// Rust sender maps them to PebbleError::Network); build and
/// validation failures propagate unchanged.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'compose.dart';
import 'imap_provider.dart' show ImapSecurity, looksLikeAccessToken;
import 'models.dart';
import 'raw_message.dart';

class SmtpConfig {
  const SmtpConfig({
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    this.security = ImapSecurity.tls,
    this.acceptInvalidCerts = false,
    this.proxyHost,
    this.proxyPort,
  });

  factory SmtpConfig.fromJson(Map<String, dynamic> json) {
    final securityName = (json['security'] as String?)?.toLowerCase();
    final proxy = json['proxy'] as Map<String, dynamic>?;
    return SmtpConfig(
      host: json['host'] as String? ?? '',
      port: (json['port'] as num?)?.toInt() ?? 587,
      username: json['username'] as String? ?? '',
      password: json['password'] as String? ?? '',
      security: switch (securityName) {
        'starttls' => ImapSecurity.startTls,
        'plain' => ImapSecurity.plain,
        _ => ImapSecurity.tls,
      },
      acceptInvalidCerts: json['accept_invalid_certs'] as bool? ?? false,
      proxyHost: proxy?['host'] as String?,
      proxyPort: (proxy?['port'] as num?)?.toInt(),
    );
  }

  final String host;
  final int port;
  final String username;
  final String password;
  final ImapSecurity security;
  final bool acceptInvalidCerts;
  final String? proxyHost;
  final int? proxyPort;
}

/// mime_type_from_extension (smtp.rs): the lettre attachment table
/// (smaller than the Gmail builder's).
String smtpMimeTypeFromExtension(String ext) {
  return switch (ext.toLowerCase()) {
    'pdf' => 'application/pdf',
    'zip' => 'application/zip',
    'gz' || 'gzip' => 'application/gzip',
    'doc' => 'application/msword',
    'docx' => 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xls' => 'application/vnd.ms-excel',
    'xlsx' => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'ppt' => 'application/vnd.ms-powerpoint',
    'pptx' => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'svg' => 'image/svg+xml',
    'webp' => 'image/webp',
    'mp3' => 'audio/mpeg',
    'mp4' => 'video/mp4',
    'txt' => 'text/plain',
    'html' || 'htm' => 'text/html',
    'csv' => 'text/csv',
    'json' => 'application/json',
    'xml' => 'application/xml',
    'eml' => 'message/rfc822',
    _ => 'application/octet-stream',
  };
}

String _encodeHeaderText(String value) {
  final isAscii = value.codeUnits.every((c) => c >= 0x20 && c < 0x7f);
  if (isAscii) return value;
  final words = <String>[];
  var chunk = <int>[];
  for (final rune in value.runes) {
    final bytes = utf8.encode(String.fromCharCode(rune));
    if (chunk.isNotEmpty && chunk.length + bytes.length > 45) {
      words.add('=?utf-8?b?${base64Encode(chunk)}?=');
      chunk = <int>[];
    }
    chunk.addAll(bytes);
  }
  if (chunk.isNotEmpty) {
    words.add('=?utf-8?b?${base64Encode(chunk)}?=');
  }
  return words.join('\r\n ');
}

bool _isPlainTextBody(String body) {
  for (final line in body.split('\n')) {
    if (line.length > 998) return false;
    if (line.codeUnits.any((c) => c >= 0x80 || (c < 0x20 && c != 0x09))) {
      return false;
    }
  }
  return true;
}

String _quotedPrintable(String input) {
  final out = StringBuffer();
  var lineLength = 0;
  void emit(String token) {
    if (lineLength + token.length > 75) {
      out.write('=\r\n');
      lineLength = 0;
    }
    out.write(token);
    lineLength += token.length;
  }

  final normalized = input.replaceAll('\r\n', '\n');
  final lines = normalized.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final bytes = utf8.encode(lines[i]);
    for (var j = 0; j < bytes.length; j++) {
      final b = bytes[j];
      final isLast = j == bytes.length - 1;
      if ((b >= 33 && b <= 60) || (b >= 62 && b <= 126)) {
        emit(String.fromCharCode(b));
      } else if ((b == 0x20 || b == 0x09) && !isLast) {
        emit(String.fromCharCode(b));
      } else {
        emit('=${b.toRadixString(16).toUpperCase().padLeft(2, '0')}');
      }
    }
    if (i < lines.length - 1) {
      out.write('\r\n');
      lineLength = 0;
    }
  }
  return out.toString();
}

(String, String) _encodeTextPart(String body) {
  if (_isPlainTextBody(body)) return ('7bit', body.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n'));
  return ('quoted-printable', _quotedPrintable(body));
}

String _formatDate(DateTime time) {
  const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  final u = time.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${days[u.weekday - 1]}, ${two(u.day)} ${months[u.month - 1]} ${u.year} '
      '${two(u.hour)}:${two(u.minute)}:${two(u.second)} +0000';
}

/// build_message (smtp.rs, lettre): validates recipients and the
/// sender identity, then renders the lettre structure. Address
/// parse failures and unreadable attachments are internal errors.
List<int> buildSmtpMessage({
  required EmailAddress from,
  required List<String> to,
  required List<String> cc,
  required List<String> bcc,
  required String subject,
  required String bodyText,
  String? bodyHtml,
  String? inReplyTo,
  List<String> attachmentPaths = const [],
  DateTime? date,
}) {
  if (to.isEmpty) {
    throw StateError('No recipients');
  }
  final senderParts = senderMailboxParts(from);
  void validateRecipient(String label, String address) {
    if (!_isValidSmtpAddress(address.trim())) {
      throw StateError("Invalid $label address '$address'");
    }
  }

  for (final a in to) {
    validateRecipient('to', a);
  }
  for (final a in cc) {
    validateRecipient('cc', a);
  }
  for (final a in bcc) {
    validateRecipient('bcc', a);
  }
  validateHeaderValue('Subject', subject);
  if (inReplyTo != null) validateHeaderValue('In-Reply-To', inReplyTo);

  final out = StringBuffer();
  out.write(fromHeader(from));
  out.write('To: ${to.join(', ')}\r\n');
  if (cc.isNotEmpty) out.write('Cc: ${cc.join(', ')}\r\n');
  if (bcc.isNotEmpty) out.write('Bcc: ${bcc.join(', ')}\r\n');
  out.write('Subject: ${_encodeHeaderText(subject)}\r\n');
  if (inReplyTo != null) out.write('In-Reply-To: $inReplyTo\r\n');
  out.write('Date: ${_formatDate(date ?? DateTime.now())}\r\n');
  out.write('MIME-Version: 1.0\r\n');
  assert(senderParts.address == from.address.trim());

  final altBoundary = newMimeBoundary('pebble-alt-boundary');
  final (textEncoding, textBody) = _encodeTextPart(bodyText);
  final (htmlEncoding, htmlBody) = _encodeTextPart(bodyHtml ?? bodyText);
  String alternative() {
    final part = StringBuffer();
    part.write('Content-Type: multipart/alternative; boundary="$altBoundary"\r\n\r\n');
    part.write('--$altBoundary\r\n');
    part.write('Content-Type: text/plain; charset=utf-8\r\n');
    part.write('Content-Transfer-Encoding: $textEncoding\r\n\r\n');
    part.write('$textBody\r\n');
    part.write('--$altBoundary\r\n');
    part.write('Content-Type: text/html; charset=utf-8\r\n');
    part.write('Content-Transfer-Encoding: $htmlEncoding\r\n\r\n');
    part.write('$htmlBody\r\n');
    part.write('--$altBoundary--\r\n');
    return part.toString();
  }

  if (attachmentPaths.isEmpty) {
    out.write(alternative());
  } else {
    final mixedBoundary = newMimeBoundary('pebble-mixed-boundary');
    out.write('Content-Type: multipart/mixed; boundary="$mixedBoundary"\r\n\r\n');
    out.write('--$mixedBoundary\r\n');
    out.write(alternative());
    for (final pathStr in attachmentPaths) {
      final base = pathStr.split(RegExp(r'[/\\]')).last;
      final filename = base.isEmpty ? 'attachment' : base;
      final List<int> data;
      try {
        data = File(pathStr).readAsBytesSync();
      } catch (e) {
        throw StateError("Failed to read attachment '$pathStr': $e");
      }
      final ext = filename.contains('.') ? filename.split('.').last : '';
      final contentType = smtpMimeTypeFromExtension(ext);
      final disposition = mimeFilenameParam('filename', 'attachment filename', filename);
      final encoded = base64Encode(data);
      out.write('--$mixedBoundary\r\n');
      out.write('Content-Type: $contentType\r\n');
      out.write('Content-Transfer-Encoding: base64\r\n');
      out.write('Content-Disposition: attachment; $disposition\r\n\r\n');
      for (var i = 0; i < encoded.length; i += 76) {
        final end = i + 76 > encoded.length ? encoded.length : i + 76;
        out.write(encoded.substring(i, end));
        out.write('\r\n');
      }
    }
    out.write('--$mixedBoundary--\r\n');
  }
  return utf8.encode(out.toString());
}

bool _isValidSmtpAddress(String address) {
  // lettre Mailbox parse for the bare addresses compose supplies:
  // reuse the sender addr-spec rules.
  if (address.isEmpty) return false;
  try {
    senderMailboxParts(EmailAddress(address: address));
    return true;
  } catch (_) {
    return false;
  }
}

class _SmtpReply {
  _SmtpReply(this.code, this.lines);
  final int code;
  final List<String> lines;
  String get text => lines.join(' ');
}

class _SmtpSession {
  _SmtpSession(this._socket) {
    _subscription = _socket.listen(
      (data) {
        _buffer.addAll(data);
        _drainLines();
      },
      onError: (Object e) => _failWaiters(e),
      onDone: () => _failWaiters(StateError('Connection closed')),
    );
  }

  Socket _socket;
  late StreamSubscription<List<int>> _subscription;
  final List<int> _buffer = [];
  final List<String> _lines = [];
  final List<Completer<String>> _waiters = [];

  void _drainLines() {
    while (true) {
      final idx = _indexOfCrlf();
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

  int _indexOfCrlf() {
    for (var i = 0; i + 1 < _buffer.length; i++) {
      if (_buffer[i] == 0x0d && _buffer[i + 1] == 0x0a) return i;
    }
    return -1;
  }

  void _failWaiters(Object e) {
    for (final waiter in _waiters) {
      if (!waiter.isCompleted) waiter.completeError(e);
    }
    _waiters.clear();
  }

  Future<String> _readLine() {
    if (_lines.isNotEmpty) return Future.value(_lines.removeAt(0));
    final completer = Completer<String>();
    _waiters.add(completer);
    return completer.future.timeout(const Duration(seconds: 60));
  }

  Future<_SmtpReply> readReply() async {
    final lines = <String>[];
    while (true) {
      final line = await _readLine();
      if (line.length < 3) throw StateError('Malformed SMTP reply: $line');
      final code = int.tryParse(line.substring(0, 3));
      if (code == null) throw StateError('Malformed SMTP reply: $line');
      final more = line.length > 3 && line[3] == '-';
      lines.add(line.length > 4 ? line.substring(4) : '');
      if (!more) return _SmtpReply(code, lines);
    }
  }

  Future<_SmtpReply> command(String command) async {
    _socket.write('$command\r\n');
    await _socket.flush();
    return readReply();
  }

  Future<void> writeRaw(String data) async {
    _socket.write(data);
    await _socket.flush();
  }

  Future<void> upgradeToTls(String host, bool acceptInvalidCerts) async {
    await _subscription.cancel();
    final secure = await SecureSocket.secure(
      _socket,
      host: host,
      onBadCertificate: acceptInvalidCerts ? (_) => true : null,
    );
    _socket = secure;
    _buffer.clear();
    _lines.clear();
    _subscription = _socket.listen(
      (data) {
        _buffer.addAll(data);
        _drainLines();
      },
      onError: (Object e) => _failWaiters(e),
      onDone: () => _failWaiters(StateError('Connection closed')),
    );
  }

  Future<void> close() async {
    try {
      await _subscription.cancel();
    } catch (_) {}
    try {
      _socket.destroy();
    } catch (_) {}
  }
}

Map<String, String> _parseExtensions(_SmtpReply ehlo) {
  final extensions = <String, String>{};
  for (final line in ehlo.lines) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    final space = trimmed.indexOf(' ');
    if (space < 0) {
      extensions[trimmed.toUpperCase()] = '';
    } else {
      extensions[trimmed.substring(0, space).toUpperCase()] =
          trimmed.substring(space + 1);
    }
  }
  return extensions;
}

/// SmtpSender (smtp.rs).
class SmtpSender {
  SmtpSender(this.config) : useXoauth2 = looksLikeAccessToken(config.password);

  final SmtpConfig config;
  final bool useXoauth2;

  String get _helloName {
    try {
      final name = Platform.localHostname;
      return name.isEmpty ? 'localhost' : name;
    } catch (_) {
      return 'localhost';
    }
  }

  /// Connect, greet, EHLO (with the STARTTLS upgrade when required)
  /// and return the session plus the final extension set.
  Future<(_SmtpSession, Map<String, String>)> _connect() async {
    final Socket socket;
    try {
      if (config.security == ImapSecurity.tls) {
        socket = await SecureSocket.connect(
          config.host,
          config.port,
          onBadCertificate: config.acceptInvalidCerts ? (_) => true : null,
          timeout: const Duration(seconds: 30),
        );
      } else {
        socket = await Socket.connect(
          config.host,
          config.port,
          timeout: const Duration(seconds: 30),
        );
      }
    } catch (e) {
      throw SendNetworkError('SMTP connect failed: $e');
    }
    final session = _SmtpSession(socket);
    final greeting = await session.readReply();
    if (greeting.code != 220) {
      await session.close();
      throw SendNetworkError('SMTP handshake failed: ${greeting.text}');
    }
    var extensions = await _ehlo(session);
    if (config.security == ImapSecurity.startTls) {
      if (!extensions.containsKey('STARTTLS')) {
        await session.close();
        throw SendNetworkError(
          'STARTTLS required but server does not support it — refusing to send in plaintext',
        );
      }
      final reply = await session.command('STARTTLS');
      if (reply.code != 220) {
        await session.close();
        throw SendNetworkError('STARTTLS failed: ${reply.text}');
      }
      await session.upgradeToTls(config.host, config.acceptInvalidCerts);
      extensions = await _ehlo(session);
    }
    return (session, extensions);
  }

  Future<Map<String, String>> _ehlo(_SmtpSession session) async {
    final reply = await session.command('EHLO $_helloName');
    if (reply.code == 250) return _parseExtensions(reply);
    final helo = await session.command('HELO $_helloName');
    if (helo.code != 250) {
      throw SendNetworkError('SMTP handshake failed: ${helo.text}');
    }
    return const {};
  }

  Future<void> _auth(_SmtpSession session, Map<String, String> extensions) async {
    final advertised = (extensions['AUTH'] ?? '').toUpperCase().split(RegExp(r'\s+'));
    final preferences = useXoauth2 ? ['XOAUTH2'] : ['PLAIN', 'LOGIN'];
    String? mechanism;
    for (final candidate in preferences) {
      if (advertised.contains(candidate)) {
        mechanism = candidate;
        break;
      }
    }
    if (mechanism == null) {
      throw SendNetworkError(
        'SMTP auth failed: server does not advertise ${preferences.join(' or ')}',
      );
    }
    final user = config.username;
    final pass = config.password;
    switch (mechanism) {
      case 'PLAIN':
        final token = base64Encode(utf8.encode('\x00$user\x00$pass'));
        var reply = await session.command('AUTH PLAIN $token');
        if (reply.code == 334) {
          reply = await session.command(token);
        }
        if (reply.code != 235) {
          throw SendNetworkError('SMTP auth failed: ${reply.text}');
        }
      case 'LOGIN':
        var reply = await session.command('AUTH LOGIN');
        if (reply.code == 334) {
          reply = await session.command(base64Encode(utf8.encode(user)));
        }
        if (reply.code == 334) {
          reply = await session.command(base64Encode(utf8.encode(pass)));
        }
        if (reply.code != 235) {
          throw SendNetworkError('SMTP auth failed: ${reply.text}');
        }
      case 'XOAUTH2':
        final token = base64Encode(
          utf8.encode('user=$user\x01auth=Bearer $pass\x01\x01'),
        );
        var reply = await session.command('AUTH XOAUTH2 $token');
        if (reply.code == 334) {
          // Server sent an error challenge; answer empty and read the
          // real failure.
          reply = await session.command('');
        }
        if (reply.code != 235) {
          throw SendNetworkError('SMTP auth failed: ${reply.text}');
        }
    }
  }

  /// send (compose.rs send_smtp_message shape).
  Future<void> send({
    required EmailAddress from,
    required List<String> to,
    required List<String> cc,
    required List<String> bcc,
    required String subject,
    required String bodyText,
    String? bodyHtml,
    String? inReplyTo,
    List<String> attachmentPaths = const [],
  }) async {
    final raw = buildSmtpMessage(
      from: from,
      to: to,
      cc: cc,
      bcc: bcc,
      subject: subject,
      bodyText: bodyText,
      bodyHtml: bodyHtml,
      inReplyTo: inReplyTo,
      attachmentPaths: attachmentPaths,
    );
    final (session, extensions) = await _connect();
    try {
      await _auth(session, extensions);
      final mailFrom = await session.command('MAIL FROM:<${from.address}>');
      if (mailFrom.code != 250) {
        throw SendNetworkError('SMTP send failed: ${mailFrom.text}');
      }
      for (final recipient in [...to, ...cc, ...bcc]) {
        final rcpt = await session.command('RCPT TO:<$recipient>');
        if (rcpt.code != 250 && rcpt.code != 251) {
          throw SendNetworkError('SMTP send failed: ${rcpt.text}');
        }
      }
      final data = await session.command('DATA');
      if (data.code != 354) {
        throw SendNetworkError('SMTP send failed: ${data.text}');
      }
      await session.writeRaw(_dotStuff(raw));
      final done = await session.readReply();
      if (done.code != 250) {
        throw SendNetworkError('SMTP send failed: ${done.text}');
      }
    } finally {
      try {
        await session.command('QUIT');
      } catch (_) {}
      await session.close();
    }
  }

  /// test_connection: connect, authenticate, NOOP, QUIT.
  Future<void> testConnection() async {
    final _SmtpSession session;
    final Map<String, String> extensions;
    try {
      (session, extensions) = await _connect();
    } on SendNetworkError catch (e) {
      throw SendNetworkError('SMTP check failed: ${e.message}');
    }
    try {
      await _auth(session, extensions);
      final noop = await session.command('NOOP');
      if (noop.code != 250) {
        throw SendNetworkError('SMTP connection check failed');
      }
    } on SendNetworkError catch (e) {
      await session.close();
      throw SendNetworkError('SMTP check failed: ${e.message}');
    } catch (e) {
      await session.close();
      throw SendNetworkError('SMTP check failed: $e');
    }
    try {
      await session.command('QUIT');
    } catch (_) {}
    await session.close();
  }

  String _dotStuff(List<int> raw) {
    final text = utf8.decode(raw);
    final lines = text.split('\r\n');
    final stuffed = lines
        .map((line) => line.startsWith('.') ? '.$line' : line)
        .join('\r\n');
    final terminated = stuffed.endsWith('\r\n') ? stuffed : '$stuffed\r\n';
    return '$terminated.\r\n';
  }
}

/// PreparedSendTransport adapter for the compose send flow.
class SmtpTransport implements PreparedSendTransport {
  SmtpTransport(this.sender);
  final SmtpSender sender;

  @override
  Future<void> send(OutgoingMessage outgoing) => sender.send(
    from: outgoing.from,
    to: [for (final a in outgoing.to) a.address],
    cc: [for (final a in outgoing.cc) a.address],
    bcc: [for (final a in outgoing.bcc) a.address],
    subject: outgoing.subject,
    bodyText: outgoing.bodyText,
    bodyHtml: outgoing.bodyHtml,
    inReplyTo: outgoing.inReplyTo,
    attachmentPaths: outgoing.attachmentPaths,
  );
}
