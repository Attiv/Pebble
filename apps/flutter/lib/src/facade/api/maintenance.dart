// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import 'dart:async';

import '../platform_types.dart';
import '../../core/core_session.dart';
import '../writable_profile.dart';
/// Entry point for native background execution (Android WorkManager; iOS
/// background tasks follow). The host deposits the mobile key in the
/// process environment exactly as for foreground profile opening. When
/// another Pebble client holds the profile writer lease, the pass reports
/// `deferred` instead of opening the database, so the native scheduler
/// can simply wait for the next periodic window.
Future<UnattendedMaintenanceReport> runUnattendedMaintenance({
  required String profileDir,
  String? pushToken,
}) async {
  final outcome = await runUnattendedMaintenancePass(
    profileDir: profileDir,
    dekHex: await resolveProfileDekHex(),
    pushToken: pushToken,
  );
  final report = outcome.report;
  if (outcome.deferred || report == null) {
    return const UnattendedMaintenanceReport(
      deferred_: true,
      snoozesWoken: 0,
      watchesAttempted: false,
      watchesSynced: 0,
      watchesFailed: 0,
      backupRan: false,
      pushTokenRenewed: false,
    );
  }
  return UnattendedMaintenanceReport(
    deferred_: false,
    snoozesWoken: report.wokenSnoozes,
    watchesAttempted: report.watchAttempted,
    watchesSynced: report.watchesSynced,
    watchesFailed: report.watchesFailed,
    backupRan: report.backupRan,
    pushTokenRenewed: report.tokenRenewed,
  );
}

class UnattendedMaintenanceReport {
  final bool deferred_;
  final int snoozesWoken;
  final bool watchesAttempted;
  final int watchesSynced;
  final int watchesFailed;
  final bool backupRan;
  final bool pushTokenRenewed;

  const UnattendedMaintenanceReport({
    required this.deferred_,
    required this.snoozesWoken,
    required this.watchesAttempted,
    required this.watchesSynced,
    required this.watchesFailed,
    required this.backupRan,
    required this.pushTokenRenewed,
  });

  static Future<UnattendedMaintenanceReport> default_() async =>
      const UnattendedMaintenanceReport(deferred_: false, snoozesWoken: 0, watchesAttempted: false, watchesSynced: 0, watchesFailed: 0, backupRan: false, pushTokenRenewed: false);

  @override
  int get hashCode =>
      deferred_.hashCode ^
      snoozesWoken.hashCode ^
      watchesAttempted.hashCode ^
      watchesSynced.hashCode ^
      watchesFailed.hashCode ^
      backupRan.hashCode ^
      pushTokenRenewed.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UnattendedMaintenanceReport &&
          runtimeType == other.runtimeType &&
          deferred_ == other.deferred_ &&
          snoozesWoken == other.snoozesWoken &&
          watchesAttempted == other.watchesAttempted &&
          watchesSynced == other.watchesSynced &&
          watchesFailed == other.watchesFailed &&
          backupRan == other.backupRan &&
          pushTokenRenewed == other.pushTokenRenewed;
}
