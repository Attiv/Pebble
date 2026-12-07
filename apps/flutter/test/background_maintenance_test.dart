import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/background_maintenance.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final calls = <MethodCall>[];
  Map<String, Object?>? argumentsResult;

  Future<Object?> handler(MethodCall call) async {
    calls.add(call);
    if (call.method == 'maintenanceArguments') return argumentsResult;
    return null;
  }

  setUp(() {
    calls.clear();
    argumentsResult = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(maintenanceChannel, handler);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(maintenanceChannel, null);
  });

  test('scheduling sync stays silent off Android', () async {
    await const MaintenanceScheduling().sync(scheduled: true);
    await const MaintenanceScheduling().sync(scheduled: false);
    expect(calls, isEmpty);
  });

  test('background entry reports failure without arguments', () async {
    await backgroundMaintenanceMain();
    final complete = calls
        .where((call) => call.method == 'maintenanceComplete')
        .toList();
    expect(complete, hasLength(1));
    expect(complete.single.arguments, {
      'deferred': false,
      'failed': true,
      'snoozesWoken': 0,
    });
  });

  test('background entry reports failure when the bridge cannot run', () async {
    argumentsResult = {'profileDirectory': '/nonexistent/pebble-profile'};
    await backgroundMaintenanceMain();
    final complete = calls
        .where((call) => call.method == 'maintenanceComplete')
        .toList();
    expect(complete, hasLength(1));
    expect(complete.single.arguments, {
      'deferred': false,
      'failed': true,
      'snoozesWoken': 0,
    });
  });

  test('foreground pass reports failure without a profile directory', () async {
    final report = await runForegroundMaintenancePass(
      profileDirectoryLoader: () async => '',
    );
    expect(report, {'deferred': false, 'failed': true, 'snoozesWoken': 0});
  });

  test('foreground pass reports failure when the bridge cannot run', () async {
    final report = await runForegroundMaintenancePass(
      profileDirectoryLoader: () async => '/nonexistent/pebble-profile',
    );
    expect(report, {'deferred': false, 'failed': true, 'snoozesWoken': 0});
  });

  test('registered run handler answers a native maintenance call', () async {
    registerMaintenanceRunHandler();
    const codec = StandardMethodCodec();
    ByteData? reply;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          'com.vitta.pebble/maintenance',
          codec.encodeMethodCall(const MethodCall('runMaintenance')),
          (data) => reply = data,
        );
    expect(reply, isNotNull);
    final result = codec.decodeEnvelope(reply!) as Map<Object?, Object?>;
    expect(result['failed'], isTrue);
    expect(result['deferred'], isFalse);
    expect(result['snoozesWoken'], 0);
  });
}
