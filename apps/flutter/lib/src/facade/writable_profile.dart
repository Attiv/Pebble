/// The Dart-core implementation of [WritableMailProfile]: a profile
/// editing session holding the writer lease, mirroring the Rust
/// bridge's open/suspend/resume contract and its error strings.
library;

import 'dart:async';
import '../core/mobile_google_oauth.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../core/access.dart';
import '../core/account_admin.dart' as core_admin;
import '../core/attachments.dart' as core_attachments;
import '../core/batch.dart';
import '../core/calendar.dart';
import '../core/compose.dart';
import '../core/compose_session.dart';
import '../core/contacts.dart';
import '../core/flags.dart';
import '../core/user_data.dart';
import '../core/kanban.dart' as core_kanban;
import '../core/trash.dart' hide TrashCleanupResult;
import '../core/account_settings.dart' as core_settings;
import '../core/core_session.dart';
import '../core/network_proxy.dart';
import '../core/oauth.dart';
import '../core/oauth_interactive.dart' as core_oauth;
import '../core/pebble_crypto.dart';
import '../core/raw_message.dart';
import '../core/search.dart';
import '../core/smtp.dart';
import '../core/store_write.dart';
import '../core/sync_runtime.dart' as core_sync;
import '../core/push.dart' as core_push;
import '../core/backup.dart' as core_backup;
import '../core/intelligence.dart' as core_intel;
import '../core/xoauth2.dart' as core_xoauth2;
import 'api.dart';
import 'api/account_controls.dart';
import 'api/backup.dart';
import 'api/batch.dart';
import 'api/calendar.dart';
import 'api/compose.dart';
import 'api/contacts.dart';
import 'api/intelligence.dart';
import 'api/organizing.dart';
import 'api/push.dart';
import 'api/settings.dart';
import 'api/sync_runtime.dart';
import 'api/trash.dart';
import 'api/oauth_sign_in.dart';
import 'mapping.dart';

const _profileChannel = MethodChannel('com.vitta.pebble/profile');

const _openError =
    'Editing is unavailable. Close the other Pebble client and allow '
    'profile and secure-key access, then retry.';
const _pausedError =
    'Profile editing is paused. Return to the app and retry after the '
    'other writer finishes.';

/// iOS obtains the Keychain-backed key from the authorized native session.
/// Dart caches Platform.environment per isolate: a setenv after the user
/// grants consent is not reliably visible to an already-running UI isolate.
Future<String> resolveProfileDekHex() async {
  if (!Platform.isIOS) {
    final env = Platform.environment['PEBBLE_MOBILE_DEK_HEX'];
    if (env != null && env.isNotEmpty) return env;
    if (Platform.isAndroid) {
      throw StateError('Native secure-key initialization is required');
    }
  }
  final hex = await _profileChannel.invokeMethod<String>('getMasterDekHex');
  if (hex == null || hex.isEmpty) {
    throw StateError('Profile key is unavailable');
  }
  return hex;
}

Future<DartWritableMailProfile> openDartWritableMailProfile(
  String profileDir,
) async {
  try {
    final dekHex = await resolveProfileDekHex();
    final guard = await ProfileWriterGuard.tryAcquire(profileDir);
    if (guard == null) throw StateError('writer lease busy');
    PebbleStoreWriter? opened;
    try {
      final identity = await readProfileIdentity(profileDir);
      final dbPath =
          '$profileDir${Platform.pathSeparator}db${Platform.pathSeparator}pebble.db';
      final store = opened = PebbleStoreWriter.open(dbPath);
      store.resetInProgressPendingMailOps();
      final core = assembleCoreSession(
        profileDir: profileDir,
        store: store,
        crypto: PebbleCrypto.fromKeyHex(dekHex),
      );
      return DartWritableMailProfile._(profileDir, identity, guard, core);
    } catch (_) {
      try { opened?.close(); } finally { await guard.release(); }
      rethrow;
    }
  } catch (_) {
    throw _openError;
  }
}

class DartWritableMailProfile extends WritableMailProfile {
  DartWritableMailProfile._(
    this.profileDir,
    this._identity,
    this._guard,
    this._core,
  );

  final String profileDir;
  final Uint8List? _identity;
  ProfileWriterGuard? _guard;
  CoreSession _core;
  bool _suspended = false;
  bool _disposed = false;

  CoreSession get _active {
    if (_disposed) throw StateError('Profile is closed');
    if (_suspended) throw _pausedError;
    return _core;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final guard = _guard;
    _guard = null;
    if (!_suspended) {
      try {
        _core.store.close();
      } catch (_) {}
    }
    guard?.release();
  }

  @override
  Future<void> suspendProfileEditing() async {
    if (_suspended || _disposed) return;
    // Stop admitting new work before awaiting network workers. SQLite
    // transactions are synchronous on this isolate; after close, a stalled
    // network worker only has its *old*, disposed connection. It cannot
    // affect the next foreground session or write without its lease.
    _suspended = true;
    final old = _core;
    final guard = _guard;
    try {
      final wait = old.syncRuntime.stopAllSyncs();
      if (Platform.isIOS) {
        try {await wait.timeout(const Duration(seconds: 2));} catch (_) {}
      } else {
        await wait;
      }
      old.store.close();
      await guard?.release();
      _guard = null;
    } catch (_) {
      _suspended = false;
      throw 'Profile editing could not finish pausing. The writer lease was retained.';
    }
  }

  @override
  Future<void> resumeProfileEditing() async {
    if (!_suspended || _disposed) return;
    const resumeError =
        'Profile editing is waiting for another Pebble writer. Return to the app and retry.';
    final guard = await ProfileWriterGuard.tryAcquire(profileDir);
    if (guard == null) throw resumeError;
    PebbleStoreWriter? opened;
    try {
      final identity = await readProfileIdentity(profileDir);
      if (!profileIdentityEquals(identity, _identity)) {
        throw StateError('identity changed');
      }
      // Do not open a writable SQLite connection until native protected-key
      // access succeeds; a failed resume must never leave a writer unleased.
      final dekHex = await resolveProfileDekHex();
      final dbPath =
          '$profileDir${Platform.pathSeparator}db${Platform.pathSeparator}pebble.db';
      final store = opened = PebbleStoreWriter.open(dbPath);
      store.resetInProgressPendingMailOps();
      _core = assembleCoreSession(
        profileDir: profileDir,
        store: store,
        crypto: PebbleCrypto.fromKeyHex(dekHex),
      );
      _guard = guard;
      _suspended = false;
    } catch (_) {
      try { opened?.close(); } finally { await guard.release(); }
      throw resumeError;
    }
  }

  // -------------------------------------------------------------
  // Accounts: manual add, identity, names, color, password, delete
  // -------------------------------------------------------------

  @override
  Future<AccountSummary> addManualAccount({
    required ManualAccountRequest request,
  }) async {
    final core = _active;
    final security = (DraftConnectionSecurity value) => switch (value) {
      DraftConnectionSecurity.tls => 'tls',
      DraftConnectionSecurity.startTls => 'starttls',
    };
    final record = await core.accountAdmin.addAccount(
      core_admin.AddAccountRequest(
        expectedRestoredAccountId: request.expectedRestoredAccountId,
        accountLabel: request.accountLabel,
        email: request.email,
        displayName: request.displayName,
        provider: switch (request.protocol) {
          DraftIncomingProtocol.imap => 'imap',
          DraftIncomingProtocol.pop3 => 'pop3',
        },
        imapHost: request.imapHost,
        imapPort: request.imapPort,
        smtpHost: request.smtpHost,
        smtpPort: request.smtpPort,
        username: request.username,
        password: request.password,
        imapSecurity: security(request.imapSecurity),
        smtpSecurity: security(request.smtpSecurity),
      ),
    );
    return record.toFacade();
  }

  @override
  Future<AccountSummary> updateAccountNames({
    required String accountId,
    required String displayName,
    required String accountLabel,
  }) async {
    final core = _active;
    final account = core.store.getFullAccount(accountId);
    if (account == null) throw MailValidationError('Account not found');
    await core.accountAdmin.updateAccount(
      accountId,
      core_admin.UpdateAccountRequest(
        email: account.email,
        displayName: displayName,
        accountLabel: accountLabel,
      ),
    );
    return core.store.getFullAccount(accountId)!.toFacade();
  }

  @override
  Future<AccountSummary> updateAccountColor({
    required String accountId,
    required String expectedEmail,
    String? expectedColor,
    required String color,
  }) async {
    final record = _active.accountAdmin.updateAccountColor(
      accountId,
      expectedEmail,
      expectedColor,
      color,
    );
    return record.toFacade();
  }

  @override
  Future<void> replaceManualPassword({
    required String accountId,
    required ManualPasswordSlot slot,
    required String password,
  }) async {
    await _active.accountAdmin.replaceManualPassword(accountId, switch (slot) {
      ManualPasswordSlot.incoming => core_admin.ManualPasswordSlot.incoming,
      ManualPasswordSlot.smtp => core_admin.ManualPasswordSlot.smtp,
    }, password);
  }

  @override
  Future<int?> deleteAccount({
    required String accountId,
    required String expectedEmail,
  }) async {
    final core = _active;
    if (core.store.getFullAccount(accountId) == null) return null;
    await core.syncRuntime.stopAccountSync(accountId);
    core.accountAdmin.deleteAccountExpected(accountId, expectedEmail);
    return core.mailSession.unreadCount();
  }

