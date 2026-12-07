import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import 'test_lifecycle.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferencesAsyncPlatform.instance =
      InMemorySharedPreferencesAsync.empty();
  setUp(() async {
    binding.setTestLifecycleState(AppLifecycleState.resumed);
    await SharedPreferencesAsync().clear();
    // The Dart core resolves the profile directory through this
    // channel; without a handler the call never completes under
    // FakeAsync and pages with loading indicators never settle.
    // Individual tests may replace this handler with their own.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.vitta.pebble/profile'),
          (call) async {
            if (call.method == 'getProfileDirectory') {
              return '/fixture/profile';
            }
            throw MissingPluginException();
          },
        );
  });
  await testMain();
}
