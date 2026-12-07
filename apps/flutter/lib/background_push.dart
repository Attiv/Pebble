import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'src/core/wakeup_sync.dart';

/// Headless entry point for Android FCM data messages. The native
/// messaging service deposits the profile key in the process
/// environment (PebbleKeystore) before starting this engine, exactly
/// as for the maintenance worker; arguments and the result travel
/// over the push wakeup channel.
const pushWakeupChannel = MethodChannel('com.vitta.pebble/push_wakeup');

@pragma('vm:entry-point')
Future<void> backgroundPushMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  Map<String, Object?> result;
  var accountId = '';
  try {
    final arguments =
        await pushWakeupChannel.invokeMapMethod<String, Object?>(
      'pushArguments',
    );
    final profileDirectory = arguments?['profileDirectory'] as String?;
    accountId = arguments?['accountId'] as String? ?? '';
    final dekHex = Platform.environment['PEBBLE_MOBILE_DEK_HEX'];
    if (profileDirectory == null ||
        profileDirectory.isEmpty ||
        accountId.isEmpty ||
        dekHex == null ||
        dekHex.isEmpty) {
      result = WakeupSyncResult.failure(accountId, 'Missing wakeup arguments')
          .toMap();
    } else {
      final sync = await syncWakeupMail(
        dataDir: profileDirectory,
        dekHex: dekHex,
        accountId: accountId,
        cursorHint: arguments?['cursor'] as String?,
      );
      result = sync.toMap();
    }
  } catch (error) {
    result = WakeupSyncResult.failure(accountId, '$error').toMap();
  }
  try {
    await pushWakeupChannel.invokeMethod<void>('pushWakeupComplete', result);
  } catch (_) {
    // The service also finishes on its own timeout.
  }
}
