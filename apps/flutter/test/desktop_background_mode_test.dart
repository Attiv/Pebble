import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/desktop_background_mode.dart';
import 'package:shared_preferences/shared_preferences.dart';

// This test double needs mutable failure controls for an immutable platform interface.
// ignore: must_be_immutable
class _MemoryStorage implements SharedPreferencesAsync {
  final values = <String, bool>{};
  bool failWrites = false;
  String? failWriteKey;
  bool failReads = false;
  Completer<void>? readGate;

  @override
  Future<bool?> getBool(String key) async {
    await readGate?.future;
    if (failReads) throw StateError('PRIVATE_READ_ERROR');
    return values[key];
  }

  @override
  Future<void> setBool(String key, bool value) async {
    if (failWrites || key == failWriteKey) {
      throw StateError('PRIVATE_WRITE_ERROR');
    }
    values[key] = value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.vitta.pebble/window-test');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('unsupported platforms keep the background mode inert', () async {
    final mode = DesktopBackgroundMode(channel: channel, supported: false);
    await mode.initialize();
    expect(mode.ready, isTrue);
    expect(mode.enabled, isFalse);
    await mode.setEnabled(true);
    await mode.setStartHiddenToTray(true);
    await mode.completeStartup();
    expect(mode.enabled, isFalse);
    expect(mode.startHiddenToTray, isFalse);
  });

  test(
    'desktop tray mode applies stored preference before enabling the switch',
    () async {
      final storage = _MemoryStorage()
        ..values['pebble-close-to-background'] = true;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      final mode = DesktopBackgroundMode(
        channel: channel,
        storage: storage,
        supported: true,
      );
      await mode.initialize();
      expect(calls.single.method, 'setKeepRunningInBackground');
      expect(calls.single.arguments, isTrue);
      expect(mode.enabled, isTrue);
      await mode.setEnabled(false);
      expect(mode.enabled, isFalse);
      expect(storage.values['pebble-close-to-background'], isFalse);
    },
  );

  test('unavailable tray leaves close-to-background disabled', () async {
    final storage = _MemoryStorage()
      ..values['pebble-close-to-background'] = true;
    messenger.setMockMethodCallHandler(channel, (_) async => false);
    final mode = DesktopBackgroundMode(
      channel: channel,
      storage: storage,
      supported: true,
    );
    await mode.initialize();
    expect(mode.enabled, isFalse);
    expect(mode.ready, isTrue);
  });

  test(
    'legacy behavior import applies only when no Flutter value exists',
    () async {
      final storage = _MemoryStorage();
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      final mode = DesktopBackgroundMode(
        channel: channel,
        storage: storage,
        supported: true,
      );
      await mode.initialize();
      calls.clear();

      expect(await mode.importLegacyPreferenceIfAbsent(true), isTrue);
      expect(storage.values['pebble-close-to-background'], isTrue);
      expect(mode.enabled, isTrue);
      expect(calls.single.arguments, isTrue);

      expect(await mode.importLegacyPreferenceIfAbsent(false), isFalse);
      expect(storage.values['pebble-close-to-background'], isTrue);
      expect(calls, hasLength(1));
    },
  );

  test(
    'legacy behavior import does not save when the native tray rejects it',
    () async {
      final storage = _MemoryStorage();
      messenger.setMockMethodCallHandler(channel, (_) async => false);
      final mode = DesktopBackgroundMode(
        channel: channel,
        storage: storage,
        supported: true,
      );
      await mode.initialize();

      await expectLater(
        mode.importLegacyPreferenceIfAbsent(true),
        throwsStateError,
      );
      expect(storage.values, isEmpty);
    },
  );

  for (final hidden in [false, true]) {
    test('startup forwards saved $hidden preference exactly once', () async {
      final storage = _MemoryStorage()
        ..values['pebble-start-hidden-to-tray'] = hidden;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      final mode = DesktopBackgroundMode(
        channel: channel,
        storage: storage,
        supported: true,
      );
      await mode.completeStartup();
      await mode.completeStartup();
      await mode.initialize();
      expect(
        calls
            .where((call) => call.method == 'completeStartupVisibility')
            .map((call) => call.arguments),
        [hidden],
      );
      expect(mode.startHiddenToTray, hidden);
      expect(storage.values, hasLength(1));
    });
  }

  test(
    'mailto startup reveals the window without erasing hidden preference',
    () async {
      final storage = _MemoryStorage()
        ..values['pebble-start-hidden-to-tray'] = true;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      final mode = DesktopBackgroundMode(
        channel: channel,
        storage: storage,
        supported: true,
      );
      await mode.completeStartup(showWindow: true);
      expect(calls.last.method, 'completeStartupVisibility');
      expect(calls.last.arguments, isFalse);
      expect(storage.values['pebble-start-hidden-to-tray'], isTrue);
    },
  );

  test('failed preference reads request a visible window', () async {
    final storage = _MemoryStorage()..failReads = true;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    final mode = DesktopBackgroundMode(
      channel: channel,
      storage: storage,
      supported: true,
    );
    await mode.completeStartup();
    expect(calls.single.method, 'completeStartupVisibility');
    expect(calls.single.arguments, isFalse);
    expect(mode.startHiddenToTray, isFalse);
  });

  test(
    'failed native initialization overrides a saved hidden startup',
    () async {
      final storage = _MemoryStorage()
        ..values['pebble-start-hidden-to-tray'] = true;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return false;
      });
      final mode = DesktopBackgroundMode(
        channel: channel,
        storage: storage,
        supported: true,
      );
      await mode.completeStartup();
      expect(calls.last.method, 'completeStartupVisibility');
      expect(calls.last.arguments, isFalse);
      expect(storage.values['pebble-start-hidden-to-tray'], isTrue);
    },
  );

  test('changing startup preference never hides the current window', () async {
    final storage = _MemoryStorage();
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    final mode = DesktopBackgroundMode(
      channel: channel,
      storage: storage,
      supported: true,
    );
    await mode.initialize();
    calls.clear();
    await mode.setStartHiddenToTray(true);
    expect(calls.single.method, 'canStartHiddenToTray');
    expect(storage.values['pebble-start-hidden-to-tray'], isTrue);
    await mode.completeStartup();
    expect(calls.last.arguments, isFalse);
    final reopened = DesktopBackgroundMode(
      channel: channel,
      storage: storage,
      supported: true,
    );
    await reopened.initialize();
    expect(reopened.startHiddenToTray, isTrue);
  });

  test(
    'unavailable tray and failed writes do not save startup hiding',
    () async {
      final storage = _MemoryStorage();
      var trayAvailable = false;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method != 'canStartHiddenToTray' || trayAvailable,
      );
      final mode = DesktopBackgroundMode(
        channel: channel,
        storage: storage,
        supported: true,
      );
      await mode.initialize();
      await expectLater(mode.setStartHiddenToTray(true), throwsStateError);
      expect(storage.values, isEmpty);
      trayAvailable = true;
      storage.failWrites = true;
      await expectLater(mode.setStartHiddenToTray(true), throwsStateError);
      expect(mode.startHiddenToTray, isFalse);
      expect(storage.values, isEmpty);
      expect(mode.busy, isFalse);
    },
  );

  for (final existing in [false, true]) {
    test('v2 import preserves existing $existing close preference', () async {
      final storage = _MemoryStorage()
        ..values['pebble-close-to-background'] = existing;
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      final mode = DesktopBackgroundMode(
        channel: channel,
        storage: storage,
        supported: true,
      );
      await mode.initialize();
      expect(
        await mode.importLegacyPreferenceIfAbsent(!existing, startHidden: true),
        isTrue,
      );
      expect(storage.values['pebble-close-to-background'], existing);
      expect(storage.values['pebble-start-hidden-to-tray'], isTrue);
      expect(
        await mode.importLegacyPreferenceIfAbsent(
          !existing,
          startHidden: false,
        ),
        isFalse,
      );
      expect(storage.values['pebble-start-hidden-to-tray'], isTrue);
    });
  }

  test(
    'v2 import preserves a saved startup value while importing close behavior',
    () async {
      final storage = _MemoryStorage()
        ..values['pebble-start-hidden-to-tray'] = false;
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      final mode = DesktopBackgroundMode(
        channel: channel,
        storage: storage,
        supported: true,
      );
      await mode.initialize();
      expect(
        await mode.importLegacyPreferenceIfAbsent(true, startHidden: true),
        isTrue,
      );
      expect(storage.values['pebble-start-hidden-to-tray'], isFalse);
      expect(storage.values['pebble-close-to-background'], isTrue);
    },
  );

  test('cancelled import blocks concurrent edits and cannot dispatch stale preferences', () async {
    final storage = _MemoryStorage()
      ..values['pebble-close-to-background'] = false;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    final mode = DesktopBackgroundMode(
      channel: channel,
      storage: storage,
      supported: true,
    );
    await mode.initialize();
    calls.clear();
    var current = true;
    storage.readGate = Completer<void>();
    final importing = mode.importLegacyPreferenceIfAbsent(
      true,
      startHidden: true,
      isCurrent: () => current,
    );
    await mode.setEnabled(true);
    expect(mode.enabled, isFalse);
    current = false;
    storage.readGate!.complete();
    await expectLater(importing, throwsStateError);
    expect(calls, isEmpty);
    expect(storage.values, {'pebble-close-to-background': false});
    expect(mode.busy, isFalse);
  });

  test(
    'failed close preference storage restores acknowledged native behavior',
    () async {
      final storage = _MemoryStorage()
        ..values['pebble-close-to-background'] = false;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      final mode = DesktopBackgroundMode(
        channel: channel,
        storage: storage,
        supported: true,
      );
      await mode.initialize();
      calls.clear();
      storage.failWrites = true;
      await expectLater(mode.setEnabled(true), throwsStateError);
      expect(calls.map((call) => call.arguments), [true, false]);
      expect(mode.enabled, isFalse);
      expect(storage.values['pebble-close-to-background'], isFalse);
    },
  );

  test('partial import keeps committed close behavior and retries only missing startup preference', () async {
    final storage = _MemoryStorage();
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    final mode = DesktopBackgroundMode(
      channel: channel,
      storage: storage,
      supported: true,
    );
    await mode.initialize();
    calls.clear();
    storage.failWriteKey = 'pebble-start-hidden-to-tray';
    await expectLater(
      mode.importLegacyPreferenceIfAbsent(true, startHidden: true),
      throwsStateError,
    );
    expect(storage.values, {'pebble-close-to-background': true});
    expect(mode.enabled, isTrue);
    expect(mode.startHiddenToTray, isFalse);
    calls.clear();
    storage.failWriteKey = null;
    expect(
      await mode.importLegacyPreferenceIfAbsent(false, startHidden: true),
      isTrue,
    );
    expect(calls.single.method, 'canStartHiddenToTray');
    expect(storage.values, {
      'pebble-close-to-background': true,
      'pebble-start-hidden-to-tray': true,
    });
  });

  test(
    'tray menu labels and attention use the native window channel',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      final mode = DesktopBackgroundMode(channel: channel, supported: true);
      await mode.setTrayMenuLabels(show: 'Show', hide: 'Hide', quit: 'Quit');
      await mode.setTrayAttention(true);
      await mode.setTrayAttention(false);
      expect(calls.map((call) => call.method), [
        'setTrayMenuLabels',
        'setTrayAttention',
        'setTrayAttention',
      ]);
      expect(calls.first.arguments, {
        'show': 'Show',
        'hide': 'Hide',
        'quit': 'Quit',
      });
      expect(calls[1].arguments, isTrue);
      expect(calls[2].arguments, isFalse);
    },
  );
}
