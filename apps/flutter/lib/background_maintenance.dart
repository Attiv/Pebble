import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'profile_accounts.dart';
import 'src/core/core_session.dart';
import 'src/facade/writable_profile.dart' show resolveProfileDekHex;

/// Native unattended-maintenance bridge. The foreground engine uses it
/// only to schedule or cancel native work; the background engine created
/// by the native worker uses it to fetch its arguments and to report
/// completion.
const maintenanceChannel = MethodChannel('com.vitta.pebble/maintenance');

/// Foreground handle for the native unattended-maintenance schedule.
/// Android schedules through WorkManager and iOS through BGTaskScheduler;
/// other platforms have no native scheduler. Scheduling is best-effort:
/// when the native side is unavailable, the foreground timers keep
/// covering due work while the app is alive.
class MaintenanceScheduling {
  const MaintenanceScheduling({this.channel = maintenanceChannel});

  final MethodChannel channel;

  Future<void> sync({required bool scheduled}) async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    try {
      await channel.invokeMethod<void>('setScheduled', {
        'scheduled': scheduled,
      });
    } catch (_) {
      // The native scheduler is an accelerator, never a requirement.
    }
  }
}

/// Runs one unattended pass for the iOS background task, which fires
/// inside the main engine instead of a headless one. The pass opens its
/// own short-lived session, so it stays correct while the foreground
/// session is suspended; a busy writer lease reports `deferred` instead
/// of failing.
Future<Map<String, Object?>> runForegroundMaintenancePass({
  Future<String> Function()? profileDirectoryLoader,
  String? pushToken,
}) async {
  var deferred = false;
  var failed = false;
  var snoozesWoken = 0;
  try {
    final directory = await (profileDirectoryLoader ?? loadProfileDirectory)();
    if (directory.isEmpty) {
      failed = true;
    } else {
      // iOS foreground and BGTask share this engine and its native grant.
      final dekHex = Platform.isIOS
          ? await resolveProfileDekHex()
          : Platform.environment['PEBBLE_MOBILE_DEK_HEX'];
      if (dekHex == null || dekHex.isEmpty) {
        failed = true;
      } else {
        final outcome = await runUnattendedMaintenancePass(
          profileDir: directory,
          dekHex: dekHex,
          pushToken: pushToken,
        );
        deferred = outcome.deferred;
        snoozesWoken = outcome.report?.wokenSnoozes ?? 0;
      }
    }
  } catch (_) {
    failed = true;
  }
  return {'deferred': deferred, 'failed': failed, 'snoozesWoken': snoozesWoken};
}

var _maintenanceRunHandlerRegistered = false;

/// Answers native `runMaintenance` calls (iOS BGTaskScheduler) on the
/// maintenance channel. Registered once from `main`, which runs in every
/// launch, including a background launch for a refresh task.
void registerMaintenanceRunHandler() {
  if (_maintenanceRunHandlerRegistered) return;
  _maintenanceRunHandlerRegistered = true;
  maintenanceChannel.setMethodCallHandler((call) async {
    if (call.method != 'runMaintenance') return null;
    final arguments = call.arguments as Map<Object?, Object?>?;
    return runForegroundMaintenancePass(
      pushToken: arguments?['pushToken'] as String?,
    );
  });
}

/// Background entry point invoked by the Android maintenance worker in a
/// headless engine. Arguments arrive over [maintenanceChannel] because
/// the foreground-only profile channel is not registered in this engine.
@pragma('vm:entry-point')
Future<void> backgroundMaintenanceMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  var deferred = false;
  var failed = false;
  var snoozesWoken = 0;
  try {
    final arguments = await maintenanceChannel.invokeMapMethod<String, Object?>(
      'maintenanceArguments',
    );
    final profileDirectory = arguments?['profileDirectory'] as String?;
    if (profileDirectory == null || profileDirectory.isEmpty) {
      failed = true;
    } else {
      final dekHex = Platform.environment['PEBBLE_MOBILE_DEK_HEX'];
      if (dekHex == null || dekHex.isEmpty) {
        failed = true;
      } else {
        final outcome = await runUnattendedMaintenancePass(
          profileDir: profileDirectory,
          dekHex: dekHex,
          pushToken: arguments?['pushToken'] as String?,
        );
        deferred = outcome.deferred;
        snoozesWoken = outcome.report?.wokenSnoozes ?? 0;
      }
    }
  } catch (_) {
    failed = true;
  }
  try {
    await maintenanceChannel.invokeMethod<void>('maintenanceComplete', {
      'deferred': deferred,
      'failed': failed,
      'snoozesWoken': snoozesWoken,
    });
  } catch (_) {
    // The worker also finishes on its own timeout.
  }
}
