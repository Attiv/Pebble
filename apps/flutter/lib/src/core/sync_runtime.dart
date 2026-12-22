/// The sync session runtime; port of
/// crates/pebble-mail/src/session/sync_runtime.rs,
/// session/sync_runtime/provider.rs (the pass event handler)
/// and session/manual_sync.rs (one-shot passes). Deviations:
/// the Dart provider workers do not expose the Rust workers'
/// progress channels, so passes synthesize started/completed/
/// error progress around each worker run; the runtime drives
/// passes itself (initial/poll/manual) instead of the workers
/// owning the loop, which leaves IMAP IDLE inside the IMAP
/// worker's own run for host wiring; the circuit breaker is
/// the session-level consecutive-failure gate (5 failures,
/// 5 minutes) rather than each worker's internal backoff.
library;

import 'dart:async';
import 'dart:io';

import 'connector.dart';
import 'credentials.dart';
import 'gmail_provider.dart';
import 'gmail_sync.dart';
import 'imap_provider.dart';
import 'imap_sync.dart';
import 'ingest_rules.dart';
import 'outlook_provider.dart';
import 'outlook_sync.dart';
import 'pop3_provider.dart';
import 'pebble_log.dart';
import 'pop3_sync.dart';
import 'raw_message.dart';
import 'rules.dart';
import 'store_write.dart';
import 'sync_common.dart';

class SyncException implements Exception {
  SyncException(this.message);
  final String message;
  @override
  String toString() => message;
}

enum SyncTrigger { manual, networkOnline, windowFocus, providerPush }

/// Only user-initiated passes bypass the circuit backoff.
bool syncTriggerBypassesCircuit(SyncTrigger trigger) =>
    trigger == SyncTrigger.manual;

sealed class ManualSyncUpdate {
  const ManualSyncUpdate();
}

class ManualPreparing extends ManualSyncUpdate {
  const ManualPreparing();
  @override
  bool operator ==(Object other) => other is ManualPreparing;
  @override
  int get hashCode => 0;
}

class ManualFetching extends ManualSyncUpdate {
  const ManualFetching();
  @override
  bool operator ==(Object other) => other is ManualFetching;
  @override
  int get hashCode => 1;
}

class ManualProcessed extends ManualSyncUpdate {
  const ManualProcessed(this.count);
  final int count;
  @override
  bool operator ==(Object other) => other is ManualProcessed && other.count == count;
  @override
  int get hashCode => count.hashCode;
}

class ManualNewMail extends ManualSyncUpdate {
  const ManualNewMail(this.count);
  final int count;
  @override
  bool operator ==(Object other) => other is ManualNewMail && other.count == count;
  @override
  int get hashCode => count.hashCode;
}

sealed class MailSyncUpdate {
  const MailSyncUpdate();
}

class SyncWaiting extends MailSyncUpdate {
  const SyncWaiting();
}

class SyncProgressUpdate extends MailSyncUpdate {
  const SyncProgressUpdate(this.update);
  final ManualSyncUpdate update;
}

class SyncCompleted extends MailSyncUpdate {
  const SyncCompleted({required this.unreadCount, required this.newMailCount});
  final int unreadCount;
  final int newMailCount;
}

class SyncFailed extends MailSyncUpdate {
  const SyncFailed();
}

class SyncImapMode extends MailSyncUpdate {
  const SyncImapMode({required this.idleAvailable});
  final bool idleAvailable;
}

/// should_send_new_mail_notification (sync.rs): only fresh,
/// non-reconciliation inbox deliveries notify.
bool shouldSendNewMailNotification(
  PebbleStoreWriter store,
  StoredMessageEvent stored,
) {
  if (!stored.notify ||
      stored.reconciliation ||
      stored.message.isDeleted ||
      stored.message.isDraft ||
      stored.folderIds.isEmpty) {
    return false;
  }
  final folderIds = stored.folderIds.toSet();
  return store
      .listFoldersFull(stored.message.accountId)
      .any((folder) => folder.role == 'inbox' && folderIds.contains(folder.id));
}

class WorkerControl {
  bool stop = false;
  bool finished = false;
  bool started = false;
  int requested = 0;
  (int, int?) completed = (0, null);

