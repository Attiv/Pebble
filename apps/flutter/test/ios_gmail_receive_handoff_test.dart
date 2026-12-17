import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/ios_gmail_receive.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/src/core/access.dart';
import 'package:sqlite3/sqlite3.dart';

import 'core/access_test.dart' show splitSchema;
import 'test_lifecycle.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  test('Gmail waiting on network does not retain a shared writer lock or write a late response after scene resignation', () async {
    binding.setTestLifecycleState(AppLifecycleState.resumed);
    final tmp = Directory.systemTemp.createTempSync('pebble-gmail-lock-');
    final dbdir = Directory('${tmp.path}/db')..createSync();
    final file = '${dbdir.path}/pebble.db';
    final db = sqlite3.open(file);
    try {
      for (final stmt in splitSchema(
        File('FINAL_SCHEMA.sql').readAsStringSync(),
      )) {
        db.execute(stmt);
      }
      db.execute('PRAGMA user_version=20');
      db.execute(
        "INSERT INTO accounts(id,email,display_name,provider,oauth_subject,auth_data,created_at,updated_at) VALUES ('fixture','fixture@example.invalid','Fixture','gmail','fixture',X'01',1,1)",
      );
    } finally {
      db.dispose();
    }
    final waiting = Completer<void>();
    final reply = Completer<Map<String, Object>>();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(profileChannel, (m) async {
      if (m.method == 'beginForegroundReceive') return 'synthetic';
      if (m.method == 'endProfileRead') return true;
      if (m.method == 'gmailReceiveGet') {
        if (!waiting.isCompleted) waiting.complete();
        return reply.future;
      }
      throw StateError('Unexpected synthetic method');
    });
    try {
      final receive = IosGmailReceive().receive(
        tmp.path,
        'fixture',
        ticket: 'once',
        active: () => binding.lifecycleState == AppLifecycleState.resumed,
      );
      final error = expectLater(receive, throwsA(anything));
      await waiting.future.timeout(const Duration(seconds: 8));
      expect(await ProfileWriterGuard.tryAcquire(tmp.path), isNull);
      binding.setTestLifecycleState(AppLifecycleState.inactive);
      final next = await ProfileWriterGuard.tryAcquire(tmp.path);
      expect(
        next,
        isNotNull,
        reason: 'Must release lock before any network completion',
      );
      reply.complete({
        'status': 200,
        'body': Uint8List.fromList('{}'.codeUnits),
      });
      await error;
      await next!.release();
      final verify = sqlite3.open(file);
      try {
        expect(
          verify.select('PRAGMA integrity_check').first.values.first,
          'ok',
        );
        expect(
          verify.select('SELECT count(*) AS n FROM messages').first['n'],
          0,
        );
      } finally {
        verify.dispose();
      }
    } finally {
      messenger.setMockMethodCallHandler(profileChannel, null);
      binding.setTestLifecycleState(AppLifecycleState.resumed);
      tmp.deleteSync(recursive: true);
    }
  });
}
