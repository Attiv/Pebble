import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/imap_provider.dart';

// Use a real provider connection: provider fakes miss command-target encoding.
class MailboxServer {
  MailboxServer(
    this.server, {
    required this.copyFallback,
    required this.targetMailbox,
    required this.separator,
    required this.utf8Enabled,
  });

  final ServerSocket server;
  final bool copyFallback;
  // The path exactly as it is returned in LIST and persisted as remoteId.
  final String targetMailbox;
  final String separator;
  final bool utf8Enabled;
  final commands = <String>[];
  bool rejectReadStores = false;
  final sockets = <Socket>[];

  static Future<MailboxServer> start({
    bool copyFallback = false,
    required String targetMailbox,
    String separator = '/',
    bool utf8Enabled = false,
  }) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final fixture = MailboxServer(
      server,
      copyFallback: copyFallback,
      targetMailbox: targetMailbox,
      separator: separator,
      utf8Enabled: utf8Enabled,
    );
    server.listen(fixture.accept);
    return fixture;
  }

  String get _capabilities =>
      'IMAP4rev1 UIDPLUS MOVE${utf8Enabled ? ' UTF8=ACCEPT' : ''}';

  void accept(Socket socket) {
    sockets.add(socket);
    socket.write('* OK [CAPABILITY $_capabilities] Fixture ready\r\n');
    String? appendTag;
    final appendBody = StringBuffer();
    socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          if (appendTag != null) {
            appendBody.write('$line\r\n');
            if (appendBody.length >= appendLength) {
              socket.write('$appendTag OK APPEND completed\r\n');
              appendTag = null;
            }
            return;
          }
          commands.add(line);
          final separatorIndex = line.indexOf(' ');
          if (separatorIndex < 0) return;
          final tag = line.substring(0, separatorIndex);
          final command = line.substring(separatorIndex + 1);
          if (command == 'CAPABILITY') {
            socket.write(
              '* CAPABILITY $_capabilities\r\n$tag OK CAPABILITY\r\n',
            );
          } else if (command.startsWith('LOGIN ')) {
            socket.write('$tag OK LOGIN\r\n');
          } else if (command.startsWith('LIST ')) {
            socket.write(
              '* LIST (\\HasNoChildren) "$separator" "INBOX"\r\n'
              '* LIST (\\HasNoChildren \\Trash) "$separator" "$targetMailbox"\r\n'
              '$tag OK LIST\r\n',
            );
          } else if (command.startsWith('SELECT ')) {
            final mailbox = command.substring(7).replaceAll('"', '');
            if (mailbox != 'INBOX' && mailbox != targetMailbox) {
              socket.write('$tag NO [TRYCREATE] Folder not exist\r\n');
            } else {
              socket.write(
                '* 1 EXISTS\r\n* 0 RECENT\r\n'
                '* OK [UIDVALIDITY 1] UIDs valid\r\n'
                '* OK [UIDNEXT 100] Next UID\r\n'
                '$tag OK [READ-WRITE] SELECT\r\n',
              );
            }
          } else if (command.startsWith('UID MOVE ') ||
              command.startsWith('UID COPY ')) {
            if (copyFallback && command.startsWith('UID MOVE ')) {
              socket.write('$tag BAD MOVE unsupported\r\n');
            } else if (_lastPathArgument(command) != targetMailbox) {
              socket.write('$tag NO [TRYCREATE] Folder not exist\r\n');
            } else {
              socket.write('$tag OK [COPYUID 1 42 77] moved\r\n');
            }
          } else if (command.startsWith('UID SEARCH ')) {
            socket.write('* SEARCH\r\n$tag OK SEARCH\r\n');
          } else if (command.startsWith('UID STORE ') && rejectReadStores) {
            socket.write('$tag NO write not accepted\r\n');
          } else if (command.startsWith('UID STORE ') || command == 'EXPUNGE') {
            socket.write('$tag OK completed\r\n');
          } else if (command.startsWith('APPEND ')) {
            final mailbox = _appendMailbox(command);
            if (mailbox != targetMailbox) {
              socket.write('$tag NO [TRYCREATE] Folder not exist\r\n');
            } else {
              appendTag = tag;
              appendLength = int.parse(
                RegExp(r'\{(\d+)\}$').firstMatch(command)![1]!,
              );
              appendBody.clear();
              socket.write('+ ready for literal\r\n');
            }
          } else if (command == 'LOGOUT') {
            socket.write('* BYE closing\r\n$tag OK LOGOUT\r\n');
          } else {
            socket.write('$tag BAD Unexpected command\r\n');
          }
        });
  }

  static String _lastPathArgument(String command) =>
      command.substring(command.lastIndexOf(' ') + 1).replaceAll('"', '');

  static String _appendMailbox(String command) {
    final appendIndex = command.indexOf('APPEND ');
    final arguments = command.substring(appendIndex + 'APPEND '.length);
    final flagsIndex = arguments.indexOf(' (');
    return (flagsIndex < 0 ? arguments : arguments.substring(0, flagsIndex))
        .replaceAll('"', '');
  }

  int appendLength = 0;

  Future<void> close() async {
    for (final socket in sockets) {
      socket.destroy();
    }
    await server.close();
  }
}