  SyncTrigger? _pending;
  Completer<void>? _wake;
  final StreamController<void> _changedController =
      StreamController<void>.broadcast();
  Completer<void>? _finishedCompleter;

  Stream<void> get changed => _changedController.stream;

  void _wakeWorker() {
    final wake = _wake;
    _wake = null;
    wake?.complete();
  }

  void sendTrigger(SyncTrigger trigger) {
    if (stop || finished) return;
    // A timed-out wait must never consume a later click during a poll.
    // All triggers request the same pass, but only a manual pass can
    // acknowledge a pending IMAP request.
    if (_pending != SyncTrigger.manual) _pending = trigger;
    _wakeWorker();
  }

  Future<SyncTrigger?> waitForTrigger(Duration tick) async {
    if (_pending == null && !stop) {
      _wake = Completer<void>();
      final timer = Timer(tick, _wakeWorker);
      await _wake!.future;
      timer.cancel();
    }
    final pending = _pending;
    _pending = null;
    return pending;
  }

  void requestStop() {
    if (stop) return;
    stop = true;
    _wakeWorker();
    _changedController.add(null);
    // A reserved worker may be stopped before its stream starts.
    if (!started) {
      started = true;
      _finish();
    }
  }

  void _finish() {
    finished = true;
    _changedController.add(null);
    final completer = _finishedCompleter;
    if (completer != null && !completer.isCompleted) completer.complete();
    _wakeWorker();
  }

  void markFinished() => _finish();

  Future<void> stopped() {
    if (finished) return Future.value();
    return (_finishedCompleter ??= Completer<void>()).future;
  }

  void completePass(int request, int? unread) {
    if (request <= completed.$1) return;
    completed = (request, unread);
    _changedController.add(null);
  }
}

/// A single-use, profile-scoped provider worker handle.
class MailSyncWorker {
  MailSyncWorker({
    required this.accountId,
    required this.interval,
    required this.control,
  });

  final String accountId;
  final Duration interval;
  final WorkerControl control;

  void requestStop() => control.requestStop();

  Future<void> stop() async {
    requestStop();
    await control.stopped();
  }
}

/// The provider-pass event handler (sync_runtime/provider.rs):
/// applies ingest rules to stored messages, counts new-mail
/// notifications, and settles manual receipts on pass end.
class SyncPassEventHandler {
  SyncPassEventHandler({
    required this.store,
    required this.accountId,
    required this.control,
    required this.emit,
    required this.manualPhaseRequired,
    required this.unreadTotal,
    this.onSearchRefresh,
  });

  final PebbleStoreWriter store;
  final String accountId;
  final WorkerControl control;
  final void Function(MailSyncUpdate) emit;
  final bool manualPhaseRequired;
  final int Function() unreadTotal;
  final void Function()? onSearchRefresh;

  int _request = 0;
  int _processed = 0;
  int _notifications = 0;
  bool _failed = false;
  RuleEngine? _rules;
  bool active = false;

  void onRuntime(bool idleAvailable) {
    emit(SyncImapMode(idleAvailable: idleAvailable));
  }

  void onMessage(StoredMessageEvent stored) {
    if (stored.message.accountId != accountId) {
      control.requestStop();
      return;
    }
    if (shouldSendNewMailNotification(store, stored)) _notifications++;
    final rules = _rules;
    if (rules != null) {
      applyIngestRules(store, rules, stored.message,
          reconciliation: stored.reconciliation);
    } else {
      _failed = true;
      emit(const SyncFailed());
    }
    _processed++;
    if (_processed == 1 || _processed % 10 == 0) {
      emit(SyncProgressUpdate(ManualProcessed(_processed)));
    }
  }

