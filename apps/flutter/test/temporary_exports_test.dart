import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/profile_accounts.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() {
    messenger.setMockMethodCallHandler(profileChannel, null);
  });

  Directory expiredExport(String uuid) {
    final dir = Directory('${Directory.systemTemp.path}/pebble-export-$uuid')
      ..createSync();
    final file = File('${dir.path}/copy.pdf')..writeAsStringSync('x');
    final old = DateTime.now().subtract(const Duration(hours: 2));
    file.setLastModifiedSync(old);
    // Directory has no mtime setter in dart:io; use touch(1).
    final stamp =
        '${old.year.toString().padLeft(4, '0')}${old.month.toString().padLeft(2, '0')}${old.day.toString().padLeft(2, '0')}${old.hour.toString().padLeft(2, '0')}${old.minute.toString().padLeft(2, '0')}.${old.second.toString().padLeft(2, '0')}';
    Process.runSync('touch', ['-t', stamp, dir.path]);
    return dir;
  }

  test('startup cleanup prunes expired generated copies', () async {
    final dir = expiredExport('123e4567-e89b-12d3-a456-426614174000');
    messenger.setMockMethodCallHandler(
      profileChannel,
      (_) async => '/fixture/profile',
    );
    await pruneExpiredProfileExports();
    expect(dir.existsSync(), isFalse);
  });

  test('cleanup failures leave startup available and can be retried',
      () async {
    var fail = true;
    messenger.setMockMethodCallHandler(profileChannel, (_) async {
      if (fail) throw StateError('fixture profile unavailable');
      return '/fixture/profile';
    });
    await pruneExpiredProfileExports();
    fail = false;
    await pruneExpiredProfileExports();
  });

  test('failed bootstrap does not dispatch cleanup', () async {
    final dir = expiredExport('223e4567-e89b-12d3-a456-426614174001');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    messenger.setMockMethodCallHandler(
      profileChannel,
      (_) async => throw StateError('fixture profile unavailable'),
    );
    await pruneExpiredProfileExports();
    expect(dir.existsSync(), isTrue);
  });
}
