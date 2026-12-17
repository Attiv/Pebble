/// Core service assembly over an open profile store; the Dart
/// counterpart of MailSession::open_existing plus the session service
/// graph. [assembleCoreSession] wires every service the unattended
/// maintenance pass and the UI facade need, with the real translate
/// codec injected into the backup stack.
///
/// [runUnattendedMaintenancePass] mirrors apps/flutter/rust/src/api/
/// maintenance.rs: an existing database is required, a busy writer
/// lease reports `deferred` instead of failing, and any other open
/// failure surfaces as 'Background maintenance could not open this
/// profile.'
library;

import 'dart:io';

import 'access.dart';
import 'account_admin.dart';
import 'account_controls.dart';
import 'account_settings.dart';
import 'backup.dart';
import 'batch.dart';
import 'calendar.dart';
import 'compose_session.dart';
import 'connector.dart';
import 'contacts.dart';
import 'credential_changes.dart';
import 'credential_store.dart';
import 'intelligence.dart';
import 'maintenance.dart';
import 'mobile_google_oauth.dart';
import 'oauth.dart';
import 'oauth_interactive.dart';
import 'organizing.dart';
import 'pebble_crypto.dart';
import 'profile_settings.dart';
import 'push.dart';
import 'session.dart';
import 'store_write.dart';
import 'sync_runtime.dart';
import 'trash.dart';
import 'user_data.dart';
import 'xoauth2.dart';

class CoreSession {
  CoreSession._({
    required this.profileDir,
    required this.store,
    required this.crypto,
    required this.creds,
    required this.oauth,
    required this.xoauth2,
    required this.connector,
    required this.mailSession,
    required this.organizing,
    required this.push,
    required this.intelligence,
    required this.backup,
    required this.backupSession,
    required this.maintenance,
    required this.composeSession,
    required this.accountAdmin,
    required this.oauthIdentity,
    required this.connectionTest,
    required this.manualSettings,
    required this.oauthProxy,
    required this.syncRuntime,
    required this.accountControls,
    required this.trash,
    required this.contacts,
    required this.calendar,
    required this.batch,
    required this.userData,
    required this.profileSettings,
    required this.oauthInteractive,
    required this.credentialChanges,
  });

  final String profileDir;
  final PebbleStoreWriter store;
  final PebbleCrypto crypto;
  final CredentialStore creds;
  final OAuthService oauth;
  final XOAuth2Service xoauth2;
  final PebbleMailConnector connector;
  final MailSession mailSession;
  final OrganizingService organizing;
  final PushService push;
  final IntelligenceService intelligence;
  final BackupCoreService backup;
  final BackupSessionService backupSession;
  final MaintenanceService maintenance;
  final ComposeSessionService composeSession;
  final AccountAdminService accountAdmin;
  final OAuthIdentityService oauthIdentity;
  final ConnectionTestService connectionTest;
  final ManualSettingsService manualSettings;
  final OAuthProxyService oauthProxy;
  final SyncRuntimeService syncRuntime;
  final AccountControlsService accountControls;
  final TrashService trash;
  final ContactsService contacts;
  final CalendarService calendar;
  final BatchService batch;
  final UserDataService userData;
  final ProfileSettingsService profileSettings;
  final OAuthInteractiveService oauthInteractive;
  final CredentialChangeDetector credentialChanges;

  String get attachmentsDir => attachmentsRoot(profileDir);

  void close() => store.close();
}