  void onProgress(String progressAccountId, String status, String phase) {
    if (progressAccountId != accountId) {
      control.requestStop();
      return;
    }
    switch (status) {
      case 'started':
        RuleEngine? rules;
        try {
          rules = RuleEngine.fromRules(store.listRules());
        } catch (_) {
          rules = null;
        }
        _request =
            (!manualPhaseRequired || phase == 'manual') ? control.requested : 0;
        _processed = 0;
        _notifications = 0;
        _failed = rules == null;
        _rules = rules;
        active = true;
        emit(const SyncProgressUpdate(ManualPreparing()));
        emit(const SyncProgressUpdate(ManualFetching()));
      case 'completed':
        try {
          onSearchRefresh?.call();
        } catch (_) {
          // Search recovery remains queued after synchronization.
        }
        if (!_failed) {
          if (_processed > 1 && _processed % 10 != 0) {
            emit(SyncProgressUpdate(ManualProcessed(_processed)));
          }
          store.markRestoredFirstSyncComplete(accountId);
          final unread = unreadTotal();
          control.completePass(_request, unread);
          emit(SyncCompleted(unreadCount: unread, newMailCount: _notifications));
        } else {
          control.completePass(_request, null);
          emit(const SyncFailed());
        }
        active = false;
      case 'error':
        _failed = true;
        control.completePass(_request, null);
        active = false;
        emit(const SyncFailed());
    }
  }

  void onError() {
    _failed = true;
    emit(const SyncFailed());
  }
}

typedef SyncPassExecutor = Future<bool> Function(
  String accountId,
  String phase,
  SyncPassEventHandler handler,
);

class SyncRuntimeService {
  SyncRuntimeService({
    required this.store,
    required this.connector,
    required this.attachmentsDir,
    this.passExecutor,
    this.onSearchRefresh,
  });

  final PebbleStoreWriter store;
  final PebbleMailConnector connector;
  final String attachmentsDir;
  final SyncPassExecutor? passExecutor;
  final void Function()? onSearchRefresh;

  final Map<String, WorkerControl> _workers = {};

  int _unreadTotal() => store
      .getUnreadCountsByAccount()
      .values
      .fold(0, (sum, count) => sum + count);

  Future<MailSyncWorker> startSync(String accountId, int pollIntervalSecs) async {
    if (pollIntervalSecs < 15 || pollIntervalSecs > 3600) {
      throw MailValidationError('Sync polling interval must be 15–3600 seconds');
    }
    if (store.getFullAccount(accountId) == null) {
      throw MailValidationError('Account is no longer available');
    }
    final existing = _workers[accountId];
    if (existing != null && !existing.finished) {
      throw MailValidationError('Sync is already active for this account');
    }
    final control = WorkerControl();
    _workers[accountId] = control;
    return MailSyncWorker(
      accountId: accountId,
      interval: Duration(seconds: pollIntervalSecs),
      control: control,
    );
  }

  bool _owns(MailSyncWorker worker) =>
      identical(_workers[worker.accountId], worker.control);

  void _sendTrigger(MailSyncWorker worker, SyncTrigger trigger) {
    if (!_owns(worker) || worker.control.stop) {
      throw MailValidationError('Sync worker is no longer available');
    }
    worker.control.sendTrigger(trigger);
  }

  Future<void> networkOnline(MailSyncWorker worker) async =>
      _sendTrigger(worker, SyncTrigger.networkOnline);

  Future<void> windowFocus(MailSyncWorker worker) async =>
      _sendTrigger(worker, SyncTrigger.windowFocus);

  Future<void> providerPush(MailSyncWorker worker) async =>
      _sendTrigger(worker, SyncTrigger.providerPush);

  Future<int> triggerSync(MailSyncWorker worker) async {
    if (!_owns(worker) || worker.control.stop) {
      throw MailValidationError('Sync worker is no longer available');
    }
    final control = worker.control;
    final request = ++control.requested;
    control.sendTrigger(SyncTrigger.manual);
    while (true) {
      final (sequence, unread) = control.completed;
      if (sequence >= request) {
        if (unread == null) {
          throw SyncException('Triggered synchronization failed');
        }
        return unread;
      }
      if (control.stop || control.finished) {
        throw SyncException('Sync worker stopped before completing this request');
      }
      await control.changed.first;
    }
  }

  Future<void> stopAccountSync(String accountId) async {
    final control = _workers[accountId];
    if (control == null) return;
    control.requestStop();
    await control.stopped();
  }

  Future<void> stopAllSyncs() async {
    final controls = _workers.values.toList();
    for (final control in controls) {
      control.requestStop();
    }
    for (final control in controls) {
      await control.stopped();
    }
  }

