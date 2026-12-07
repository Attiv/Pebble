import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/push_open_intake.dart';

const _channel = MethodChannel('pebble/test-push-open');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  test('accepts a scoped notification route once and consumes it', () async {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      expect(call.method, 'takePendingPushOpen');
      return {'accountId': 'account-1', 'messageId': 'message-1'};
    });
    final intake = PushOpenIntake(channel: _channel);
    addTearDown(intake.dispose);

    await intake.start();

    final pending = intake.pending!;
    expect(pending.accountId, 'account-1');
    expect(pending.messageId, 'message-1');
    intake.consume(pending);
    expect(intake.pending, isNull);
  });

  test('rejects empty and oversized notification routes', () async {
    messenger.setMockMethodCallHandler(
      _channel,
      (_) async => {'accountId': 'account-1', 'messageId': 'x' * 513},
    );
    final intake = PushOpenIntake(channel: _channel);
    addTearDown(intake.dispose);

    await intake.start();

    expect(intake.pending, isNull);
  });

  test('account-only routes retain no message or remote cursor', () async {
    messenger.setMockMethodCallHandler(
      _channel,
      (_) async => {'accountId': 'account-1', 'cursor': 'PRIVATE_CURSOR'},
    );
    final intake = PushOpenIntake(channel: _channel);
    addTearDown(intake.dispose);

    await intake.start();

    final pending = intake.pending!;
    expect(pending.accountId, 'account-1');
    expect(pending.messageId, isNull);
    intake.consume(pending);
    expect(intake.pending, isNull);
  });

  test(
    'invalid identities cannot fall back to an account-only route',
    () async {
      Map<String, Object?>? route;
      messenger.setMockMethodCallHandler(_channel, (_) async => route);
      final intake = PushOpenIntake(channel: _channel);
      addTearDown(intake.dispose);
      await intake.start();
      for (final invalid in [
        '',
        '   ',
        'a\nb',
        'a\u007fb',
        'a\u0085b',
        'x' * 513,
        42,
        null,
      ]) {
        route = {'accountId': invalid};
        await intake.refresh();
        expect(intake.pending, isNull);
        route = {'accountId': 'account-1', 'messageId': invalid};
        await intake.refresh();
        expect(intake.pending, isNull);
      }
    },
  );

  test(
    'consuming an older request preserves the latest account-only tap',
    () async {
      Map<String, Object?> route = {
        'accountId': 'account-1',
        'messageId': 'message-1',
      };
      messenger.setMockMethodCallHandler(_channel, (_) async => route);
      final intake = PushOpenIntake(channel: _channel);
      addTearDown(intake.dispose);
      await intake.start();
      final old = intake.pending!;
      route = {'accountId': 'account-2'};
      await intake.refresh();
      intake.consume(old);
      expect(intake.pending!.accountId, 'account-2');
      expect(intake.pending!.messageId, isNull);
    },
  );

  testWidgets(
    'warm native notification signals drain an account-scoped route',
    (tester) async {
      Map<String, Object?>? native;
      messenger.setMockMethodCallHandler(_channel, (_) async {
        final route = native;
        native = null;
        return route;
      });
      final intake = PushOpenIntake(channel: _channel);
      addTearDown(intake.dispose);
      await intake.start();
      expect(intake.pending, isNull);
      native = {'accountId': 'ios-account', 'messageId': 'local-message'};
      await messenger.handlePlatformMessage(
        _channel.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('pendingPushOpen'),
        ),
        (_) {},
      );
      await tester.pump();
      expect(intake.pending!.accountId, 'ios-account');
      expect(intake.pending!.messageId, 'local-message');
      intake.consume(intake.pending!);
      await intake.refresh();
      expect(intake.pending, isNull);
    },
  );

  test(
    'clearing a profile discards a delayed native notification route',
    () async {
      final native = Completer<Map<String, Object?>>();
      messenger.setMockMethodCallHandler(_channel, (_) => native.future);
      final intake = PushOpenIntake(channel: _channel);
      addTearDown(intake.dispose);
      final starting = intake.start();
      await Future<void>.delayed(Duration.zero);
      intake.clear();
      native.complete({'accountId': 'old-account', 'messageId': 'old-message'});
      await starting;
      expect(intake.pending, isNull);
    },
  );
}
