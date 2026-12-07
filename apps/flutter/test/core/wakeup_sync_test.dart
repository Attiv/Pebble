import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:pebble/src/core/access.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:pebble/src/core/wakeup_sync.dart';

List<String> splitSchema(String sql) {
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in sql.split('\n')) {
    if (line.trim().startsWith('--')) continue;
    buffer.writeln(line);
    if (line.contains('CREATE TRIGGER')) inTrigger = true;
    if (inTrigger) {
      if (line.trim() == 'END;') {
        statements.add(buffer.toString());
        buffer.clear();
        inTrigger = false;
      }
    } else if (line.trim().endsWith(';')) {
      statements.add(buffer.toString());
      buffer.clear();
    }
  }
  final rest = buffer.toString().trim();
  if (rest.isNotEmpty) statements.add(rest);
  return statements;
}

const dekHex =
    '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f';

const rawNewsletter =
    'From: News <newsletter@shop.test>\r\n'
    'Subject: Weekly deals\r\n'
    'Date: Mon, 1 Dec 2026 10:00:00 +0000\r\n'
    'Content-Type: text/plain; charset=utf-8\r\n'
    '\r\n'
    'Deals inside';

const rawUrgent =
    'From: Bob <bob@example.com>\r\n'
    'Subject: Urgent review\r\n'
    'Date: Mon, 1 Dec 2026 11:00:00 +0000\r\n'
    'Content-Type: text/plain; charset=utf-8\r\n'
    '\r\n'
    'Hello from push wakeup';

/// Minimal POP3 server: USER/PASS, UIDL, LIST, RETR, QUIT.
Future<ServerSocket> startFakePop3() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((socket) {
    var buffer = '';
    socket.write('+OK fake ready\r\n');
    socket.listen((data) {
      buffer += utf8.decode(data);
      while (buffer.contains('\r\n')) {
        final end = buffer.indexOf('\r\n');
        final line = buffer.substring(0, end);
        buffer = buffer.substring(end + 2);
        final command = line.split(' ').first.toUpperCase();
        switch (command) {
          case 'USER':
          case 'PASS':
            socket.write('+OK\r\n');
          case 'UIDL':
            socket.write('+OK\r\n1 uid-a\r\n2 uid-b\r\n.\r\n');
          case 'LIST':
            socket.write(
                '+OK\r\n1 ${rawNewsletter.length}\r\n2 ${rawUrgent.length}\r\n.\r\n');
          case 'RETR':
            final raw = line.endsWith('1') ? rawNewsletter : rawUrgent;
            socket.write('+OK\r\n$raw\r\n.\r\n');
          case 'QUIT':
            socket.write('+OK bye\r\n');
          default:
            socket.write('-ERR unknown\r\n');
        }
      }
    });
  });
  return server;
}

void main() {
  late Directory profile;
  late String dbPath;
  late ServerSocket server;

  setUp(() async {
    server = await startFakePop3();
    profile = await Directory.systemTemp.createTemp('pebble_wakeup');
    Directory('${profile.path}/db').createSync();
    dbPath = '${profile.path}/db/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.execute(
      'INSERT INTO accounts (id, email, display_name, color, provider, '
      'auth_data, sync_state, created_at, updated_at, account_label, '
      'provider_display_name, oauth_subject) VALUES '
      "('acc-1', 'alice@example.com', 'Alice', '', 'pop3', NULL, NULL, 1, 1, NULL, NULL, NULL)",
    );
    db.dispose();
    final store = PebbleStoreWriter.open(dbPath);
    final crypto = PebbleCrypto.fromKeyHex(dekHex);
    final creds = CredentialStore(store, crypto);
    await creds.storeAccountAuthData(
      'acc-1',
      Uint8List.fromList(utf8.encode(jsonEncode({
        'imap': {
          'host': '127.0.0.1',
          'port': server.port,
          'username': 'alice',
          'password': 'secret',
          'security': 'plain',
        },
      }))),
    );
    store.insertRule(const RuleRecord(
      id: 'rule-mute',
      name: 'Mute newsletters',
      priority: 1,
      conditions:
          '{"operator":"and","conditions":[{"field":"from","op":"contains","value":"newsletter@"}]}',
      actions: '[{"type":"MarkRead"}]',
      isEnabled: true,
      createdAt: 1,
      updatedAt: 1,
    ));
    store.close();
  });

  tearDown(() async {
    await server.close();
    await profile.delete(recursive: true);
  });

  test('wakeup fetches, stores, flags pending and summarizes', () async {
    final result = await syncWakeupMail(
      dataDir: profile.path,
      dekHex: dekHex,
      accountId: 'acc-1',
    );
    expect(result.ok, isTrue, reason: '${result.error}');
    expect(result.shouldNotify, isTrue);
    expect(result.newCount, 1);
    expect(result.totalUnread, 1);
    expect(result.senderName, 'Bob');
    expect(result.subject, 'Urgent review');
    expect(result.snippet, contains('Hello from push wakeup'));

    final store = PebbleStoreWriter.open(dbPath);
    final messages = store.listFullMessagesByAccount('acc-1', 10, 0);
    expect(messages, hasLength(2));
    final newsletter =
        messages.firstWhere((m) => m.remoteId == 'uid-a');
    expect(newsletter.isRead, isTrue);
    final pending = store.listSearchPending();
    expect(pending, hasLength(2));
    store.close();
  });

  test('second wakeup finds nothing new', () async {
    await syncWakeupMail(
        dataDir: profile.path, dekHex: dekHex, accountId: 'acc-1');
    final result = await syncWakeupMail(
      dataDir: profile.path,
      dekHex: dekHex,
      accountId: 'acc-1',
    );
    expect(result.ok, isTrue);
    expect(result.shouldNotify, isFalse);
    expect(result.newCount, 0);
    expect(result.totalUnread, 1);
  });

  test('busy lease reports the lease error', () async {
    final guard = await ProfileWriterGuard.tryAcquire(profile.path);
    expect(guard, isNotNull);
    final result = await syncWakeupMail(
      dataDir: profile.path,
      dekHex: dekHex,
      accountId: 'acc-1',
    );
    expect(result.ok, isFalse);
    expect(result.error, contains('profile writer lease'));
    await guard!.release();
  });

  test('missing database and account are errors', () async {
    final empty = await Directory.systemTemp.createTemp('pebble_wakeup_empty');
    addTearDown(() => empty.delete(recursive: true));
    final missing = await syncWakeupMail(
      dataDir: empty.path,
      dekHex: dekHex,
      accountId: 'acc-1',
    );
    expect(missing.ok, isFalse);
    expect(missing.error, contains('database not found'));

    final unknown = await syncWakeupMail(
      dataDir: profile.path,
      dekHex: dekHex,
      accountId: 'nope',
    );
    expect(unknown.ok, isFalse);
    expect(unknown.error, contains('not found'));
  });
}
