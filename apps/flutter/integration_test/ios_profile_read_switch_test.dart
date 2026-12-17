import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/src/facade/ios_profile_read.dart';
import 'package:pebble/src/core/ios_read_guard.dart';
import 'package:sqlite3/sqlite3.dart';

Future<void> _longQuery(String dir) => runProfileRead(dir, () {
  final db = sqlite3.open('$dir/db/pebble.db', mode: OpenMode.readOnly);
  try {
    IosSqliteReadPermit.current!.install(db);
    final stage = File('$dir/.pebble-read-interrupt-stage');
    if (stage.existsSync()) {
      // Same Future, foreground retry on a fresh connection.
      if (db.select('SELECT count(*) AS n FROM accounts').first['n'] != 0) {
        throw StateError('Synthetic mailbox unexpectedly contains an account');
      }
      stage.writeAsStringSync('retried', flush: true);
      return;
    }
    stage.writeAsStringSync('in-query', flush: true);
    db.select(
      'WITH RECURSIVE c(v) AS (SELECT count(*) FROM accounts UNION ALL SELECT v+1 FROM c WHERE v<2000000000) SELECT sum(v) FROM c',
    );
  } finally {
    db.dispose();
  }
});

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Safari-style switch interrupts an in-flight SQLite read; list and writer recover without process restart',
    (tester) async {
      await tester.pumpWidget(
        const CupertinoApp(home: Text('Synthetic Pebble mailbox')),
      );
      await tester.runAsync(() async {
        final dir = await loadProfileDirectory();
        const sim = String.fromEnvironment('PEBBLE_DISPOSABLE_SIMULATOR');
        expect(sim, matches(RegExp(r'^[0-9a-fA-F-]{36}$')));
        expect(dir, contains('/CoreSimulator/Devices/$sim/'));
        final marker = File('$dir/pebble-profile-lifecycle-synthetic');
        if (!marker.existsSync()) {
          expect(
            await profileChannel.invokeMethod<bool>('canCreateFirstProfile'),
            true,
          );
          await profileChannel.invokeMethod<void>('createFirstProfile');
          marker.writeAsStringSync('Synthetic lifecycle test only');
        }
        final stage = File('$dir/.pebble-read-interrupt-stage');
        try {
          expect(
            (await listMessagesFromProfile(
              profileDir: dir,
              limit: 50,
              offset: 0,
            )).messages,
            isEmpty,
          );
          await _longQuery(dir);
          expect(stage.readAsStringSync(), 'retried');
          final end = DateTime.now().add(const Duration(seconds: 45));
          while (WidgetsBinding.instance.lifecycleState !=
                  AppLifecycleState.resumed &&
              DateTime.now().isBefore(end)) {
            await Future<void>.delayed(const Duration(milliseconds: 120));
          }
          expect(
            (await listMessagesFromProfile(
              profileDir: dir,
              limit: 50,
              offset: 0,
            )).messages,
            isEmpty,
          );
          final db = sqlite3.open('$dir/db/pebble.db');
          try {
            db.execute('BEGIN IMMEDIATE; ROLLBACK;');
            expect(
              db.select('PRAGMA integrity_check').first.values.first,
              'ok',
            );
          } finally {
            db.dispose();
          }
        } finally {
          if (stage.existsSync()) stage.deleteSync();
        }
      });
    },
  );
}
