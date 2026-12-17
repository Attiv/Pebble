/// POP3 provider layer; port of crates/pebble-mail/src/pop3.rs.
///
/// One connection per operation: connect, USER/PASS, UIDL+LIST,
/// RETR the selected messages, QUIT. The server copy is never
/// deleted; deduplication is entirely local (UIDL seen-list).
/// SOCKS5 proxy settings are parsed but not honoured (dart:io has no
/// SOCKS support), matching the accepted IMAP gap.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum Pop3Security { tls, startTls, plain }

class Pop3Exception implements Exception {
  Pop3Exception(this.message);
  final String message;
  @override
  String toString() => message;
}

class Pop3Config {
  const Pop3Config({
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    this.security = Pop3Security.tls,
    this.acceptInvalidCerts = false,
    this.proxyHost,
    this.proxyPort,
  });

  factory Pop3Config.fromJson(Map<String, dynamic> json) {
    Pop3Security security;
    final raw = json['security'];
    if (raw is String) {
      security = switch (raw.toLowerCase()) {
        'starttls' => Pop3Security.startTls,
        'plain' => Pop3Security.plain,
        _ => Pop3Security.tls,
      };
    } else if (json['use_tls'] is bool) {
      security = (json['use_tls'] as bool)
          ? Pop3Security.tls
          : Pop3Security.plain;
    } else {
      security = Pop3Security.tls;
    }
    String? proxyHost;
    int? proxyPort;
    final proxy = json['proxy'];
    if (proxy is Map) {
      proxyHost = proxy['host'] as String?;
      proxyPort = (proxy['port'] as num?)?.toInt();
    }
    return Pop3Config(
      host: json['host'] as String? ?? '',
      port: (json['port'] as num?)?.toInt() ?? 995,
      username: json['username'] as String? ?? '',
      password: json['password'] as String? ?? '',
      security: security,
      acceptInvalidCerts: json['accept_invalid_certs'] as bool? ?? false,
      proxyHost: proxyHost,
      proxyPort: proxyPort,
    );
  }

  final String host;
  final int port;
  final String username;
  final String password;
  final Pop3Security security;
  final bool acceptInvalidCerts;
  final String? proxyHost;
  final int? proxyPort;
}

/// One entry of the server mailbox listing (UIDL + LIST merged).
class Pop3MessageRef {
  const Pop3MessageRef({required this.number, required this.uid, this.size});

  final int number;
  final String uid;
  final int? size;

  @override
  bool operator ==(Object other) =>
      other is Pop3MessageRef &&
      other.number == number &&
      other.uid == uid &&
      other.size == size;

  @override
  int get hashCode => Object.hash(number, uid, size);

  @override
  String toString() => 'Pop3MessageRef($number, $uid, $size)';
}

/// The surface the POP3 sync worker drives; tests substitute a fake.
abstract class Pop3SyncProvider {
  Pop3Config get config;

  /// Lists the mailbox, lets [select] choose which messages to
  /// download, retrieves exactly those, and returns both the full
  /// listing and the retrieved (ref, raw bytes) pairs.
  Future<(List<Pop3MessageRef>, List<(Pop3MessageRef, Uint8List)>)>
  listAndRetrieveSelected(
    List<Pop3MessageRef> Function(List<Pop3MessageRef> refs) select,
  );
}

/// validate_command_arg: credentials must not contain line breaks
/// (command injection guard).
void validatePop3CommandArg(String label, String value) {
  if (value.contains('\r') || value.contains('\n')) {
    throw Pop3Exception('$label must not contain line breaks');
  }
}

/// parse_uidl_lines: "<number> <uid>" per line.
List<(int, String)> parsePop3UidlLines(String text) {
  final entries = <(int, String)>[];
  for (final line in const LineSplitter().convert(text)) {
    if (line.isEmpty) continue;
    final parts = line.split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) continue;
    final number = int.tryParse(parts[0]);
    if (number == null) {
      throw Pop3Exception('Invalid POP3 UIDL number: ${parts[0]}');
    }
    if (parts.length < 2) {
      throw Pop3Exception('POP3 UIDL response missing UID');
    }
    entries.add((number, parts[1]));
  }
  return entries;
}