  SyncPassEventHandler _handlerFor(
    MailSyncWorker worker,
    void Function(MailSyncUpdate) emit,
    bool manualPhaseRequired,
  ) =>
      SyncPassEventHandler(
        store: store,
        accountId: worker.accountId,
        control: worker.control,
        emit: emit,
        manualPhaseRequired: manualPhaseRequired,
        unreadTotal: _unreadTotal,
        onSearchRefresh: onSearchRefresh,
      );

  Future<void> runSync(
    MailSyncWorker worker,
    bool Function(MailSyncUpdate) update,
  ) async {
    if (!_owns(worker)) {
      throw MailValidationError('Sync belongs to another editing session');
    }
    final control = worker.control;
    if (control.started) {
      throw MailValidationError('Sync was already started or stopped');
    }
    control.started = true;
    try {
      if (!update(const SyncProgressUpdate(ManualPreparing()))) {
        control.requestStop();
        return;
      }
      final account = store.getFullAccount(worker.accountId);
      if (account == null) {
        throw MailValidationError('Account is no longer available');
      }
      final handler = _handlerFor(
        worker,
        (event) {
          if (!update(event)) control.requestStop();
        },
        account.provider == 'imap',
      );
      var failures = 0;
      DateTime? circuitOpenUntil;
      var phase = 'initial';
      // A recovery trigger (network came back, window focus, provider
      // push) means the outside world changed, so it gets one probe pass
      // even while the failure circuit is open. Consuming it without a
      // pass would make mail wait out the rest of the cooldown.
      var probe = false;
      while (!control.stop) {
        final circuitOpen =
            circuitOpenUntil != null && DateTime.now().isBefore(circuitOpenUntil);
        if (phase == 'initial' || phase == 'manual' || probe || !circuitOpen) {
          probe = false;
          final ok = await _runPass(worker.accountId, phase, handler);
          if (ok) {
            failures = 0;
            circuitOpenUntil = null;
          } else {
            failures++;
            if (failures >= 5) {
              circuitOpenUntil = DateTime.now().add(const Duration(minutes: 5));
            }
          }
        }
        if (control.stop) break;
        // Wait for the next trigger, the poll interval, or a
        // 15-second heartbeat tick (Waiting updates while idle). Never
        // sleep past the end of the breaker cooldown: probe as soon as
        // it expires instead of waiting for a whole extra interval.
        phase = 'poll';
        var deadline = DateTime.now().add(worker.interval);
        if (circuitOpenUntil != null &&
            circuitOpenUntil.isAfter(DateTime.now()) &&
            circuitOpenUntil.isBefore(deadline)) {
          deadline = circuitOpenUntil;
        }
        while (!control.stop && DateTime.now().isBefore(deadline)) {
          final remaining = deadline.difference(DateTime.now());
          final tick = remaining < const Duration(seconds: 15)
              ? remaining
              : const Duration(seconds: 15);
          final trigger = await control.waitForTrigger(tick);
          if (control.stop) break;
          if (trigger != null) {
            phase = trigger == SyncTrigger.manual ? 'manual' : 'poll';
            probe = trigger != SyncTrigger.manual;
            break;
          }
          if (!handler.active && !update(const SyncWaiting())) {
            control.requestStop();
          }
        }
      }
    } finally {
      control.requestStop();
      control.markFinished();
    }
  }

  Future<bool> _runPass(
    String accountId,
    String phase,
    SyncPassEventHandler handler,
  ) async {
    final executor = passExecutor;
    if (executor != null) return executor(accountId, phase, handler);
    handler.onProgress(accountId, 'started', phase);
    var failed = false;
    try {
      await _dispatchPass(accountId, handler.onMessage, () => failed = true);
    } catch (error, stack) {
      failed = true;
      logPebbleError('sync pass $phase failed for account $accountId', error, stack);
    }
    if (failed) {
      handler.onProgress(accountId, 'error', phase);
      return false;
    }
    handler.onProgress(accountId, 'completed', phase);
    return true;
  }