  @override
  Future<AccountIdentityPreview> previewOauthIdentity({
    required String accountId,
  }) async {
    final preview = await _active.oauthIdentity.previewOAuthIdentity(accountId);
    return AccountIdentityPreview(
      accountId: preview.accountId,
      previousEmail: preview.previousEmail,
      subject: preview.identity.subject,
      email: preview.identity.email,
      displayName: preview.identity.displayName,
    );
  }

  @override
  Future<AccountSummary> applyOauthIdentity({
    required AccountIdentityPreview preview,
  }) async {
    final core = _active;
    final record = await core.oauthIdentity.applyOAuthIdentity(
      core_admin.OAuthIdentityPreview(
        accountId: preview.accountId,
        previousEmail: preview.previousEmail,
        identity: OAuthMailboxIdentity(
          subject: preview.subject,
          email: preview.email,
          displayName: preview.displayName,
        ),
      ),
    );
    return record.toFacade();
  }

  // -------------------------------------------------------------
  // Proxy settings (manual + OAuth accounts, global)
  // -------------------------------------------------------------

  @override
  Future<AccountProxyPreferences> getAccountProxySetting({
    required String accountId,
  }) async {
    final core = _active;
    final account = core.store.getFullAccount(accountId);
    if (account == null) throw MailValidationError('Account not found');
    final AccountProxySetting setting;
    if (account.provider == 'gmail' || account.provider == 'outlook') {
      setting = await core.oauthProxy.getOAuthAccountProxySetting(accountId);
    } else {
      setting = await core.accountAdmin.getAccountProxySetting(accountId);
    }
    return AccountProxyPreferences(
      accountId: accountId,
      policy: proxyPolicyOf(setting.mode),
      host: setting.proxy?.host,
      port: setting.proxy?.port,
    );
  }

  @override
  Future<void> updateAccountProxySetting({
    required String accountId,
    required AccountProxyPolicy policy,
    String? host,
    int? port,
  }) async {
    final core = _active;
    final account = core.store.getFullAccount(accountId);
    if (account == null) throw MailValidationError('Account not found');
    if (account.provider == 'gmail' || account.provider == 'outlook') {
      await core.oauthProxy.updateOAuthAccountProxySetting(
        accountId,
        proxyModeOf(policy),
        host,
        port,
      );
    } else {
      await core.accountAdmin.updateAccountProxySetting(
        accountId,
        proxyModeOf(policy),
        host,
        port,
      );
    }
  }

  @override
  Future<void> updateGlobalProxy({String? host, int? port}) async {
    final core = _active;
    try {
      await core.profileSettings.updateGlobalProxy(
        host,
        port,
        onBeforeProxyChange: () => core.syncRuntime.stopAllSyncs(),
      );
    } catch (_) {
      throw 'The proxy could not be saved. Check the host and port.';
    }
  }

  // -------------------------------------------------------------
  // Manual incoming/SMTP settings + connection tests
  // -------------------------------------------------------------

  core_settings.ManualIncomingSettings _incomingExpected(
    AccountIncomingSettings expected,
  ) => core_settings.ManualIncomingSettings(
    host: expected.host,
    port: expected.port,
    username: expected.username,
    security: imapSecurityOf(expected.security),
  );

  @override
  Future<AccountIncomingSettings> getManualIncomingSettings({
    required String accountId,
  }) async {
    final settings = await _active.manualSettings.getManualIncomingSettings(
      accountId,
    );
    return AccountIncomingSettings(
      accountId: accountId,
      host: settings.host,
      port: settings.port,
      username: settings.username,
      security: draftSecurityOf(settings.security),
    );
  }

  @override
  Future<void> updateManualIncomingSettings({
    required String accountId,
    required AccountIncomingSettings expected,
    required int port,
    required DraftConnectionSecurity security,
    required String password,
  }) async {
    await _active.manualSettings.updateManualIncomingSettings(
      accountId,
      _incomingExpected(expected),
      core_settings.ManualIncomingSettings(
        host: expected.host,
        port: port,
        username: expected.username,
        security: imapSecurityOf(security),
      ),
      password,
    );
  }

  @override
  Future<void> testManualIncomingSettings({
    required String accountId,
    required AccountIncomingSettings expected,
    required int port,
    required DraftConnectionSecurity security,
    required String password,
  }) async {
    await _active.manualSettings.testManualIncomingSettings(
      accountId,
      _incomingExpected(expected),
      core_settings.ManualIncomingSettings(
        host: expected.host,
        port: port,
        username: expected.username,
        security: imapSecurityOf(security),
      ),
      password,
    );
  }

  @override
  Future<AccountSmtpSettings> getManualSmtpSettings({
    required String accountId,
  }) async {
    final settings = await _active.manualSettings.getManualSmtpSettings(
      accountId,
    );
    return AccountSmtpSettings(
      accountId: accountId,
      host: settings.host,
      port: settings.port,
      username: settings.username,
      security: draftSecurityOf(settings.security),
    );
  }

  core_settings.ManualSmtpSettings _smtpExpected(
    AccountSmtpSettings expected,
  ) => core_settings.ManualSmtpSettings(
    host: expected.host,
    port: expected.port,
    username: expected.username,
    security: imapSecurityOf(expected.security),
  );

  @override
  Future<void> updateManualSmtpSettings({
    required String accountId,
    required AccountSmtpSettings expected,
    required DraftConnectionSettings request,
  }) async {
    await _active.manualSettings.updateManualSmtpSettings(
      accountId,
      _smtpExpected(expected),
      core_settings.ManualSmtpSettings(
        host: request.host,
        port: request.port,
        username: request.username,
        security: imapSecurityOf(request.security),
      ),
      request.password,
    );
  }

  @override
  Future<void> testManualSmtpSettings({
    required String accountId,
    required AccountSmtpSettings expected,
    required DraftConnectionSettings request,
  }) async {
    await _active.manualSettings.testManualSmtpSettings(
      accountId,
      _smtpExpected(expected),
      core_settings.ManualSmtpSettings(
        host: request.host,
        port: request.port,
        username: request.username,
        security: imapSecurityOf(request.security),
      ),
      request.password,
    );
  }

  @override
  Future<void> testAccountConnection({required String accountId}) async {
    await _active.connectionTest.testAccountConnection(accountId);
  }

  @override
  Future<void> testDraftIncomingConnection({
    required DraftIncomingProtocol protocol,
    required DraftConnectionSettings request,
  }) async {
    final core = _active;
    if (protocol == DraftIncomingProtocol.pop3) {
      await core.connectionTest.testPop3Connection(
        core_settings.TestPop3ConnectionRequest(
          host: request.host,
          port: request.port,
          security: imapSecurityOf(request.security),
          username: request.username,
          password: request.password,
        ),
      );
    } else {
      await core.connectionTest.testImapConnection(
        core_settings.TestConnectionRequest(
          host: request.host,
          port: request.port,
          security: imapSecurityOf(request.security),
          username: request.username,
          password: request.password,
        ),
      );
    }
  }

  @override
  Future<void> testDraftSmtpConnection({
    required DraftConnectionSettings request,
  }) async {
    await SmtpSender(
      SmtpConfig(
        host: request.host,
        port: request.port,
        username: request.username,
        password: request.password,
        security: imapSecurityOf(request.security),
      ),
    ).testConnection();
  }

  // -------------------------------------------------------------
  // IMAP sync folders + XOAUTH2 status
  // -------------------------------------------------------------

  @override
  Future<AccountSyncFolders> getImapSyncFolders({
    required String accountId,
    required String expectedEmail,
  }) async {
    final core = _active;
    try {
      final settings = await core.accountControls.getImapSyncFolders(
        accountId,
        expectedEmail,
      );
      return AccountSyncFolders(
        accountId: accountId,
        folders: [
          for (final folder in settings.folders)
            ImapSyncFolder(
              remoteId: folder.remoteId,
              name: folder.name,
              isInbox:
                  folder.role == 'inbox' ||
                  folder.remoteId.toUpperCase() == 'INBOX',
            ),
        ],
        selectedRemoteIds: settings.selectedRemoteIds,
        unreadCount: core.store.getUnreadCountsByAccount()[accountId] ?? 0,
      );
    } catch (_) {
      throw 'IMAP folders could not be loaded. Check the connection and retry.';
    }
  }

  @override
  Future<AccountSyncFolders> updateImapSyncFolders({
    required String accountId,
    required String expectedEmail,
    required List<String> selectedRemoteIds,
  }) async {
    final core = _active;
    try {
      final settings = await core.accountControls.updateImapSyncFolders(
        accountId,
        expectedEmail,
        selectedRemoteIds,
      );
      return AccountSyncFolders(
        accountId: accountId,
        folders: [
          for (final folder in settings.folders)
            ImapSyncFolder(
              remoteId: folder.remoteId,
              name: folder.name,
              isInbox:
                  folder.role == 'inbox' ||
                  folder.remoteId.toUpperCase() == 'INBOX',
            ),
        ],
        selectedRemoteIds: settings.selectedRemoteIds,
        unreadCount: core.store.getUnreadCountsByAccount()[accountId] ?? 0,
      );
    } catch (_) {
      throw 'IMAP folders could not be saved. Reload folders and retry.';
    }
  }