/// parse_list_lines: "<number> <size>" per line.
Map<int, int> parsePop3ListLines(String text) {
  final entries = <int, int>{};
  for (final line in const LineSplitter().convert(text)) {
    if (line.isEmpty) continue;
    final parts = line.split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) continue;
    final number = int.tryParse(parts[0]);
    if (number == null) {
      throw Pop3Exception('Invalid POP3 LIST number: ${parts[0]}');
    }
    if (parts.length < 2) {
      throw Pop3Exception('POP3 LIST response missing size');
    }
    final size = int.tryParse(parts[1]);
    if (size == null) {
      throw Pop3Exception('Invalid POP3 LIST size: ${parts[1]}');
    }
    entries[number] = size;
  }
  return entries;
}

const _connectTimeout = Duration(seconds: 15);
const _commandTimeout = Duration(seconds: 45);

/// Buffered line reader over a socket stream. Lines are returned
/// without their CRLF terminator.
class _LineReader {
  _LineReader(Stream<List<int>> stream) {
    _subscription = stream.listen(
      (chunk) {
        _buffer.addAll(chunk);
        _pump();
      },
      onError: (Object e) {
        _error = e;
        _pump();
      },
      onDone: () {
        _done = true;
        _pump();
      },
    );
  }

  final List<int> _buffer = [];
  late final StreamSubscription<List<int>> _subscription;
  Completer<void>? _waiter;
  bool _done = false;
  Object? _error;

  void _pump() {
    final waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) {
      _waiter = null;
      waiter.complete();
    }
  }

  Future<void> cancel() => _subscription.cancel();
  void pauseForTls() => _subscription.pause();

  /// One line as bytes, or null when the connection closed with an
  /// empty buffer.
  Future<List<int>?> readLineBytes() async {
    while (true) {
      final idx = _buffer.indexOf(0x0A);
      if (idx >= 0) {
        var line = _buffer.sublist(0, idx);
        _buffer.removeRange(0, idx + 1);
        if (line.isNotEmpty && line.last == 0x0D) {
          line = line.sublist(0, line.length - 1);
        }
        return line;
      }
      if (_error != null) throw _error!;
      if (_done) {
        if (_buffer.isEmpty) return null;
        final rest = List<int>.from(_buffer);
        _buffer.clear();
        return rest;
      }
      _waiter = Completer<void>();
      await _waiter!.future;
    }
  }
}

class _Pop3Session {
  _Pop3Session(this._socket, this._reader);

  Socket _socket;
  _LineReader _reader;

