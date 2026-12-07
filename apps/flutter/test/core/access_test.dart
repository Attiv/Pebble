import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:pebble/src/core/access.dart';
import 'package:pebble/src/core/gmail_provider.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/outlook_provider.dart';
import 'package:pebble/src/core/pending_remote.dart';
import 'package:pebble/src/core/raw_message.dart';
import 'package:pebble/src/core/session.dart';
import 'package:pebble/src/core/store_write.dart';

List<String> splitSchema(String sql) {
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in sql.split('\n')) {
    if (line.trimLeft().startsWith('--')) continue;
    buffer.writeln(line);
    final upper = line.toUpperCase();
    if (upper.contains('CREATE TRIGGER')) inTrigger = true;
    if (inTrigger) {
      if (line.trim() == 'END;') {
        statements.add(buffer.toString());
        buffer.clear();
        inTrigger = false;
      }
    } else if (line.trimRight().endsWith(';')) {
      statements.add(buffer.toString());
      buffer.clear();
    }
  }
  final rest = buffer.toString().trim();
  if (rest.isNotEmpty) statements.add(rest);
  return statements;
}

class _NoRemoteConnector extends MailConnector {
  @override
  Future<GmailProvider> connectGmail(String accountId) =>
      throw StateError('No remote connections in access tests');

  @override
  Future<OutlookProvider> connectOutlook(String accountId) =>
      throw StateError('No remote connections in access tests');

  @override
  Future<ImapWriteProvider> connectImap(String accountId) =>
      throw StateError('No remote connections in access tests');
}

void main() {
  late Directory profileDir;
  late String dbPath;

  Future<SuspendableMailSession> fixture() async {
    profileDir = await Directory.systemTemp.createTemp('pebble-access-');
    final dbDir = Directory('${profileDir.path}/db')..createSync();
    dbPath = '${dbDir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.dispose();
    await File('${profileDir.path}/profile-id')
        .writeAsString('handoff-fixture');
    final session = MailSession(
      store: PebbleStoreWriter.open(dbPath),
      connector: _NoRemoteConnector(),
      loadImapConfig: (_) async => throw StateError('unused'),
    );
    return SuspendableMailSession(
      session: session,
      profileDir: profileDir.path,
      profileIdentity: await readProfileIdentity(profileDir.path),
      guard: await ProfileWriterGuard.tryAcquire(profileDir.path),
      reopenStore: () async => PebbleStoreWriter.open(dbPath),
      stopAllSyncs: () async {},
    );
  }

  tearDown(() async {
    if (await profileDir.exists()) {
      await profileDir.delete(recursive: true);
    }
  });

  test('writer guard is exclusive and keeps the lock file', () async {
    profileDir = await Directory.systemTemp.createTemp('pebble-guard-');
    final first = await ProfileWriterGuard.tryAcquire(profileDir.path);
    expect(first, isNotNull);
    expect(await ProfileWriterGuard.tryAcquire(profileDir.path), isNull);
    await first!.release();
    final reopened = await ProfileWriterGuard.tryAcquire(profileDir.path);
    expect(reopened, isNotNull);
    await reopened!.release();
    expect(File('${profileDir.path}/.pebble-client.lock').existsSync(),
        isTrue);
    await expectLater(ProfileWriterGuard.tryAcquire('relative-profile'),
        throwsArgumentError);
    await expectLater(
        ProfileWriterGuard.tryAcquire('${profileDir.path}/missing'),
        throwsArgumentError);
  });

  test('handoff rejects new calls and waits for active calls', () async {
    final session = await fixture();
    final active = session.active();
    var suspendDone = false;
    final pausing = session.suspend().then((_) => suspendDone = true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(suspendDone, isFalse);
    expect(() => session.active(), throwsA(isA<MailValidationError>()));
    // The lease is still ours until the active handle closes.
    expect(await ProfileWriterGuard.tryAcquire(profileDir.path), isNull);
    active.close();
    await pausing;
    expect(suspendDone, isTrue);
    expect(session.isSuspended, isTrue);
    expect(session.holdsWriterLease, isFalse);

    final background =
        await ProfileWriterGuard.tryAcquire(profileDir.path);
    expect(background, isNotNull);
    await expectLater(session.resume(), throwsA(isA<MailValidationError>()));
    expect(() => session.active(), throwsA(isA<MailValidationError>()));
    await background!.release();
    await session.resume();
    expect(session.isSuspended, isFalse);
    final again = session.active();
    again.close();
    expect(await ProfileWriterGuard.tryAcquire(profileDir.path), isNull);
    await session.suspend();
  });

  test('resume of an active session does not wait for handles', () async {
    final session = await fixture();
    final active = session.active();
    await session.resume().timeout(const Duration(seconds: 2));
    active.close();
    await session.suspend();
    await session.resume();
    final next = session.active();
    next.close();
    await session.suspend();
  });

  test('changed profile identity cannot resume', () async {
    final session = await fixture();
    await session.suspend();
    await File('${profileDir.path}/profile-id')
        .writeAsString('replacement-profile');
    await expectLater(session.resume(), throwsA(isA<MailValidationError>()));
    expect(() => session.active(), throwsA(isA<MailValidationError>()));
    // The failed resume released its lease attempt.
    final other = await ProfileWriterGuard.tryAcquire(profileDir.path);
    expect(other, isNotNull);
    await other!.release();
    await File('${profileDir.path}/profile-id')
        .writeAsString('handoff-fixture');
    await session.resume();
    final active = session.active();
    active.close();
    await session.suspend();
  });

  test('profile identity reading bounds', () async {
    profileDir = await Directory.systemTemp.createTemp('pebble-ident-');
    expect(await readProfileIdentity(profileDir.path), isNull);
    await File('${profileDir.path}/profile-id')
        .writeAsBytes(Uint8List(4097));
    await expectLater(readProfileIdentity(profileDir.path),
        throwsA(isA<MailValidationError>()));
    await File('${profileDir.path}/profile-id').writeAsString('abc');
    expect(await readProfileIdentity(profileDir.path), [97, 98, 99]);
  });
}