  @override
  Future<AccountXOAuth2Status> getXoauth2Status({
    required String accountId,
    required String expectedEmail,
  }) async {
    final core = _active;
    try {
      final account = core.store.getFullAccount(accountId);
      if (account == null || account.email != expectedEmail) {
        throw MailValidationError(
          'Account changed; refresh the account list and retry',
        );
      }
      final status = await core.xoauth2.status(accountId);
      return AccountXOAuth2Status(
        accountId: accountId,
        imapUsesToken: status.imapUsesToken,
        smtpUsesToken: status.smtpUsesToken,
        hasRefreshToken: status.hasRefreshToken,
        hasClientSecret: status.hasClientSecret,
        tenant: status.tenant,
        clientId: status.clientId,
        expiresAt: status.expiresAt,
      );
    } catch (_) {
      throw 'Token status could not be loaded. Reload the account and retry.';
    }
  }

  @override
  Future<AccountXOAuth2Status> setXoauth2Refresh({
    required String accountId,
    required String expectedEmail,
    required String tenant,
    required String clientId,
    String? clientSecret,
    String? refreshToken,
  }) async {
    final core = _active;
    try {
      await core.xoauth2.setRefresh(
        accountId,
        tenant: tenant,
        clientId: clientId,
        clientSecret: clientSecret,
        refreshToken: refreshToken,
      );
    } catch (_) {
      throw 'Token refresh did not complete. Settings may have been saved; check them and retry.';
    }
    return getXoauth2Status(accountId: accountId, expectedEmail: expectedEmail);
  }

  // -------------------------------------------------------------
  // Mail actions: flags, archive, lifecycle, retry, batch
  // -------------------------------------------------------------

  KanbanCardRecord? _kanbanCard(PebbleStoreWriter store, String messageId) {
    for (final card in store.listKanbanCards()) {
      if (card.messageId == messageId) return card;
    }
    return null;
  }

  MessageWriteScope _scope(
    String accountId,
    String? folderId,
    String messageId,
  ) => MessageWriteScope(
    accountId: accountId,
    folderId: folderId,
    messageId: messageId,
  );

  @override
  Future<MailFlagUpdate> updateMessageFlags({
    required String accountId,
    String? folderId,
    required String messageId,
    bool? isRead,
    bool? isStarred,
  }) async {
    final core = _active;
    final state = await core.mailSession.updateFlags(
      _scope(accountId, folderId, messageId),
      isRead: isRead,
      isStarred: isStarred,
    );
    return MailFlagUpdate(
      isRead: state.isRead,
      isStarred: state.isStarred,
      queued: state.queued,
      unreadCount: core.mailSession.unreadCount(),
    );
  }

