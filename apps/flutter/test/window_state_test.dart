import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/window_state.dart';

const channel = MethodChannel('com.vitta.pebble/window');
const display = WindowGeometry(x: 0, y: 0, width: 1920, height: 1080);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('visibility follows the legacy overlap rule', () {
    expect(
      windowGeometryVisible(
        const WindowGeometry(x: 100, y: 100, width: 800, height: 600),
        const [display],
      ),
      isTrue,
    );
    // Only a sliver remains on the display: not enough to restore.
    expect(
      windowGeometryVisible(
        const WindowGeometry(x: 1850, y: 100, width: 800, height: 600),
        const [display],
      ),
      isFalse,
    );
    // A second display can still hold the window.
    expect(
      windowGeometryVisible(
        const WindowGeometry(x: 2000, y: 100, width: 800, height: 600),
        const [
          display,
          WindowGeometry(x: 1920, y: 0, width: 1920, height: 1080),
        ],
      ),
      isTrue,
    );
    expect(
      WindowGeometry.fromMap(const {'x': 0, 'y': 0, 'width': 40, 'height': 40}),
      isNull,
    );
  });

  group('controller', () {
    final calls = <MethodCall>[];
    String? stored;
    String? written;

    WindowStateController controller({String? saved}) => WindowStateController(
      profileDirectory: () async => '/fixture/profile',
      supported: true,
      settle: const Duration(milliseconds: 20),
      readFile: (_) async => saved,
      writeFile: (_, contents) async => written = contents,
    );

    setUp(() {
      calls.clear();
      stored = null;
      written = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return switch (call.method) {
              'getWindowDisplays' => [display.toMap()],
              'setWindowGeometry' => true,
              _ => null,
            };
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('restore applies a visible saved geometry once', () async {
      final saved = jsonEncode(
        const WindowGeometry(
          x: 120,
          y: 90,
          width: 1100,
          height: 700,
          maximized: true,
        ).toMap(),
      );
      final state = controller(saved: saved);
      await state.restore();
      await state.restore();
      final applied = calls.where((call) => call.method == 'setWindowGeometry');
      expect(applied, hasLength(1));
      expect((applied.single.arguments as Map)['maximized'], isTrue);
      stored = written;
      expect(stored, isNull);
    });

    test('restore skips geometry no display can show', () async {
      final saved = jsonEncode(
        const WindowGeometry(
          x: 4000,
          y: 3000,
          width: 1100,
          height: 700,
        ).toMap(),
      );
      await controller(saved: saved).restore();
      expect(
        calls.where((call) => call.method == 'setWindowGeometry'),
        isEmpty,
      );
    });

    test('settled native changes persist the latest geometry', () async {
      controller(saved: null);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      Future<void> send(Map<String, Object> geometry) async {
        await messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('windowGeometryChanged', geometry),
          ),
          (_) {},
        );
      }

      await send(
        const WindowGeometry(x: 1, y: 2, width: 900, height: 600).toMap(),
      );
      await send(
        const WindowGeometry(x: 30, y: 40, width: 900, height: 600).toMap(),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(written, isNotNull);
      final decoded = jsonDecode(written!) as Map<String, dynamic>;
      expect(decoded['x'], 30);
      expect(decoded['y'], 40);
    });
  });
}
