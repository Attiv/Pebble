import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/unread_predicate.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('Sent-only and Sent+All Mail are neutral, Inbox/user label and All Mail-only stay unread', () {
    final db = sqlite3.openInMemory();
    addTearDown(db.dispose);
    db.execute(
      'CREATE TABLE messages(id TEXT,account_id TEXT,is_draft INT,is_deleted INT,is_read INT); CREATE TABLE folders(id TEXT,account_id TEXT,role TEXT,remote_id TEXT,name TEXT);CREATE TABLE message_folders(message_id TEXT,folder_id TEXT);',
    );
    for (final (id, role, remote) in [
      ('s', 'sent', 'SENT'),
      ('a', null, 'ALL_MAIL'),
      ('i', 'inbox', 'INBOX'),
      ('u', null, 'my-label'),
    ]) {
      db.execute('INSERT INTO folders VALUES(?,?,?,?,?)', [
        id,
        '1',
        role,
        remote,
        id,
      ]);
    }
    for (final (id, folders) in [
      ('one', ['s']),
      ('two', ['s', 'a']),
      ('three', ['s', 'i']),
      ('four', ['a']),
      ('five', ['s', 'u']),
      ('six', ['i']),
    ]) {
      db.execute('INSERT INTO messages VALUES(?,?,0,0,0)', [id, '1']);
      for (final f in folders) {
        db.execute('INSERT INTO message_folders VALUES(?,?)', [id, f]);
      }
    }
    final found = db
        .select('SELECT id FROM messages m WHERE $platformBadgeUnreadWhere')
        .map((r) => r['id'])
        .toSet();
    expect(
      found,
      Platform.isMacOS
          ? {'three', 'four', 'five', 'six'}
          : {'one', 'two', 'three', 'four', 'five', 'six'},
    );
    expect(
      db
          .select('SELECT count(*) AS n FROM messages WHERE is_read=0')
          .first['n'],
      6,
    );
  });
}