  @override
  Future<MailArchiveUpdate> archiveOrRestoreMessage({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    final core = _active;
    final state = await core.mailSession.archiveOrRestore(
      _scope(accountId, folderId, messageId),
    );
    return MailArchiveUpdate(
      queued: state.queued,
      unreadCount: core.mailSession.unreadCount(),
    );
  }

  @override
  Future<MailLifecycleUpdate> moveToFolder({
    required String accountId,
    String? folderId,
    required String messageId,
    required String targetFolderId,
  }) async {
    final core = _active;
    final state = await core.mailSession.moveToFolder(
      _scope(accountId, folderId, messageId),
      targetFolderId,
    );
    return MailLifecycleUpdate(
      queued: state.queued,
      unreadCount: core.mailSession.unreadCount(),
    );
  }

  @override
  Future<MailLifecycleUpdate> deleteMessage({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    final core = _active;
    final state = await core.mailSession.deleteMessage(
      _scope(accountId, folderId, messageId),
    );
    return MailLifecycleUpdate(
      queued: state.queued,
      unreadCount: core.mailSession.unreadCount(),
    );
  }

  @override
  Future<MailLifecycleUpdate> restoreMessage({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    final core = _active;
    final state = await core.mailSession.restoreMessage(
      _scope(accountId, folderId, messageId),
    );
    return MailLifecycleUpdate(
      queued: state.queued,
      unreadCount: core.mailSession.unreadCount(),
    );
  }

  @override
  Future<MailRetryUpdate> retryMessageFlags() async {
    final core = _active;
    final pass = await core.mailSession.retryFlags();
    final summary = core.mailSession.pendingSummary();
    return MailRetryUpdate(
      changed: pass.changed,
      unreadCount: core.mailSession.unreadCount(),
      pendingCount: summary.pendingCount,
      failedCount: summary.failedCount,
    );
  }

  @override
  Future<BigInt> dismissFailedOperations({String? accountId}) async {
    final count = _active.store.dismissFailedPendingMailOps(
      accountId: accountId,
    );
    return BigInt.from(count);
  }

  @override
  Future<MailBatchResult> batchMail({
    required List<MailSelection> selection,
    required MailBatchAction action,
  }) async {
    final core = _active;
    try {
      final result = await core.batch.batchMail(
        [
          for (final item in selection)
            MessageWriteScope(
              accountId: item.accountId,
              folderId: item.folderId,
              messageId: item.messageId,
            ),
        ],
        switch (action) {
          MailBatchAction.read => BatchAction.read,
          MailBatchAction.unread => BatchAction.unread,
          MailBatchAction.star => BatchAction.star,
          MailBatchAction.unstar => BatchAction.unstar,
          MailBatchAction.archive => BatchAction.archive,
          MailBatchAction.delete => BatchAction.delete,
        },
      );
      return MailBatchResult(
        completed: result.completed,
        queued: result.queued,
        failed: result.failed,
        unreadCount: core.mailSession.unreadCount(),
      );
    } catch (_) {
      throw 'The batch action could not be completed. Refresh and retry.';
    }
  }

  @override
  Future<MailBatchResult> markAllRead({String? accountId}) async {
    final core = _active;
    try {
      final result = await core.batch.markAllRead(accountId: accountId);
      return MailBatchResult(
        completed: result.completed,
        queued: result.queued,
        failed: result.failed,
        unreadCount: core.mailSession.unreadCount(),
      );
    } catch (_) {
      throw 'Marking all messages read did not finish. Refresh and retry.';
    }
  }

  // -------------------------------------------------------------
  // Organizing: labels, snooze, sender trust
  // -------------------------------------------------------------

  @override
  Future<MessageOrganization> messageOrganization({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    final core = _active;
    try {
      final value = core.organizing.messageOrganization(
        _scope(accountId, folderId, messageId),
      );
      return MessageOrganization(
        labels: [for (final label in value.labels) label.toFacade()],
        availableLabels: [
          for (final label in value.availableLabels) label.toFacade(),
        ],
        snoozedUntil: value.snoozedUntil,
        senderTrust: switch (value.senderTrust) {
          'images' => SenderTrustLevel.images,
          'all' => SenderTrustLevel.all,
          _ => null,
        },
      );
    } catch (_) {
      throw 'Mail organization could not be loaded. Refresh and retry.';
    }
  }

  @override
  Future<void> changeMessageLabel({
    required String accountId,
    String? folderId,
    required String messageId,
    required String name,
    required bool add,
  }) async {
    try {
      _active.organizing.changeMessageLabel(
        _scope(accountId, folderId, messageId),
        name,
        add,
      );
    } catch (_) {
      throw 'The label could not be changed. Check the name and retry.';
    }
  }

  @override
  Future<void> setMessageSnooze({
    required String accountId,
    String? folderId,
    required String messageId,
    int? until,
  }) async {
    try {
      _active.organizing.setMessageSnooze(
        _scope(accountId, folderId, messageId),
        until,
      );
    } catch (_) {
      throw 'The reminder could not be changed. Choose a future time and retry.';
    }
  }

  @override
  Future<int> wakeDueSnoozes() async {
    try {
      return _active.organizing.wakeDueSnoozes();
    } catch (_) {
      throw 'Reminders could not be refreshed.';
    }
  }

  @override
  Future<void> trustMessageSender({
    required String accountId,
    String? folderId,
    required String messageId,
    SenderTrustLevel? level,
  }) async {
    try {
      _active.organizing.trustMessageSender(
        _scope(accountId, folderId, messageId),
        switch (level) {
          SenderTrustLevel.images => 'images',
          SenderTrustLevel.all => 'all',
          null => null,
        },
      );
    } catch (_) {
      throw 'The sender policy could not be changed. Refresh and retry.';
    }
  }

  @override
  Future<List<SenderTrustEntry>> trustedSenders() async {
    try {
      return [
        for (final entry in _active.organizing.trustedSenders())
          SenderTrustEntry(
            email: entry.email,
            level: entry.trustType == 'all'
                ? SenderTrustLevel.all
                : SenderTrustLevel.images,
          ),
      ];
    } catch (_) {
      throw 'Trusted senders could not be loaded. Retry.';
    }
  }

  @override
  Future<void> removeSenderTrust({required String email}) async {
    try {
      _active.organizing.removeSenderTrust(email);
    } catch (_) {
      throw 'The sender policy could not be removed. Retry.';
    }
  }

  @override
  Future<void> exportDocument({
    required String destination,
    required List<int> bytes,
  }) async {
    try {
      core_attachments.exportDocument(profileDir, destination, bytes);
    } catch (_) {
      throw 'The document could not be saved. Choose a file outside the Pebble profile.';
    }
  }

  // -------------------------------------------------------------
  // Kanban board
  // -------------------------------------------------------------

  @override
  Future<BoardCardPosition?> getKanbanCardPosition({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    final core = _active;
    core.organizing.messageOrganization(_scope(accountId, folderId, messageId));
    final card = _kanbanCard(core.store, messageId);
    if (card == null) return null;
    return BoardCardPosition(
      column: boardColumnFromName(card.column),
      position: card.position,
    );
  }

  @override
  Future<void> moveToKanban({
    required String accountId,
    String? folderId,
    required String messageId,
    required BoardColumn column,
    int? position,
  }) async {
    final core = _active;
    core.organizing.messageOrganization(_scope(accountId, folderId, messageId));
    final now = PebbleStoreWriter.nowSeconds();
    core.store.upsertKanbanCard(
      KanbanCardRecord(
        messageId: messageId,
        column: boardColumnName(column),
        position: position ?? 0,
        createdAt: now,
        updatedAt: now,
      ),
    );
  }

  @override
  Future<void> moveExistingKanbanCard({
    required String accountId,
    String? folderId,
    required String messageId,
    required BoardCardPosition expected,
    required BoardColumn column,
  }) async {
    final core = _active;
    core.organizing.messageOrganization(_scope(accountId, folderId, messageId));
    final card = _kanbanCard(core.store, messageId);
    if (card == null ||
        card.column != boardColumnName(expected.column) ||
        card.position != expected.position) {
      throw MailValidationError('Board changed; reload the board and retry');
    }
    core.store.upsertKanbanCard(
      KanbanCardRecord(
        messageId: messageId,
        column: boardColumnName(column),
        position: card.position,
        createdAt: card.createdAt,
        updatedAt: PebbleStoreWriter.nowSeconds(),
      ),
    );
  }

  @override
  Future<void> updateKanbanPosition({
    required String accountId,
    String? folderId,
    required String messageId,
    required BoardCardPosition expected,
    required int position,
  }) async {
    final core = _active;
    core.organizing.messageOrganization(_scope(accountId, folderId, messageId));
    final card = _kanbanCard(core.store, messageId);
    if (card == null ||
        card.column != boardColumnName(expected.column) ||
        card.position != expected.position) {
      throw MailValidationError('Board changed; reload the board and retry');
    }
    core.store.upsertKanbanCard(
      KanbanCardRecord(
        messageId: messageId,
        column: card.column,
        position: position,
        createdAt: card.createdAt,
        updatedAt: PebbleStoreWriter.nowSeconds(),
      ),
    );
  }

  @override
  Future<void> removeFromKanban({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    final core = _active;
    core.organizing.messageOrganization(_scope(accountId, folderId, messageId));
    core.store.deleteKanbanCard(messageId);
  }

  @override
  Future<BoardReorderSnapshot> kanbanReorderSnapshot({
    required BoardColumn column,
    String? accountId,
  }) async {
    final core = _active;
    final cards = core.store.listKanbanCards(
      column: boardColumnName(column),
      accountId: accountId,
    );
    return BoardReorderSnapshot(
      accountId: accountId,
      column: column,
      cards: [
        for (final card in cards)
          BoardReorderCard(
            messageId: card.messageId,
            position: card.position,
            createdAt: card.createdAt,
            updatedAt: card.updatedAt,
          ),
      ],
    );
  }

  @override
  Future<void> reorderKanbanCards({
    required BoardReorderSnapshot expected,
    required List<String> orderedIds,
  }) async {
    final core = _active;
    final current = core.store.listKanbanCards(
      column: boardColumnName(expected.column),
      accountId: expected.accountId,
    );
    final snapshotMatches =
        current.length == expected.cards.length &&
        current.every(
          (card) => expected.cards.any(
            (expectedCard) =>
                expectedCard.messageId == card.messageId &&
                expectedCard.position == card.position &&
                expectedCard.updatedAt == card.updatedAt,
          ),
        );
    if (!snapshotMatches) {
      throw MailValidationError('Board changed; reload the board and retry');
    }
    final now = PebbleStoreWriter.nowSeconds();
    final byId = {for (final card in current) card.messageId: card};
    for (var i = 0; i < orderedIds.length; i++) {
      final card = byId[orderedIds[i]];
      if (card == null) continue;
      core.store.upsertKanbanCard(
        KanbanCardRecord(
          messageId: card.messageId,
          column: card.column,
          position: i,
          createdAt: card.createdAt,
          updatedAt: now,
        ),
      );
    }
  }

  @override
  Future<String?> getKanbanContextNote({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    final core = _active;
    core.organizing.messageOrganization(_scope(accountId, folderId, messageId));
    final notes = await core_kanban.loadContextNotes(core.creds);
    return notes[messageId];
  }

  @override
  Future<void> setKanbanContextNote({
    required String accountId,
    String? folderId,
    required String messageId,
    required String note,
  }) async {
    final core = _active;
    core.organizing.messageOrganization(_scope(accountId, folderId, messageId));
    await core_kanban.setContextNote(core.creds, core.crypto, messageId, note);
  }

  @override
  Future<String> mergeKanbanContextNote({
    required String accountId,
    String? folderId,
    required String messageId,
    required String note,
  }) async {
    final core = _active;
    core.organizing.messageOrganization(_scope(accountId, folderId, messageId));
    final notes = await core_kanban.mergeContextNotes(core.creds, core.crypto, {
      messageId: note,
    });
    return notes[messageId] ?? note;
  }

  // -------------------------------------------------------------
  // Trash
  // -------------------------------------------------------------

  @override
  Future<TrashCleanupPreview> prepareEmptyTrash({
    required String accountId,
    required String expectedEmail,
  }) => _prepareEmptyFolder(accountId, expectedEmail, role: 'trash');

  @override
  Future<TrashCleanupPreview> prepareEmptyJunk({
    required String accountId,
    required String expectedEmail,
  }) => _prepareEmptyFolder(accountId, expectedEmail, role: 'spam');

  Future<TrashCleanupPreview> _prepareEmptyFolder(
    String accountId,
    String expectedEmail, {
    required String role,
  }) async {
    final core = _active;
    try {
      final snapshot = core.trash.prepareEmptyTrash(
        accountId,
        expectedEmail,
        role: role,
      );
      return TrashCleanupPreview(
        accountId: snapshot.accountId,
        folderId: snapshot.folderId,
        messageCount: snapshot.messages.length,
        snapshot: TrashCleanupSnapshot(snapshot),
      );
    } catch (_) {
      throw role == 'spam'
          ? 'Junk could not be prepared. Reload the account and retry.'
          : 'Trash could not be prepared. Reload the account and retry.';
    }
  }

  @override
  Future<TrashCleanupResult> emptyTrash({
    required TrashCleanupSnapshot snapshot,
  }) async {
    final core = _active;
    final payload = snapshot.payload;
    if (payload is! TrashSnapshot) throw 'Trash snapshot is unavailable';
    try {
      final result = await core.trash.emptyTrash(payload);
      return TrashCleanupResult(
        deleted: result.deleted,
        queued: result.queued,
        failed: result.failed,
        skipped: result.skipped,
        unreadCount: result.unreadCount,
      );
    } catch (_) {
      throw 'Trash could not be emptied. Some messages may remain; reload and retry.';
    }
  }

  // -------------------------------------------------------------
  // Compose: drafts, send, remote drafts, staged files
  // -------------------------------------------------------------

  ComposeInput _composeInput(ComposeRequest request) => ComposeInput(
    draftId: request.draftId,
    to: request.to,
    cc: request.cc,
    bcc: request.bcc,
    subject: request.subject,
    bodyText: request.bodyText,
    bodyHtml: request.bodyHtml,
    quote: request.quote,
    inReplyTo: request.inReplyTo,
    attachmentIds: request.attachmentIds,
  );

  ComposeDraft _composeDraft(ComposeContent content) => ComposeDraft(
    draftId: content.draftId,
    to: content.to,
    cc: content.cc,
    bcc: content.bcc,
    subject: content.subject,
    bodyText: content.bodyText,
    bodyHtml: content.bodyHtml,
    quote: content.quote,
    inReplyTo: content.inReplyTo,
    attachments: [
      for (final file in content.attachments)
        ComposeFile(id: file.id, filename: file.filename, size: file.size),
    ],
  );

  @override
  Future<ComposeFile> stageComposeFile({
    required String accountId,
    required String filename,
    required List<int> bytes,
  }) async {
    final core = _active;
    try {
      final file = await core.composeSession.stageComposeAttachment(
        accountId,
        filename,
        Uint8List.fromList(bytes),
      );
      return ComposeFile(id: file.id, filename: file.filename, size: file.size);
    } catch (_) {
      throw 'The attachment could not be staged. Check its size and retry.';
    }
  }

  @override
  Future<void> cleanupComposeFile({
    required String accountId,
    required String attachmentId,
  }) async {
    try {
      await _active.composeSession.cleanupComposeAttachment(
        accountId,
        attachmentId,
      );
    } catch (_) {
      throw 'The temporary attachment could not be removed.';
    }
  }

  @override
  Future<ComposeDraft> saveCompose({
    required String accountId,
    required ComposeRequest request,
  }) async {
    try {
      final content = await _active.composeSession.saveComposeDraft(
        accountId,
        _composeInput(request),
      );
      return _composeDraft(content);
    } catch (_) {
      throw 'The draft could not be saved. Your input is still available.';
    }
  }

  @override
  Future<void> deleteCompose({
    required String accountId,
    required String draftId,
  }) async {
    try {
      await _active.composeSession.deleteComposeDraft(accountId, draftId);
    } catch (_) {
      throw 'The draft could not be deleted. Check access and retry.';
    }
  }

  @override
  Future<List<ComposeDraft>> listCompose({required String accountId}) async {
    try {
      final drafts = await _active.composeSession.listComposeDrafts(accountId);
      return [for (final draft in drafts) _composeDraft(draft)];
    } catch (_) {
      throw 'Drafts could not be loaded. Check access and retry.';
    }
  }

  @override
  Future<DeliveryStatus> sendCompose({
    required String accountId,
    required ComposeRequest request,
  }) async {
    final core = _active;
    try {
      final report = await core.composeSession.sendComposedMessage(
        accountId,
        _composeInput(request),
      );
      return switch (report.disposition) {
        SendDisposition.sent => DeliveryStatus.sent,
        SendDisposition.finalizePending => DeliveryStatus.finalizePending,
        SendDisposition.outcomeUnknown => DeliveryStatus.outcomeUnknown,
      };
    } catch (_) {
      throw 'The message could not be sent. It remains available as a draft.';
    }
  }

  @override
  Future<ComposeDraft> prepareReply({
    required String accountId,
    String? folderId,
    required String messageId,
    required ReplyIntent intent,
  }) async {
    try {
      final content = await _active.composeSession.prepareComposeReply(
        _scope(accountId, folderId, messageId),
        switch (intent) {
          ReplyIntent.reply => ComposeIntent.reply,
          ReplyIntent.replyAll => ComposeIntent.replyAll,
          ReplyIntent.forward => ComposeIntent.forward,
        },
      );
      return _composeDraft(content);
    } catch (_) {
      throw 'The reply could not be prepared. Refresh the message and retry.';
    }
  }

  @override
  Future<RemoteComposePage> listRemoteCompose({
    required String accountId,
    String? cursor,
  }) async {
    try {
      final page = await _active.composeSession.listRemoteComposeDrafts(
        accountId,
        cursor,
      );
      return RemoteComposePage(
        drafts: [
          for (final draft in page.drafts)
            RemoteComposeSummary(
              id: draft.id,
              subject: draft.subject,
              to: draft.to,
            ),
        ],
        nextPage: page.nextPage,
      );
    } catch (_) {
      throw 'Remote drafts could not be loaded. Check the connection and retry.';
    }
  }

  @override
  Future<ComposeDraft> recoverRemoteCompose({
    required String accountId,
    required String remoteId,
  }) async {
    try {
      final content = await _active.composeSession.recoverRemoteComposeDraft(
        accountId,
        remoteId,
      );
      return _composeDraft(content);
    } catch (_) {
      throw 'The remote draft could not be recovered. It may have changed or been deleted.';
    }
  }

  // -------------------------------------------------------------
  // Templates + signatures
  // -------------------------------------------------------------

  SavedEmailTemplate _template(EmailTemplate template) => SavedEmailTemplate(
    id: template.id,
    name: template.name,
    subject: template.subject,
    bodyText: templateBodyText(template),
    bodyHtml: template.body,
    createdAt: template.createdAt,
  );

  @override
  Future<List<SavedEmailTemplate>> listEmailTemplates({
    required String accountId,
  }) async {
    try {
      final templates = await _active.userData.listTemplates();
      return [for (final template in templates) _template(template)];
    } catch (_) {
      throw 'Templates could not be loaded. Check access and retry.';
    }
  }

  @override
  Future<SavedEmailTemplate> saveEmailTemplate({
    required String accountId,
    required String name,
    required String subject,
    required String bodyText,
    String? bodyHtml,
    required bool deduplicateByContent,
  }) async {
    try {
      final template = await _active.userData.saveTemplate(
        SaveEmailTemplateRequest(
          name: name,
          subject: subject,
          body: bodyHtml ?? bodyText,
          bodyText: bodyText,
          deduplicateByContent: deduplicateByContent,
        ),
      );
      return _template(template);
    } catch (_) {
      throw 'The template could not be saved. Check the content and retry.';
    }
  }

  @override
  Future<SavedEmailTemplate> updateEmailTemplate({
    required String accountId,
    required String templateId,
    required String name,
    required String subject,
    required String bodyText,
    String? bodyHtml,
  }) async {
    try {
      final template = await _active.userData.updateTemplate(
        templateId,
        SaveEmailTemplateRequest(
          name: name,
          subject: subject,
          body: bodyHtml ?? bodyText,
          bodyText: bodyText,
        ),
      );
      return _template(template);
    } catch (_) {
      throw 'The template could not be updated. Reload it and retry.';
    }
  }

  @override
  Future<SavedEmailTemplate> importEmailTemplate({
    required String accountId,
    required String name,
    required String subject,
    required String bodyHtml,
  }) async {
    try {
      final template = await _active.userData.saveTemplate(
        SaveEmailTemplateRequest(
          name: name,
          subject: subject,
          body: bodyHtml,
          deduplicateByContent: true,
        ),
      );
      return _template(template);
    } catch (_) {
      throw 'The template could not be imported. Check the content and retry.';
    }
  }

  @override
  Future<void> deleteEmailTemplate({
    required String accountId,
    required String templateId,
  }) async {
    try {
      await _active.userData.deleteTemplate(templateId);
    } catch (_) {
      throw 'The template could not be deleted. Check access and retry.';
    }
  }

  @override
  Future<SavedEmailSignature> getEmailSignature({
    required String accountId,
  }) async {
    try {
      final content = await _active.userData.getSignatureContent(accountId);
      return SavedEmailSignature(
        bodyText: content.bodyText,
        bodyHtml: content.bodyHtml,
      );
    } catch (_) {
      throw 'The signature could not be loaded. Check access and retry.';
    }
  }

  @override
  Future<void> setEmailSignature({
    required String accountId,
    required String signature,
    String? signatureHtml,
  }) async {
    try {
      await _active.userData.setSignatureContent(
        accountId,
        signature,
        signatureHtml,
      );
    } catch (_) {
      throw 'The signature could not be saved. Check access and retry.';
    }
  }

  @override
  Future<String> migrateEmailSignatureIfAbsent({
    required String accountId,
    required String signature,
  }) async {
    try {
      return await _active.userData.migrateSignatureIfAbsent(
        accountId,
        signature,
      );
    } catch (_) {
      throw 'The signature could not be migrated. Check access and retry.';
    }
  }

  // -------------------------------------------------------------
  // Contacts
  // -------------------------------------------------------------

  ContactAddressLabel _contactLabel(String label) => switch (label) {
    'work' => ContactAddressLabel.work,
    'personal' => ContactAddressLabel.personal,
    _ => ContactAddressLabel.other,
  };

  String _contactLabelName(ContactAddressLabel label) => switch (label) {
    ContactAddressLabel.work => 'work',
    ContactAddressLabel.personal => 'personal',
    ContactAddressLabel.other => 'other',
  };

  ContactSnapshot _contactSnapshot(ContactRecord record) => ContactSnapshot(
    id: record.id,
    displayName: record.displayName,
    notes: record.notes,
    isFavorite: record.isFavorite,
    emails: [
      for (final email in record.emails)
        ContactAddress(
          id: email.id,
          address: email.address,
          label: _contactLabel(email.label),
          isPrimary: email.isPrimary,
        ),
    ],
    createdAt: record.createdAt,
    updatedAt: record.updatedAt,
  );

  ContactRecord _contactRecord(ContactSnapshot snapshot) => ContactRecord(
    id: snapshot.id,
    displayName: snapshot.displayName,
    notes: snapshot.notes,
    isFavorite: snapshot.isFavorite,
    emails: [
      for (final email in snapshot.emails)
        ContactEmailRecord(
          id: email.id ?? '',
          address: email.address,
          label: _contactLabelName(email.label),
          isPrimary: email.isPrimary,
        ),
    ],
    createdAt: snapshot.createdAt,
    updatedAt: snapshot.updatedAt,
  );

  @override
  Future<ContactSnapshot> contactForEditing({required String contactId}) async {
    try {
      return _contactSnapshot(_active.contacts.contactForEditing(contactId));
    } catch (_) {
      throw 'The contact could not be loaded. Refresh and retry.';
    }
  }

  @override
  Future<ContactSnapshot> saveContact({
    required ContactSaveRequest request,
  }) async {
    try {
      final record = _active.contacts.saveContact(
        request.expected == null ? null : _contactRecord(request.expected!),
        ContactInput(
          displayName: request.displayName,
          notes: request.notes,
          isFavorite: request.isFavorite,
          emails: [
            for (final email in request.emails)
              ContactEmailInput(
                address: email.address,
                label: _contactLabelName(email.label),
                isPrimary: email.isPrimary,
              ),
          ],
        ),
      );
      return _contactSnapshot(record);
    } catch (_) {
      throw 'The contact could not be saved. Check addresses and limits, or reload a changed contact.';
    }
  }

  @override
  Future<void> deleteContact({
    required ContactSnapshot expected,
    required bool suppressAddresses,
  }) async {
    try {
      _active.contacts.deleteContact(
        _contactRecord(expected),
        suppressAddresses,
      );
    } catch (_) {
      throw 'The contact could not be deleted. Refresh and retry.';
    }
  }

  @override
  Future<ContactSnapshot> setContactFavorite({
    required ContactSnapshot expected,
    required bool isFavorite,
  }) async {
    try {
      final record = _active.contacts.setContactFavorite(
        _contactRecord(expected),
        isFavorite,
      );
      return _contactSnapshot(record);
    } catch (_) {
      throw 'The favorite could not be changed. Refresh and retry.';
    }
  }

  @override
  Future<ContactImportResult> importContactsVcard({
    required String data,
  }) async {
    try {
      final result = _active.contacts.importContactsVcard(data);
      return ContactImportResult(
        created: result.created,
        merged: result.merged,
        skipped: result.skipped,
        invalid: result.invalid,
        errors: result.errors,
      );
    } catch (_) {
      throw 'Contacts could not be imported. Check the file and retry.';
    }
  }

  @override
  Future<String> exportContactsVcard() async {
    try {
      return _active.contacts.exportContactsVcard();
    } catch (_) {
      throw 'Contacts could not be exported. Retry.';
    }
  }

  @override
  Future<List<RecipientSuggestion>> searchContactSuggestions({
    required String accountId,
    required String query,
  }) async {
    try {
      final suggestions = _active.contacts.searchContactSuggestions(
        accountId,
        query,
      );
      return [
        for (final suggestion in suggestions)
          RecipientSuggestion(
            name: suggestion.name,
            address: suggestion.address,
            isSaved: suggestion.contactId != null,
            isFavorite: suggestion.isFavorite,
          ),
      ];
    } catch (_) {
      throw 'Contact suggestions could not be loaded. Retry.';
    }
  }

  @override
  Future<void> suppressContactSuggestion({
    required String accountId,
    required String address,
  }) async {
    try {
      _active.contacts.suppressContactSuggestion(accountId, address);
    } catch (_) {
      throw 'The suggestion could not be hidden. Check access and retry.';
    }
  }

  // -------------------------------------------------------------
  // Calendar invitations
  // -------------------------------------------------------------

  InvitationTime _inviteTime(InviteTime time) => InvitationTime(
    utcEpoch: time.utcEpoch,
    tzid: time.tzid,
    local: time.local,
    dateOnly: time.dateOnly,
  );

  MeetingInvitation _invite(MeetingInvite invite) => MeetingInvitation(
    attachmentId: invite.attachmentId,
    summary: invite.summary,
    location: invite.location,
    organizerName: invite.organizerName,
    organizerEmail: invite.organizerEmail,
    start: invite.start == null ? null : _inviteTime(invite.start!),
    end: invite.end == null ? null : _inviteTime(invite.end!),
    allDay: invite.allDay,
    cancelled: invite.cancelled,
    recurring: invite.recurring,
    sequence: invite.sequence,
  );

  @override
  Future<MeetingInvitationCheck> checkMeetingInvitation({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    try {
      final value = await _active.calendar.inspectMeetingInvitation(
        _scope(accountId, folderId, messageId),
      );
      return MeetingInvitationCheck(
        invitation: value.invitation == null
            ? null
            : _invite(value.invitation!),
        mimeTypes: value.diagnostic.mimeTypes,
        calendarParts: value.diagnostic.calendarParts,
        methods: value.diagnostic.methods,
        events: [
          for (final event in value.diagnostic.events)
            InvitationEventTiming(
              start: event.start,
              end: event.end,
              duration: event.duration,
            ),
        ],
        hasOutlookLink: value.diagnostic.hasOutlookLink,
        hasTnef: value.diagnostic.hasTnef,
        incomplete: value.diagnostic.incomplete,
      );
    } catch (_) {
      throw 'Original invitation checks require an available IMAP message up to 20 MiB. Check the connection and retry.';
    }
  }

  @override
  Future<AttachmentExport> calendarInvitationFile({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    try {
      final bytes = await _active.calendar.calendarInvitationFile(
        _scope(accountId, folderId, messageId),
      );
      return AttachmentExport(filename: 'invitation.ics', bytes: bytes);
    } catch (_) {
      throw 'The original invitation is unavailable, changed or cancelled. Reload and check again.';
    }
  }

  // -------------------------------------------------------------
  // Interactive OAuth sign-in
  // -------------------------------------------------------------

  final _signInTickets =
      <
        OAuthSignInTicket,
        ({
          core_oauth.OAuthAuthorization authorization,
          String? displayName,
          String? accountLabel,
        })
      >{};

  @override
  Future<OAuthSignInLaunch> beginOauthSignIn({
    required OAuthProvider provider,
    required String displayName,
    String? accountLabel,
    required AccountProxyPolicy proxyPolicy,
    String? proxyHost,
    int? proxyPort,
  }) async {
    final core = _active;
    try {
      final authorization = await core.oauthInteractive.begin(
        switch (provider) {
          OAuthProvider.gmail => 'gmail',
          OAuthProvider.outlook => 'outlook',
        },
        displayName: displayName,
        accountLabel: accountLabel,
        proxy: accountProxySettingFromParts(
          proxyModeOf(proxyPolicy),
          proxyHost,
          proxyPort,
          'Account proxy',
        ),
      );
      final ticket = OAuthSignInTicket(
        onCancel: () async => authorization.cancel(),
      );
      _signInTickets[ticket] = (
        authorization: authorization,
        displayName: displayName,
        accountLabel: accountLabel,
      );
      return OAuthSignInLaunch(
        authorizationUrl: authorization.authorizationUrl,
        redirectUri: authorization.redirectUri,
        ticket: ticket,
      );
    } on SignInIssue { rethrow; } catch (_) {
      throw 'Sign-in could not start. Check the connection and OAuth app configuration, then retry.';
    }
  }

  @override
  Future<AccountSummary> finishOauthSignIn({
    String? reconnectAccountId,
    required OAuthSignInTicket ticket,
    String? callbackUrl,
  }) async {
    final core = _active;
    const finishError =
        'Sign-in did not finish. It may have expired, been cancelled, or already exist. Check the connection and OAuth app configuration, then retry.';
    final pending = _signInTickets.remove(ticket);
    if (pending == null) throw finishError;
    try {
      final registration = await pending.authorization.exchange(
        callbackUrl: callbackUrl,
      );
      pending.authorization.ensureActive();
      if (!identical(core, _active)) throw finishError;
      final record = await registration.save(core.accountAdmin, core.store, reconnectAccountId: reconnectAccountId);
      return record.toFacade();
    } on SignInIssue { rethrow; } catch (_) {
      throw finishError;
    }
  }

  // -------------------------------------------------------------
  // Sync runtime
  // -------------------------------------------------------------

  final _syncWorkers = <MailSyncWorker, core_sync.MailSyncWorker>{};

  @override
  Future<MailSyncWorker> startSync({
    required String accountId,
    required int pollIntervalSecs,
  }) async {
    final core = _active;
    try {
      final worker = await core.syncRuntime.startSync(
        accountId,
        pollIntervalSecs,
      );
      final facade = MailSyncWorker(
        onRequestStop: () => worker.requestStop(),
        onDispose: () => worker.stop(),
      );
      _syncWorkers[facade] = worker;
      return facade;
    } catch (_) {
      throw 'Sync could not start. Check this account and wait for its previous worker to stop, then retry.';
    }
  }

  core_sync.MailSyncWorker _coreWorker(MailSyncWorker worker) {
    final core = _syncWorkers[worker];
    if (core == null) throw StateError('Sync worker is unavailable');
    return core;
  }

  @override
  Future<void> stopSync({required MailSyncWorker worker}) async {
    final core = _coreWorker(worker);
    _syncWorkers.remove(worker);
    await core.stop();
  }

  @override
  Stream<MailSyncEvent> runSync({required MailSyncWorker worker}) {
    final coreWorker = _coreWorker(worker);
    final runtime = _active.syncRuntime;
    late StreamController<MailSyncEvent> controller;
    controller = StreamController<MailSyncEvent>(
      onListen: () {
        runtime
            .runSync(coreWorker, (update) {
              if (controller.isClosed) return false;
              controller.add(_syncEvent(update));
              return true;
            })
            .then(
              (_) {
                if (!controller.isClosed) controller.close();
              },
              onError: (Object error, StackTrace stack) {
                if (!controller.isClosed) controller.addError(error, stack);
              },
            );
      },
      onCancel: () => coreWorker.requestStop(),
    );
    return controller.stream;
  }

  MailSyncEvent _syncEvent(core_sync.MailSyncUpdate update) {
    return switch (update) {
      core_sync.SyncWaiting() => const MailSyncEvent(
        phase: MailSyncPhase.waiting,
      ),
      core_sync.SyncProgressUpdate(:final update) => switch (update) {
        core_sync.ManualPreparing() => const MailSyncEvent(
          phase: MailSyncPhase.preparing,
        ),
        core_sync.ManualFetching() => const MailSyncEvent(
          phase: MailSyncPhase.fetching,
        ),
        core_sync.ManualProcessed(:final count) => MailSyncEvent(
          phase: MailSyncPhase.processing,
          processed: count,
        ),
        core_sync.ManualNewMail(:final count) => MailSyncEvent(
          phase: MailSyncPhase.processing,
          newMailCount: count,
        ),
      },
      core_sync.SyncCompleted(:final unreadCount, :final newMailCount) =>
        MailSyncEvent(
          phase: MailSyncPhase.completed,
          unreadCount: unreadCount,
          newMailCount: newMailCount,
        ),
      core_sync.SyncFailed() => const MailSyncEvent(
        phase: MailSyncPhase.failed,
      ),
      core_sync.SyncImapMode(:final idleAvailable) => MailSyncEvent(
        phase: idleAvailable
            ? MailSyncPhase.imapIdle
            : MailSyncPhase.imapPolling,
      ),
    };
  }

  @override
  Stream<MailboxSyncEvent> syncAccountOnce({required String accountId}) {
    final runtime = _active.syncRuntime;
    late StreamController<MailboxSyncEvent> controller;
    var newMail = 0;
    controller = StreamController<MailboxSyncEvent>(
      onListen: () {
        runtime
            .syncAccountOnceWithUpdates(accountId, (update) {
              if (controller.isClosed) return;
              switch (update) {
                case core_sync.ManualPreparing():
                  controller.add(
                    const MailboxSyncEvent(phase: MailboxSyncPhase.preparing),
                  );
                case core_sync.ManualFetching():
                  controller.add(
                    const MailboxSyncEvent(phase: MailboxSyncPhase.fetching),
                  );
                case core_sync.ManualProcessed(:final count):
                  controller.add(
                    MailboxSyncEvent(
                      phase: MailboxSyncPhase.processing,
                      processed: count,
                    ),
                  );
                case core_sync.ManualNewMail(:final count):
                  newMail = count;
              }
            })
            .then(
              (unread) {
                if (!controller.isClosed) {
                  controller.add(
                    MailboxSyncEvent(
                      phase: MailboxSyncPhase.completed,
                      unreadCount: unread,
                      newMailCount: newMail,
                    ),
                  );
                  controller.close();
                }
              },
              onError: (Object error, StackTrace stack) {
                if (!controller.isClosed) {
                  controller.add(
                    const MailboxSyncEvent(phase: MailboxSyncPhase.failed),
                  );
                  controller.addError(error, stack);
                }
              },
            );
      },
    );
    return controller.stream;
  }

  @override
  Future<int> triggerSync({required MailSyncWorker worker}) async {
    try {
      return await _active.syncRuntime.triggerSync(_coreWorker(worker));
    } catch (_) {
      throw 'Sync could not be triggered for this worker. Restart sync and retry.';
    }
  }

  @override
  Future<void> networkOnline({required MailSyncWorker worker}) async {
    try {
      await _active.syncRuntime.networkOnline(_coreWorker(worker));
    } catch (_) {
      throw 'Network recovery could not reach this sync worker.';
    }
  }

  @override
  Future<void> windowFocus({required MailSyncWorker worker}) async {
    try {
      await _active.syncRuntime.windowFocus(_coreWorker(worker));
    } catch (_) {
      throw 'Window-focus recovery could not reach this sync worker.';
    }
  }

  @override
  Future<void> providerPush({required MailSyncWorker worker}) async {
    try {
      await _active.syncRuntime.providerPush(_coreWorker(worker));
    } catch (_) {
      throw 'Provider push could not reach this sync worker.';
    }
  }

  // -------------------------------------------------------------
  // Push
  // -------------------------------------------------------------

  PushSettings _pushSettings(core_push.PushSettings settings) => PushSettings(
    enabled: settings.enabled,
    serverUrl: settings.serverUrl,
    deviceId: settings.deviceId,
    platform: settings.platform,
    registered: settings.registered,
    hasPushToken: settings.hasPushToken,
    lastSyncedAt: settings.lastSyncedAt,
  );

  core_push.PushSettings _corePushSettings(PushSettings settings) =>
      core_push.PushSettings(
        enabled: settings.enabled,
        serverUrl: settings.serverUrl,
        deviceId: settings.deviceId,
        platform: settings.platform,
        registered: settings.registered,
        hasPushToken: settings.hasPushToken,
        lastSyncedAt: settings.lastSyncedAt,
      );

  @override
  Future<PushSettings> pushSettings() async {
    try {
      return _pushSettings(await _active.push.pushSettings());
    } catch (_) {
      throw 'Push settings could not be loaded. Retry.';
    }
  }

  @override
  Future<PushSettings> savePushSettings({
    required PushSettings expected,
    required bool enabled,
    required String serverUrl,
  }) async {
    try {
      final saved = await _active.push.savePushSettings(
        _corePushSettings(expected),
        enabled,
        serverUrl,
      );
      return _pushSettings(saved);
    } catch (_) {
      throw 'Push settings changed or could not be saved. Reload and retry.';
    }
  }

  @override
  Future<Map<String,String>> gmailRelayConnection({required PushSettings expected,required String accountId,required String operation,String? flow,String? code}) =>
      _active.push.gmailRelayConnection(_corePushSettings(expected),accountId,operation,flow:flow,code:code);

  @override
  Future<PushSettings> registerPushDevice({
    required PushSettings expected,
    required String platform,
    required String pushToken,
    required String bundleId,
  }) async {
    try {
      final saved = await _active.push.registerPushDevice(
        _corePushSettings(expected),
        platform,
        pushToken,
        bundleId,
      );
      return _pushSettings(saved);
    } catch (_) {
      throw 'Device registration failed. Reload push settings and retry.';
    }
  }

  @override
  Future<PushSettings> unregisterPushDevice({
    required PushSettings expected,
  }) async {
    try {
      final saved = await _active.push.unregisterPushDevice(
        _corePushSettings(expected),
      );
      return _pushSettings(saved);
    } catch (_) {
      throw 'Device unregistration did not finish. Reload push settings and retry.';
    }
  }

  @override
  Future<PushWatchSync> syncPushWatches({
    required PushSettings expected,
  }) async {
    try {
      final sync = await _active.push.syncPushWatches(
        _corePushSettings(expected),
      );
      return PushWatchSync(
        syncedCount: sync.syncedCount,
        failedCount: sync.failedCount,
      );
    } catch (_) {
      throw 'Mailbox watch sync did not finish. Some watches may have been saved; reload and retry.';
    }
  }

  @override
  Future<int> quarantinedPushWatchCount() async {
    try {
      return await _active.push.quarantinedPushWatchCount();
    } catch (_) {
      throw 'Quarantined watches could not be read. Retry.';
    }
  }

  @override
  Future<void> forgetQuarantinedPushWatches() async {
    try {
      await _active.push.forgetQuarantinedPushWatches();
    } catch (_) {
      throw 'Quarantined watches could not be forgotten. Retry.';
    }
  }

  @override
  Future<int> recoverMobileForeground() async {
    try {
      final core = _active;
      return await core.push.recoverMobileForeground(
        detector: core.credentialChanges,
        unreadTotal: () => core.mailSession.unreadCount(),
      );
    } catch (_) {
      throw 'Foreground search recovery is still pending.';
    }
  }

  // -------------------------------------------------------------
  // Backup
  // -------------------------------------------------------------

  core_backup.WebDavRequest _webDav(WebDavRequest request) =>
      core_backup.WebDavRequest(
        url: request.url,
        username: request.username,
        password: request.password,
      );

  BackupSummary _backupSummary(core_backup.BackupPreview preview) =>
      BackupSummary(
        version: preview.version,
        exportedAt: preview.exportedAt,
        accountCount: preview.accountCount,
        ruleCount: preview.ruleCount,
        kanbanCardCount: preview.kanbanCardCount,
        kanbanNoteCount: preview.kanbanNoteCount,
        contactCount: preview.contactCount,
        hasTranslateConfig: preview.hasTranslateConfig,
        hasEncryptedSecrets: preview.hasEncryptedSecrets,
        secretAccountCount: BigInt.from(preview.secretAccountCount),
        hasTranslateSecret: preview.hasTranslateSecret,
        sizeBytes: preview.sizeBytes,
      );

  @override
  Future<AttachmentExport> exportSettingsBackup({
    required bool includeCredentials,
    String? passphrase,
  }) async {
    final core = _active;
    try {
      final bytes = await core.backupSession.exportSettingsBackup(
        core_backup.BackupEncryption(
          includeCredentials: includeCredentials,
          passphrase: passphrase,
        ),
      );
      return AttachmentExport(
        filename: core_backup.settingsBackupFilename,
        bytes: bytes,
      );
    } on core_backup.NoMailboxLoginToExport {
      rethrow;
    } catch (_) {
      throw 'The backup could not be created. Check access and retry.';
    }
  }

  @override
  Future<BackupRestorePreview> previewSettingsBackup({
    required List<int> data,
  }) async {
    try {
      final bytes = Uint8List.fromList(data);
      final preview = _active.backupSession.previewSettingsBackup(bytes);
      return BackupRestorePreview(
        summary: _backupSummary(preview),
        snapshot: BackupRestoreSnapshot(bytes),
      );
    } catch (_) {
      throw 'Choose a supported Pebble settings backup up to 16 MiB.';
    }
  }

  @override
  Future<BackupRestorePreview> previewWebdavBackup({
    required WebDavRequest request,
  }) async {
    try {
      final bytes = await _active.backupSession.downloadWebdavBackup(
        _webDav(request),
      );
      final preview = _active.backupSession.previewSettingsBackup(bytes);
      return BackupRestorePreview(
        summary: _backupSummary(preview),
        snapshot: BackupRestoreSnapshot(bytes),
      );
    } catch (_) {
      throw 'The WebDAV backup could not be read. Check access and retry.';
    }
  }

  @override
  Future<BackupAccountReadiness> restoreSettingsBackup({
    required BackupRestoreSnapshot snapshot,
    String? passphrase,
  }) async {
    final core = _active;
    final payload = snapshot.payload;
    if (payload is! Uint8List) throw 'Backup preview is unavailable';
    try {
      return await core.backupSession.restoreSettingsBackup(
        payload,
        passphrase,
      );
    } catch (_) {
      throw 'The backup could not be restored. Check the password and retry.';
    }
  }

  @override
  Future<void> testWebdavConnection({required WebDavRequest request}) async {
    try {
      await _active.backupSession.testWebdavConnection(_webDav(request));
    } catch (_) {
      throw 'The WebDAV connection failed. Check the address and credentials.';
    }
  }

  @override
  Future<void> backupToWebdav({
    required WebDavRequest request,
    required bool includeCredentials,
    String? passphrase,
  }) async {
    try {
      await _active.backupSession.backupToWebdav(
        _webDav(request),
        core_backup.BackupEncryption(
          includeCredentials: includeCredentials,
          passphrase: passphrase,
        ),
      );
    } on core_backup.NoMailboxLoginToExport {
      rethrow;
    } catch (_) {
      throw 'WebDAV backup did not complete. Check access, credentials and the encryption password.';
    }
  }

  @override
  Future<BackupPreferences?> backupPreferences() async {
    try {
      final config = await _active.backupSession.backupSettings();
      if (config == null) return null;
      return BackupPreferences(
        url: config.url,
        username: config.username,
        hasPassword: config.password.isNotEmpty,
        includesCredentials: config.secretPassphrase != null,
        intervalMinutes: config.intervalMinutes,
        enabled: config.enabled,
      );
    } catch (_) {
      throw 'Saved backup settings could not be read.';
    }
  }

  @override
  Future<void> saveBackupPreferences({
    required WebDavRequest request,
    required bool includeCredentials,
    String? passphrase,
    required int intervalMinutes,
    required bool enabled,
  }) async {
    try {
      await _active.backupSession.saveBackupSettings(
        _webDav(request),
        includeCredentials: includeCredentials,
        passphrase: passphrase,
        intervalMinutes: intervalMinutes,
        enabled: enabled,
      );
    } catch (_) {
      throw 'Backup settings could not be saved. Use HTTPS, a supported interval and credentials for this destination.';
    }
  }

  @override
  Future<void> deleteBackupPreferences() async {
    try {
      await _active.backupSession.deleteBackupSettings();
    } catch (_) {
      throw 'Saved backup settings could not be removed.';
    }
  }

  @override
  Future<bool> runDueAutoBackup() async {
    try {
      return await _active.backupSession.runDueAutoBackup();
    } catch (_) {
      throw 'Scheduled WebDAV backup did not complete.';
    }
  }

  // -------------------------------------------------------------
  // Intelligence
  // -------------------------------------------------------------

  ServiceConfiguration? _aiServiceConfig(AiConfigRecord? record) =>
      record == null
      ? null
      : ServiceConfiguration(
          provider: record.providerType,
          config: record.config,
          enabled: record.isEnabled,
        );

  ServiceConfiguration? _translateServiceConfig(
    TranslateConfigRecord? record,
  ) => record == null
      ? null
      : ServiceConfiguration(
          provider: record.providerType,
          config: record.config,
          enabled: record.isEnabled,
        );

  @override
  Future<IntelligenceSettings> intelligenceSettings() async {
    try {
      final settings = await _active.intelligence.settings();
      return IntelligenceSettings(
        ai: _aiServiceConfig(settings.ai),
        translate: _translateServiceConfig(settings.translate),
      );
    } catch (_) {
      throw 'Service settings could not be loaded. Check access and retry.';
    }
  }

  @override
  Future<void> saveIntelligenceSettings({
    required bool ai,
    required ServiceConfiguration config,
  }) async {
    try {
      await _active.intelligence.saveSettings(
        ai: ai,
        provider: config.provider,
        config: config.config,
        enabled: config.enabled,
      );
    } catch (_) {
      throw 'Service settings could not be saved. Check the configuration and retry.';
    }
  }

  @override
  Future<void> deleteIntelligenceSettings({required bool ai}) async {
    try {
      _active.intelligence.deleteSettings(ai: ai);
    } catch (_) {
      throw 'Service settings could not be removed.';
    }
  }

  @override
  Future<void> testIntelligenceSettings({
    required bool ai,
    required String config,
  }) async {
    try {
      await _active.intelligence.testSettings(ai: ai, config: config);
    } catch (_) {
      throw 'The service connection failed. Check the configuration and retry.';
    }
  }

  @override
  Future<List<String>> intelligenceModels({
    required bool ai,
    required String config,
  }) async {
    try {
      return await _active.intelligence.models(ai: ai, config: config);
    } catch (_) {
      throw 'Models could not be listed. Check the configuration and retry.';
    }
  }

  AssistantResult _assistantResult(core_intel.AssistantResult result) =>
      AssistantResult(
        text: result.text,
        engine: result.engine,
        segments: [
          for (final segment in result.segments)
            BilingualText(source: segment.source, target: segment.target),
        ],
      );

  @override
  Future<AssistantResult> readerIntelligence({
    required String accountId,
    String? folderId,
    required String messageId,
    required bool summarize,
    required String targetLang,
  }) async {
    try {
      final result = await _active.intelligence.readerIntelligence(
        _scope(accountId, folderId, messageId),
        summarize: summarize,
        targetLang: targetLang,
      );
      return _assistantResult(result);
    } catch (_) {
      throw 'The message action failed. Check service settings and retry.';
    }
  }

  @override
  Future<AssistantResult> assistCompose({
    required String accountId,
    required ComposeAssistantRequest request,
  }) async {
    try {
      final result = await _active.intelligence.assistCompose(
        accountId,
        switch (request.action) {
          AssistantAction.polish => core_intel.AssistantAction.polish,
          AssistantAction.proofread => core_intel.AssistantAction.proofread,
          AssistantAction.translate => core_intel.AssistantAction.translate,
          AssistantAction.helpWrite => core_intel.AssistantAction.helpWrite,
        },
        request.text,
        request.fromLang,
        request.toLang,
        switch (request.tone) {
          AssistantTone.neutral => core_intel.AiTone.neutral,
          AssistantTone.formal => core_intel.AiTone.formal,
          AssistantTone.friendly => core_intel.AiTone.friendly,
          AssistantTone.concise => core_intel.AiTone.concise,
        },
        switch (request.length) {
          AssistantLength.short => core_intel.AiLength.short,
          AssistantLength.medium => core_intel.AiLength.medium,
          AssistantLength.long => core_intel.AiLength.long,
        },
        request.context,
      );
      return _assistantResult(result);
    } catch (_) {
      throw 'The writing action failed. Your original text is retained. Check service settings and retry.';
    }
  }

  // -------------------------------------------------------------
  // Profile settings: rules + pending operations
  // -------------------------------------------------------------

  MailRule _mailRule(RuleRecord rule) => MailRule(
    id: rule.id,
    name: rule.name,
    priority: rule.priority,
    conditions: rule.conditions,
    actions: rule.actions,
    isEnabled: rule.isEnabled,
    createdAt: rule.createdAt,
    updatedAt: rule.updatedAt,
  );

  RuleRecord _ruleRecord(MailRule rule) => RuleRecord(
    id: rule.id,
    name: rule.name,
    priority: rule.priority,
    conditions: rule.conditions,
    actions: rule.actions,
    isEnabled: rule.isEnabled,
    createdAt: rule.createdAt,
    updatedAt: rule.updatedAt,
  );

  @override
  Future<ProfileSettings> profileSettings() async {
    final core = _active;
    try {
      final settings = await core.profileSettings.profileSettings();
      return ProfileSettings(
        proxyHost: settings.proxy?.host,
        proxyPort: settings.proxy?.port,
        rules: [for (final rule in settings.rules) _mailRule(rule)],
        trustedSenders: [
          for (final entry in settings.trustedSenders)
            SenderTrustEntry(
              email: entry.email,
              level: entry.trustType == 'all'
                  ? SenderTrustLevel.all
                  : SenderTrustLevel.images,
            ),
        ],
        pending: [
          for (final op in settings.pending)
            PendingOperation(
              id: op.id,
              accountId: op.accountId,
              messageId: op.messageId,
              operation: op.opType,
              status: pendingMailOpStatusWire(op.status),
              attempts: op.attempts,
              nextRetryAt: op.nextRetryAt,
            ),
        ],
        pendingCount: settings.pendingSummary.pendingCount,
        inProgressCount: settings.pendingSummary.inProgressCount,
        failedCount: settings.pendingSummary.failedCount,
      );
    } catch (_) {
      throw 'Profile settings could not be loaded. Check access and retry.';
    }
  }

  @override
  Future<MailRule> saveMailRule({
    MailRule? expected,
    required String name,
    required int priority,
    required String conditions,
    required String actions,
    required bool isEnabled,
  }) async {
    try {
      final saved = _active.profileSettings.saveMailRule(
        expected: expected == null ? null : _ruleRecord(expected),
        name: name,
        priority: priority,
        conditions: conditions,
        actions: actions,
        isEnabled: isEnabled,
      );
      return _mailRule(saved);
    } catch (_) {
      throw 'The rule could not be saved. Reload and retry.';
    }
  }

  @override
  Future<void> deleteMailRule({required MailRule expected}) async {
    try {
      _active.profileSettings.deleteMailRule(_ruleRecord(expected));
    } catch (_) {
      throw 'The rule changed or could not be deleted. Reload and retry.';
    }
  }

  @override
  Future<int> rebuildSearchIndex() async {
    final core = _active;
    try {
      return await refreshSearchIndex(core.store, profileDir, rebuild: true);
    } catch (_) {
      throw 'The local index could not be rebuilt. Existing mail is retained.';
    }
  }
}
