/// Unattended maintenance pass; port of
/// crates/pebble-mail/src/session/maintenance.rs. Composes the
/// snooze wake-up, push token renewal, the bounded consented
/// watch reconciliation (20 s, at most 8 uploads) and the due
/// auto-backup. The backup runner is injected until the backup
/// stack lands in its own block.
library;

import 'organizing.dart';
import 'push.dart';

class MaintenanceReport {
  const MaintenanceReport({
    required this.wokenSnoozes,
    required this.tokenRenewed,
    required this.watchAttempted,
    required this.watchesSynced,
    required this.watchesFailed,
    required this.backupRan,
  });

  final int wokenSnoozes;
  final bool tokenRenewed;
  final bool watchAttempted;
  final int watchesSynced;
  final int watchesFailed;
  final bool backupRan;
}

class MaintenanceService {
  MaintenanceService({
    required this.organizing,
    required this.push,
    this.runDueAutoBackup,
  });

  final OrganizingService organizing;
  final PushService push;

  /// run_due_auto_backup; false when no backup is due.
  final Future<bool> Function()? runDueAutoBackup;

  Future<MaintenanceReport> runUnattendedMaintenance({
    String? platformToken,
  }) async {
    final woken = await organizing.wakeDueSnoozes();
    final renewed = await push.renewUnattendedPushToken(platformToken);
    final (attempted, synced, failed) =
        await push.reconcileConsentedPushWatchesBounded(
      const Duration(seconds: 20),
      8,
    );
    var backupRan = false;
    final runner = runDueAutoBackup;
    if (runner != null) {
      try {
        backupRan = await runner();
      } catch (_) {
        backupRan = false;
      }
    }
    return MaintenanceReport(
      wokenSnoozes: woken,
      tokenRenewed: renewed,
      watchAttempted: attempted,
      watchesSynced: synced,
      watchesFailed: failed,
      backupRan: backupRan,
    );
  }
}
