import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/login_items.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('pebble/test-login-items');
  const settings = LoginItems(channel: channel, supported: true);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var raw = 'notRegistered';
  final calls = <MethodCall>[];

  setUp(() {
    raw = 'notRegistered';
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'openLoginItemsSettings' ? null : raw;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'system reads preserve approval and unavailable states without registering',
    () async {
      for (final entry in {
        'notRegistered': LoginItemStatus.notRegistered,
        'enabled': LoginItemStatus.enabled,
        'registered': LoginItemStatus.registered,
        'requiresApproval': LoginItemStatus.requiresApproval,
        'notFound': LoginItemStatus.notFound,
        'unsupported': LoginItemStatus.unsupported,
        'futureStatus': LoginItemStatus.unknown,
      }.entries) {
        raw = entry.key;
        expect(await settings.read(), entry.value);
      }
      expect(
        calls.every(
          (call) =>
              call.method == 'getLoginItemStatus' && call.arguments == null,
        ),
        isTrue,
      );
      expect(LoginItemStatus.requiresApproval.requested, isTrue);
      expect(LoginItemStatus.registered.requested, isTrue);
      expect(LoginItemStatus.registered, isNot(LoginItemStatus.enabled));
      expect(LoginItemStatus.requiresApproval, isNot(LoginItemStatus.enabled));
      for (final status in [
        LoginItemStatus.unsupported,
        LoginItemStatus.notFound,
        LoginItemStatus.unknown,
      ]) {
        expect(status.canChange, isFalse);
      }
    },
  );

  test(
    'writes carry only the selected boolean and retain actual pending status',
    () async {
      raw = 'requiresApproval';
      expect(await settings.setEnabled(true), LoginItemStatus.requiresApproval);
      raw = 'notRegistered';
      expect(await settings.setEnabled(false), LoginItemStatus.notRegistered);
      expect(calls.map((call) => (call.method, call.arguments)), [
        ('setLoginItemEnabled', true),
        ('setLoginItemEnabled', false),
      ]);
    },
  );

  test(
    'unsupported hosts and missing adapters cannot fabricate an enabled result',
    () async {
      const unsupported = LoginItems(channel: channel, supported: false);
      expect(await unsupported.read(), LoginItemStatus.unsupported);
      expect(await unsupported.setEnabled(true), LoginItemStatus.unsupported);
      await expectLater(unsupported.openSettings(), throwsStateError);
      expect(calls, isEmpty);
      messenger.setMockMethodCallHandler(channel, null);
      expect(await settings.read(), LoginItemStatus.unsupported);
      expect(await settings.setEnabled(true), LoginItemStatus.unsupported);
    },
  );

  test('native errors and malformed responses remain redacted', () async {
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(
        code: 'private',
        message: 'PRIVATE_PATH_OR_SIGNATURE',
      );
    });
    final redacted = predicate(
      (Object? error) =>
          error is StateError && !error.toString().contains('PRIVATE'),
    );
    await expectLater(settings.read(), throwsA(redacted));
    await expectLater(settings.setEnabled(true), throwsA(redacted));
    await expectLater(settings.openSettings(), throwsA(redacted));
    messenger.setMockMethodCallHandler(channel, (_) async => true);
    await expectLater(settings.read(), throwsA(redacted));
  });

  test('approval navigation sends no user-controlled URL or path', () async {
    await settings.openSettings();
    expect(calls, hasLength(1));
    expect(calls.single.method, 'openLoginItemsSettings');
    expect(calls.single.arguments, isNull);
  });
}