class _MailboxCase {
  const _MailboxCase(
    this.name,
    this.targetMailbox,
    this.separator, {
    this.utf8Enabled = false,
  });

  final String name;
  final String targetMailbox;
  final String separator;
  final bool utf8Enabled;
}

void main() {
  const mailboxCases = <_MailboxCase>[
    _MailboxCase('ASCII Trash', 'Trash', '/'),
    _MailboxCase('modified UTF-7 ampersand', 'A&-B', '/'),
    _MailboxCase('modified UTF-7 Chinese mailbox', '&XfJSIJZk-', '/'),
    // "父目录" is &cjZ27l9V- in modified UTF-7; keep this parent encoded.
    _MailboxCase('nested Chinese parent', '&cjZ27l9V-/Trash', '/'),
    _MailboxCase('dot hierarchy separator', 'Archive.Trash', '.'),
    _MailboxCase('UTF-8 Chinese mailbox', '已删除', '/', utf8Enabled: true),
  ];

  late MailboxServer server;
  late ImapProvider provider;

  Future<void> connect({
    required _MailboxCase mailbox,
    required bool copyFallback,
    required bool warmCache,
  }) async {
    server = await MailboxServer.start(
      copyFallback: copyFallback,
      targetMailbox: mailbox.targetMailbox,
      separator: mailbox.separator,
      utf8Enabled: mailbox.utf8Enabled,
    );
    provider = ImapProvider(
      ImapConfig(
        host: '127.0.0.1',
        port: server.server.port,
        username: 'fixture',
        password: 'fixture-password',
        security: ImapSecurity.plain,
      ),
    );
    addTearDown(() async {
      await provider.disconnect();
      await server.close();
    });
    await provider.connect();
    if (warmCache) await provider.listFolders('fixture-account');
  }

  for (final mailbox in mailboxCases) {
    for (final warmCache in [false, true]) {
      for (final copyFallback in [false, true]) {
        test(
          'move to ${mailbox.name} with cache=$warmCache and copy=$copyFallback',
          () async {
            await connect(
              mailbox: mailbox,
              copyFallback: copyFallback,
              warmCache: warmCache,
            );
            final uid = await provider.moveMessageWithDedup(
              'INBOX',
              42,
              mailbox.targetMailbox,
              '<fixture@example.invalid>',
            );
            expect(uid, 77);
            final moves = server.commands.where(
              (line) => line.contains('UID MOVE '),
            );
            expect(
              MailboxServer._lastPathArgument(moves.single),
              mailbox.targetMailbox,
            );
            if (copyFallback) {
              final copies = server.commands.where(
                (line) => line.contains('UID COPY '),
              );
              expect(
                MailboxServer._lastPathArgument(copies.single),
                mailbox.targetMailbox,
              );
              final stores = server.commands.where(
                (line) => line.contains('UID STORE '),
              );
              expect(
                stores.single,
                endsWith(r'UID STORE 42 +FLAGS (\Deleted)'),
              );
              expect(stores.single, isNot(contains('+FLAGS.SILENT')));
            }
          },
        );
      }

      test('append to ${mailbox.name} with cache=$warmCache', () async {
        await connect(
          mailbox: mailbox,
          copyFallback: false,
          warmCache: warmCache,
        );
        await provider.appendDraftMessage(
          mailbox.targetMailbox,
          'Subject: fixture\r\n\r\nbody\r\n',
          const ['\\Draft'],
        );
        final appends = server.commands.where(
          (line) => line.contains('APPEND '),
        );
        expect(
          MailboxServer._appendMailbox(appends.single),
          mailbox.targetMailbox,
        );
      });
    }
  }
}