  /// Build the provider worker for one pass and run it to
  /// completion (manual_sync.rs run closure).
  Future<void> _dispatchPass(
    String accountId,
    void Function(StoredMessageEvent) onMessage,
    void Function() onError,
  ) async {
    final account = store.getFullAccount(accountId);
    if (account == null) {
      throw MailValidationError('Account is no longer available');
    }
    switch (account.provider) {
      case 'gmail':
        final auth = await connector.oauth
            .ensureAuth(accountId, () => connector.configFor('gmail'));
        final refresher = connector.oauth.buildTokenRefresher(
          accountId,
          connector.configFor('gmail'),
          auth.tokens.accessToken,
          auth.tokens.refreshToken,
        );
        await GmailSyncWorker(
          accountId: accountId,
          provider: GmailProvider(auth.tokens.accessToken),
          store: store,
          attachmentsDir: attachmentsDir,
          tokenRefresher: refresher,
          tokenExpiresAt: auth.tokens.expiresAt,
          onMessage: onMessage,
          onError: (_) => onError(),
        ).run(manualOnly: true);
      case 'outlook':
        final auth = await connector.oauth
            .ensureAuth(accountId, () => connector.configFor('outlook'));
        final refresher = connector.oauth.buildTokenRefresher(
          accountId,
          connector.configFor('outlook'),
          auth.tokens.accessToken,
          auth.tokens.refreshToken,
        );
        await OutlookSyncWorker(
          accountId: accountId,
          provider: OutlookProvider(auth.tokens.accessToken, accountId),
          store: store,
          attachmentsDir: attachmentsDir,
          tokenRefresher: refresher,
          tokenExpiresAt: auth.tokens.expiresAt,
          onMessage: onMessage,
          onError: (_) => onError(),
        ).run(manualOnly: true);
      case 'imap':
        final config = await connector.loadImapConfigFresh(accountId);
        await ImapSyncWorker(
          accountId: accountId,
          provider: ImapProvider(config),
          store: store,
          attachmentsDir: attachmentsDir,
          onMessage: onMessage,
          onError: (_) => onError(),
        ).run(manualOnly: true);
      default:
        final config = await loadPop3Config(connector.creds, accountId);
        await Pop3SyncWorker(
          accountId: accountId,
          provider: Pop3Provider(config),
          store: store,
          attachmentsDir: attachmentsDir,
          onMessage: onMessage,
          onError: (_) => onError(),
        ).run(manualOnly: true);
    }
  }

  /// sync_account_once: one provider pass while holding the
  /// profile writer; never starts background polling.
  Future<int> syncAccountOnce(String accountId) =>
      syncAccountOnceWithUpdates(accountId, (_) {});

  Future<int> syncAccountOnceWithUpdates(
    String accountId,
    void Function(ManualSyncUpdate) update,
  ) async {
    update(const ManualPreparing());
    if (store.getFullAccount(accountId) == null) {
      throw MailValidationError('Account is no longer available');
    }
    if (!Directory(attachmentsDir).existsSync()) {
      Directory(attachmentsDir).createSync(recursive: true);
    }
    final engine = RuleEngine.fromRules(store.listRules());
    var processed = 0;
    var notifications = 0;
    var fetchingEmitted = false;
    var failed = false;
    void fetching() {
      if (!fetchingEmitted) {
        fetchingEmitted = true;
        update(const ManualFetching());
      }
    }

    try {
      await _dispatchPass(accountId, (stored) {
        if (stored.message.accountId != accountId) return;
        fetching();
        if (shouldSendNewMailNotification(store, stored)) notifications++;
        applyIngestRules(store, engine, stored.message,
            reconciliation: stored.reconciliation);
        processed++;
        if (processed == 1 || processed % 10 == 0) {
          update(ManualProcessed(processed));
        }
      }, () => failed = true);
    } catch (_) {
      failed = true;
    }
    if (failed) throw SyncException('Mailbox synchronization failed');
    store.markRestoredFirstSyncComplete(accountId);
    if (processed > 1 && processed % 10 != 0) {
      update(ManualProcessed(processed));
    }
    try {
      onSearchRefresh?.call();
    } catch (_) {
      // Search recovery remains queued after synchronization.
    }
    final unread = _unreadTotal();
    update(ManualNewMail(notifications));
    return unread;
  }
}
