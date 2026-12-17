import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/ios_read_guard.dart';
import 'package:pebble/src/facade/ios_profile_read.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('synthetic/foreground-profile');
  final binding =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => binding.setMockMethodCallHandler(channel, null));
  Future<int> run(
    IosSqliteReadPermit permit,
    FutureOr<int> Function() read,
  ) async => read();
  const ticket = {'id': 'fixture', 'progress': 0, 'context': 0};
  test('native background gate refuses entry before any SQLite work', () async {
    final calls = <String>[];
    binding.setMockMethodCallHandler(channel, (m) async {
      calls.add(m.method);
      return null;
    });
    await expectLater(
      admitIosProfileRead<int>(
        '/fixture',
        () => fail('read was called'),
        channel: channel,
        worker: run,
      ),
      throwsA(isA<Exception>()),
    );
    expect(calls, ['beginProfileRead']);
  });
  test(
    'interrupted or stale worker result is rejected after releasing ticket',
    () async {
      final calls = <String>[];
      binding.setMockMethodCallHandler(channel, (m) async {
        calls.add(m.method);
        if (m.method == 'beginProfileRead') return ticket;
        expect(m.arguments, 'fixture');
        return true;
      });
      await expectLater(
        admitIosProfileRead<int>(
          '/fixture',
          () => 7,
          channel: channel,
          worker: run,
        ),
        throwsA(isA<Exception>()),
      );
      expect(calls, ['beginProfileRead', 'endProfileRead']);
    },
  );
  test(
    'SQLite errors also release ticket and keep their original type',
    () async {
      final calls = <String>[];
      binding.setMockMethodCallHandler(channel, (m) async {
        calls.add(m.method);
        return m.method == 'beginProfileRead' ? ticket : false;
      });
      await expectLater(
        admitIosProfileRead<int>(
          '/fixture',
          () => throw const FormatException('synthetic'),
          channel: channel,
          worker: run,
        ),
        throwsFormatException,
      );
      expect(calls, ['beginProfileRead', 'endProfileRead']);
    },
  );
}