  Future<String> _readLineString(String operation) async {
    final List<int>? bytes;
    try {
      bytes = await _reader.readLineBytes().timeout(_commandTimeout);
    } on TimeoutException {
      throw Pop3Exception('$operation timed out after 45s');
    }
    if (bytes == null) {
      throw Pop3Exception('POP3 connection closed');
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<String> readStatus(String operation) async {
    final line = await _readLineString(operation);
    if (line.startsWith('+OK')) return line;
    if (line.startsWith('-ERR')) {
      throw Pop3Exception('POP3 server error: $line');
    }
    throw Pop3Exception('Unexpected POP3 response: $line');
  }

  Future<void> _writeCommand(String command) async {
    _socket.add(utf8.encode('$command\r\n'));
    try {
      await _socket.flush().timeout(_commandTimeout);
    } on TimeoutException {
      throw Pop3Exception('POP3 write command timed out after 45s');
    }
  }

  Future<String> command(String command, String operation) async {
    await _writeCommand(command);
    return readStatus(operation);
  }

  /// Multiline response body: lines until a lone '.', dot-unstuffed,
  /// each line re-terminated with CRLF (the Rust byte contract).
  Future<Uint8List> readMultiline(String operation) async {
    final out = BytesBuilder();
    while (true) {
      final List<int>? line;
      try {
        line = await _reader.readLineBytes().timeout(_commandTimeout);
      } on TimeoutException {
        throw Pop3Exception('$operation timed out after 45s');
      }
      if (line == null) {
        throw Pop3Exception(
          'POP3 connection closed during multiline response',
        );
      }
      if (line.length == 1 && line[0] == 0x2E) break;
      final body = line.length >= 2 && line[0] == 0x2E && line[1] == 0x2E
          ? line.sublist(1)
          : line;
      out.add(body);
      out.add(const [0x0D, 0x0A]);
    }
    return out.takeBytes();
  }

  Future<Uint8List> commandMultiline(String command, String operation) async {
    await _writeCommand(command);
    await readStatus(operation);
    return readMultiline(operation);
  }

  Future<void> login(String username, String password) async {
    validatePop3CommandArg('POP3 username', username);
    validatePop3CommandArg('POP3 password', password);
    await command('USER $username', 'POP3 read status');
    await command('PASS $password', 'POP3 read status');
  }

  Future<void> quit() async {
    try {
      await command('QUIT', 'POP3 read status');
    } catch (_) {
      // Best effort, like the Rust provider.
    }
  }

  void destroy() {
    _reader.cancel().ignore();
    _socket.destroy();
  }
}

class Pop3Provider implements Pop3SyncProvider {
  Pop3Provider(this.config);

  @override
  final Pop3Config config;

  bool Function(X509Certificate)? get _badCertificate =>
      config.acceptInvalidCerts ? (_) => true : null;

  Future<_Pop3Session> _connect() async {
    try {
      switch (config.security) {
        case Pop3Security.plain:
          final socket = await Socket.connect(
            config.host,
            config.port,
            timeout: _connectTimeout,
          );
          final session = _Pop3Session(socket, _LineReader(socket));
          await session.readStatus('POP3 read status');
          await session.login(config.username, config.password);
          return session;
        case Pop3Security.tls:
          final socket = await SecureSocket.connect(
            config.host,
            config.port,
            timeout: _connectTimeout,
            onBadCertificate: _badCertificate,
          );
          final session = _Pop3Session(socket, _LineReader(socket));
          await session.readStatus('POP3 read status');
          await session.login(config.username, config.password);
          return session;
        case Pop3Security.startTls:
          final socket = await Socket.connect(
            config.host,
            config.port,
            timeout: _connectTimeout,
          );
          var session = _Pop3Session(socket, _LineReader(socket));
          await session.readStatus('POP3 read status');
          await session.command('STLS', 'POP3 read status');
          // Keep the TCP read side open until secure() takes ownership.
          // Cancelling here terminates the TLS handshake before authentication.
          session._reader.pauseForTls();
          late final SecureSocket secure;
          try {
            secure = await SecureSocket.secure(socket, host: config.host,
                onBadCertificate: _badCertificate);
          } catch (_) {
            socket.destroy();
            rethrow;
          }
          session = _Pop3Session(secure, _LineReader(secure));
          await session.login(config.username, config.password);
          return session;
      }
    } on Pop3Exception {
      rethrow;
    } catch (e) {
      throw Pop3Exception('POP3 connect failed: $e');
    }
  }

  Future<List<Pop3MessageRef>> _listMessages(_Pop3Session session) async {
    final uidlBytes = await session.commandMultiline('UIDL', 'POP3 read status');
    final listBytes = await session.commandMultiline('LIST', 'POP3 read status');
    final uidls = parsePop3UidlLines(utf8.decode(uidlBytes, allowMalformed: true));
    final sizes = parsePop3ListLines(utf8.decode(listBytes, allowMalformed: true));
    final messages = [
      for (final (number, uid) in uidls)
        Pop3MessageRef(number: number, uid: uid, size: sizes[number]),
    ]..sort((a, b) => a.number.compareTo(b.number));
    return messages;
  }

  @override
  Future<(List<Pop3MessageRef>, List<(Pop3MessageRef, Uint8List)>)>
  listAndRetrieveSelected(
    List<Pop3MessageRef> Function(List<Pop3MessageRef> refs) select,
  ) async {
    final session = await _connect();
    try {
      final messages = await _listMessages(session);
      final selected = select(messages);
      final retrieved = <(Pop3MessageRef, Uint8List)>[];
      for (final ref in selected) {
        final raw = await session.commandMultiline(
          'RETR ${ref.number}',
          'POP3 read status',
        );
        retrieved.add((ref, raw));
      }
      return (messages, retrieved);
    } finally {
      await session.quit();
      session.destroy();
    }
  }

  /// test_connection: connect, list, report the message count.
  Future<String> testConnection() async {
    final session = await _connect();
    try {
      final messages = await _listMessages(session);
      return 'POP3 connection successful (${messages.length} messages)';
    } finally {
      await session.quit();
      session.destroy();
    }
  }
}