CoreSession assembleCoreSession({
  required String profileDir,
  required PebbleStoreWriter store,
  required PebbleCrypto crypto,
}) {
  final creds = CredentialStore(store, crypto);
  final oauth = OAuthService(creds, iosGoogleClient: Platform.isIOS ? () => iosGoogleClientId() : null);
  final xoauth2 = XOAuth2Service(creds);
  OAuthConfig configFor(String provider) => oauthConfigForProvider(
        provider,
        dotenvContents: Platform.isIOS && provider == 'gmail' ? null : loadOAuthDotenv(extraDirectories: [profileDir]),
      );
  final connector = PebbleMailConnector(
    creds: creds,
    oauth: oauth,
    xoauth2: xoauth2,
    configFor: configFor,
  );
  final mailSession = MailSession(
    store: store,
    connector: connector,
    loadImapConfig: (accountId) => connector.loadImapConfigFresh(accountId),
  );
  final organizing = OrganizingService(store);
  final push = PushService(
    store: store,
    creds: creds,
    crypto: crypto,
    oauth: oauth,
    configFor: configFor,
  );
  final intelligence = IntelligenceService(store, creds, crypto);
  final backup = BackupCoreService(
    iosGoogleClient: Platform.isIOS ? () => iosGoogleClientId() : null,
    store: store,
    creds: creds,
    crypto: crypto,
    translateDecrypt: intelligence.decryptTranslateConfig,
    translateEncrypt: intelligence.encryptTranslateConfig,
  );
  final backupSession = BackupSessionService(
    store: store,
    creds: creds,
    core: backup,
  );
  final maintenance = MaintenanceService(
    organizing: organizing,
    push: push,
    runDueAutoBackup: backupSession.runDueAutoBackup,
  );
  final composeSession = ComposeSessionService(
    store: store,
    connector: connector,
    profileDir: profileDir,
  );
  final accountAdmin = AccountAdminService(store, creds, crypto);
  final oauthIdentity =
      OAuthIdentityService(store, oauth, loadConfig: configFor);
  final connectionTest = ConnectionTestService(store, creds, connector);
  final manualSettings = ManualSettingsService(store, creds, crypto);
  final oauthProxy = OAuthProxyService(store, crypto, oauth);
  final syncRuntime = SyncRuntimeService(
    store: store,
    connector: connector,
    attachmentsDir: attachmentsRoot(profileDir),
  );
  final accountControls = AccountControlsService(
    store: store,
    connector: connector,
    runtime: syncRuntime,
    attachmentsDir: attachmentsRoot(profileDir),
    onInvalidatePushWatches: () => push.invalidateConsentedPushWatches(),
    onReconcilePushWatches: () => push.reconcileConsentedPushWatches(),
  );
  final trash = TrashService(
    store: store,
    connector: connector,
    profileDir: profileDir,
    attachmentsDir: attachmentsRoot(profileDir),
  );
  final contacts = ContactsService(store);
  final calendar = CalendarService(store: store, connector: connector);
  final batch = BatchService(mailSession);
  final userData = UserDataService(creds);
  final profileSettings = ProfileSettingsService(store, creds);
  final oauthInteractive = OAuthInteractiveService(store, creds, configFor: configFor);
  final credentialChanges = CredentialChangeDetector(
    store,
    creds,
    onChanged: (changed) async {
      if (changed.isNotEmpty) {
        await push.invalidateConsentedPushWatches();
      }
    },
  );
  return CoreSession._(
    profileDir: profileDir,
    store: store,
    crypto: crypto,
    creds: creds,
    oauth: oauth,
    xoauth2: xoauth2,
    connector: connector,
    mailSession: mailSession,
    organizing: organizing,
    push: push,
    intelligence: intelligence,
    backup: backup,
    backupSession: backupSession,
    maintenance: maintenance,
    composeSession: composeSession,
    accountAdmin: accountAdmin,
    oauthIdentity: oauthIdentity,
    connectionTest: connectionTest,
    manualSettings: manualSettings,
    oauthProxy: oauthProxy,
    syncRuntime: syncRuntime,
    accountControls: accountControls,
    trash: trash,
    contacts: contacts,
    calendar: calendar,
    batch: batch,
    userData: userData,
    profileSettings: profileSettings,
    oauthInteractive: oauthInteractive,
    credentialChanges: credentialChanges,
  );
}

class UnattendedMaintenanceOutcome {
  const UnattendedMaintenanceOutcome.deferred()
      : deferred = true,
        report = null;

  const UnattendedMaintenanceOutcome.completed(this.report)
      : deferred = false;

  final bool deferred;
  final MaintenanceReport? report;
}

Future<UnattendedMaintenanceOutcome> runUnattendedMaintenancePass({
  required String profileDir,
  required String dekHex,
  String? pushToken,
}) async {
  final dbPath =
      '$profileDir${Platform.pathSeparator}db${Platform.pathSeparator}pebble.db';
  if (!File(dbPath).existsSync()) {
    throw StateError(
        'An existing profile is required for background maintenance.');
  }
  final guard = await ProfileWriterGuard.tryAcquire(profileDir);
  if (guard == null) {
    return const UnattendedMaintenanceOutcome.deferred();
  }
  final CoreSession session;
  try {
    final store = PebbleStoreWriter.open(dbPath);
    try {
      session = assembleCoreSession(
        profileDir: profileDir,
        store: store,
        crypto: PebbleCrypto.fromKeyHex(dekHex),
      );
    } catch (_) {
      store.close();
      rethrow;
    }
  } catch (_) {
    await guard.release();
    throw StateError('Background maintenance could not open this profile.');
  }
  try {
    final report = await session.maintenance
        .runUnattendedMaintenance(platformToken: pushToken);
    return UnattendedMaintenanceOutcome.completed(report);
  } finally {
    session.close();
    await guard.release();
  }
}
