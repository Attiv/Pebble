import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/credential_changes.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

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

void main() {
  late Directory dir;
  late String dbPath;
  late PebbleStoreWriter store;
  late CredentialStore creds;
  final notified = <List<String>>[];

  CredentialChangeDetector detector() => CredentialChangeDetector(
        store,
        creds,
        onChanged: (ids) async => notified.add(ids),
      );

  void insertAccount(String id, int createdAt) {
    final db = sqlite3.open(dbPath);
    db.execute('PRAGMA busy_timeout = 5000');
    db.execute(
      'INSERT INTO accounts (id, email, display_name, color, provider, '
      'auth_data, sync_state, created_at, updated_at, account_label, '
      'provider_display_name, oauth_subject) VALUES '
      '(?, ?, ?, ?, ?, NULL, NULL, ?, ?, NULL, NULL, NULL)',
      [id, '$id@example.com', 'Name', '', 'gmail', createdAt, createdAt],
    );
    db.dispose();
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_cred_changes');
    dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.dispose();
    store = PebbleStoreWriter.open(dbPath);
    creds = CredentialStore(store, PebbleCrypto.fromKeyHex('09' * 32));
    notified.clear();
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  test('first sight baselines silently; refresh is not a change; rotation is', () async {
    insertAccount('a1', 1);
    await creds.storeAccountAuthData(
      'a1',
      utf8.encode(jsonEncode({
        'access_token': 'tok-1',
        'refresh_token': 'ref-1',
        'expires_at': 100,
        'scopes': ['mail'],
      })),
    );
    expect(await detector().detectExternalCredentialChanges(), isEmpty);
    expect(notified, isEmpty);
    // Token refresh rewrites the record but changes no credential.
    await creds.storeAccountAuthData(
      'a1',
      utf8.encode(jsonEncode({
        'access_token': 'tok-2',
        'refresh_token': 'ref-1',
        'expires_at': 200,
        'scopes': ['mail'],
      })),
    );
    expect(await detector().detectExternalCredentialChanges(), isEmpty);
    expect(notified, isEmpty);
    // Refresh-token rotation is a real change.
    await creds.storeAccountAuthData(
      'a1',
      utf8.encode(jsonEncode({
        'access_token': 'tok-3',
        'refresh_token': 'ref-2',
        'expires_at': 300,
        'scopes': ['mail'],
      })),
    );
    expect(await detector().detectExternalCredentialChanges(), ['a1']);
    expect(notified, [
      ['a1']
    ]);
    // And the new baseline sticks.
    expect(await detector().detectExternalCredentialChanges(), isEmpty);
  });

  test('password change and record removal both register', () async {
    insertAccount('a1', 1);
    insertAccount('a2', 2);
    await creds.storeAccountAuthData('a1', utf8.encode('{"imap":{"password":"p1"}}'));
    await creds.storeAccountAuthData('a2', utf8.encode('{"imap":{"password":"q1"}}'));
    expect(await detector().detectExternalCredentialChanges(), isEmpty);
    await creds.storeAccountAuthData('a1', utf8.encode('{"imap":{"password":"p2"}}'));
    final db = sqlite3.open(dbPath);
    db.execute('PRAGMA busy_timeout = 5000');
    db.execute('UPDATE accounts SET auth_data = NULL WHERE id = ?', ['a2']);
    db.dispose();
    expect(await detector().detectExternalCredentialChanges(), ['a1', 'a2']);
  });

  test('non-json records fingerprint raw bytes; deleted accounts prune', () async {
    insertAccount('a1', 1);
    await creds.storeAccountAuthData('a1', const [1, 2, 3]);
    expect(await detector().detectExternalCredentialChanges(), isEmpty);
    await creds.storeAccountAuthData('a1', const [1, 2, 4]);
    expect(await detector().detectExternalCredentialChanges(), ['a1']);
    final db = sqlite3.open(dbPath);
    db.execute('PRAGMA busy_timeout = 5000');
    db.execute('DELETE FROM accounts WHERE id = ?', ['a1']);
    db.dispose();
    expect(await detector().detectExternalCredentialChanges(), isEmpty);
    final stored = await creds.loadSecureUserData(credentialFingerprintsKey);
    expect(utf8.decode(stored!), '{}');
  });
}
