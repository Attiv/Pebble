import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/ios_read_guard.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('an admitted read really interrupts SQLite and releases a rollback-journal lock', () {
    final dir = Directory.systemTemp.createTempSync('pebble-read-cancel-');
    final file = '${dir.path}/synthetic.db';
    final writer = sqlite3.open(file);
    final reader = sqlite3.open(file, mode: OpenMode.readOnly);
    var callbacks = 0;
    final stop = NativeCallable<Int32 Function(Pointer<Void>)>.isolateLocal(
      (Pointer<Void> _) => ++callbacks >= 4 ? 1 : 0,
      exceptionalReturn: 1,
    );
    try {
      writer.execute('CREATE TABLE t (v INTEGER); INSERT INTO t VALUES(1)');
      final permit = IosSqliteReadPermit(stop.nativeFunction.address, 0);
      permit.scope(() {
        permit.install(reader);
        expect(
          () => reader.select(
            'WITH RECURSIVE c(v) AS (SELECT v FROM t UNION ALL SELECT v+1 FROM c WHERE v < 1000000) SELECT sum(v) FROM c',
          ),
          throwsA(
            isA<SqliteException>().having(
              (e) => e.resultCode,
              'SQLITE_INTERRUPT',
              9,
            ),
          ),
        );
      });
      reader.dispose();
      writer.execute('BEGIN EXCLUSIVE; INSERT INTO t VALUES(2); COMMIT');
      expect(writer.select('PRAGMA integrity_check').first.values.first, 'ok');
      expect(writer.select('SELECT SUM(v) s FROM t').first['s'], 3);
      expect(callbacks, greaterThanOrEqualTo(4));
    } finally {
      writer.dispose();
      stop.close();
      dir.deleteSync(recursive: true);
    }
  });
}
