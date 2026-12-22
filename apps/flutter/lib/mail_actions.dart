import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart'
    show SynchronousFuture, ValueListenable;
import 'package:flutter/widgets.dart';

import 'profile_accounts.dart';
import 'oauth_browser.dart';
import 'calendar_handoff.dart';
import 'desktop_background_mode.dart';
import 'background_maintenance.dart';
import 'rust_api.dart';
import 'sync_mode_preferences.dart';
export 'sync_mode_preferences.dart' show RealtimeMode, SyncModePreferenceStatus;

enum NotificationPermissionStatus {
  notDetermined,
  denied,
  authorized,
  provisional,
  ephemeral,
  unknown,
}

extension NotificationPermissionStatusX on NotificationPermissionStatus {
  bool get allowsDelivery =>
      this == NotificationPermissionStatus.authorized ||
      this == NotificationPermissionStatus.provisional ||
      this == NotificationPermissionStatus.ephemeral;
}

NotificationPermissionStatus _notificationPermissionStatus(String? raw) =>
    switch (raw) {
      'notDetermined' => NotificationPermissionStatus.notDetermined,
      'denied' => NotificationPermissionStatus.denied,
      'authorized' => NotificationPermissionStatus.authorized,
      'provisional' => NotificationPermissionStatus.provisional,
      'ephemeral' => NotificationPermissionStatus.ephemeral,
      _ => NotificationPermissionStatus.unknown,
    };

typedef UpdateMessageFlags = Future<MailFlagUpdate> Function({
  required String accountId,
  String? folderId,
  required String messageId,
  bool? isRead,
  bool? isStarred,
});

typedef MoveMessage = Future<MailLifecycleUpdate> Function({
  required String accountId,
  String? folderId,
  required String messageId,
  required String targetFolderId,
});

class _ProfileSyncRun {
  _ProfileSyncRun(
    this.owner,
    this.worker,
    this.interval,
    this.generation,
    this.epoch,
  );
  final WritableMailProfile owner;
  final MailSyncWorker worker;
  final int interval;
  final int generation;
  final int epoch;
  final done = Completer<void>();
  var running = false;
  var failed = false;
  var stopping = false;
  var imapIdle = false;
  int? notificationGeneration;
}

final profileMailActions = ProfileMailActions(
  modePreferences: SyncModePreferences(),
);

bool isProfileEditingAuthorized() => profileMailActions.authorized;
Future<bool> authorizeProfileEditing() => profileMailActions.authorize();

Future<MailFlagUpdate> updateProfileMessageFlags({
  required String accountId,
  String? folderId,
  required String messageId,
  bool? isRead,
  bool? isStarred,
}) => profileMailActions.updateFlags(
  accountId: accountId,
  folderId: folderId,
  messageId: messageId,
  isRead: isRead,
  isStarred: isStarred,
);

Future<MailArchiveUpdate> archiveOrRestoreProfileMessage({
  required String accountId,
  String? folderId,
  required String messageId,
}) => profileMailActions.archiveOrRestore(
  accountId: accountId,
  folderId: folderId,
  messageId: messageId,
);

Future<MailLifecycleUpdate> deleteProfileMessage({
  required String accountId,
  String? folderId,
  required String messageId,
}) => profileMailActions.delete(
  accountId: accountId,
  folderId: folderId,
  messageId: messageId,
);

Future<MailLifecycleUpdate> moveProfileMessage({
  required String accountId,
  String? folderId,
  required String messageId,
  required String targetFolderId,
}) => profileMailActions.move(
  accountId: accountId,
  folderId: folderId,
  messageId: messageId,
  targetFolderId: targetFolderId,
);

Future<MailLifecycleUpdate> restoreProfileMessage({
  required String accountId,
  String? folderId,
  required String messageId,
}) => profileMailActions.restore(
  accountId: accountId,
  folderId: folderId,
  messageId: messageId,
);

Stream<bool> _nativeNetworkAvailability() =>
    const EventChannel('com.vitta.pebble/network')
        .receiveBroadcastStream()
        .where((value) => value is bool)
        .cast<bool>();

Stream<String> _nativeProviderPushes() => Platform.isAndroid || Platform.isIOS
    ? const EventChannel('com.vitta.pebble/provider-push')
          .receiveBroadcastStream()
          .where((value) => value is String)
          .cast<String>()
    : const Stream<String>.empty();

/// How soon after one recovery another availability event may trigger one
/// again. Duplicate events for a single interface switch coalesce inside
/// this window; a real switch later on triggers a fresh recovery.
const networkRecoveryRepeatCooldown = Duration(seconds: 10);

/// Whether an availability event from the OS monitor should ask the sync
/// workers to run a pass now. Besides offline → online, an interface
/// switch such as Wi-Fi to Wi-Fi or a VPN/proxy tunnel coming up keeps the
/// path available and only emits `true` again; those repeats count as a
/// change once the cooldown since the last recovery has passed. The first
/// event after subscribing is the baseline and never triggers by itself.
bool shouldRecoverNetworkOnAvailability({
  required bool? previous,
  required bool available,
  required DateTime? lastRecovery,
  required DateTime now,
  Duration cooldown = networkRecoveryRepeatCooldown,
}) {
  if (!available) return false;
  if (previous == false) return true;
  if (previous != true) return false;
  if (lastRecovery == null) return true;
  return now.difference(lastRecovery) >= cooldown;
}

/// Owns one opaque Rust writer and the native file grant for this app session.
class ProfileMailActions extends ChangeNotifier with WidgetsBindingObserver {
  ProfileMailActions({
    this.loadDirectory = loadProfileDirectory,
    this.loadSyncAccounts = loadProfileSyncAccounts,
    this.openProfile = openWritableMailProfile,
    this.channel = profileChannel,
    this.notificationChannel = const MethodChannel(
      'com.vitta.pebble/mail-notifications',
    ),
    this.pushChannel = const MethodChannel('com.vitta.pebble/push'),
    this.networkAvailability = _nativeNetworkAvailability,
    this.providerPushes = _nativeProviderPushes,
    this.modePreferences,
    this.oauthBrowser = const OAuthBrowser(),
  });

  final Future<String> Function() loadDirectory;
  final LoadSyncAccounts loadSyncAccounts;
  final Future<WritableMailProfile> Function({required String profileDir})
  openProfile;
  final MethodChannel channel;
  final MethodChannel notificationChannel;
  final MethodChannel pushChannel;
  final Stream<bool> Function() networkAvailability;
  final Stream<String> Function() providerPushes;
  final SyncModePreferences? modePreferences;
  var _syncModePreferenceStatus = SyncModePreferenceStatus.ready;
  StreamSubscription<bool>? _networkSubscription;
  int? _networkEpoch;
  bool? _networkAvailable;
  DateTime? _lastNetworkRecoveryAt;
  var _networkRecoveryRunning = false;
  StreamSubscription<String>? _providerPushSubscription;
  int? _providerPushEpoch;
  final _providerPushInFlight = <(String, int, int)>{};
  final OAuthBrowser oauthBrowser;
  OAuthSignInTicket? _oauthSignInTicket;
  String? _oauthRequestId;
  var _oauthRequestSequence = 0;
  var _notificationsEnabled = false;
  bool? _notificationWanted;
  int _notificationChoiceEpoch = 0;
  var _notificationsFailed = false;
  var _notificationPermission = NotificationPermissionStatus.unknown;
  var _notificationGeneration = 0;
  var _notificationTestRunning = false;
  var _refreshingPushToken = false;
  var _refreshingPushTokenCleanup = false;
  var _pushSettingsGeneration = 0;
  WritableMailProfile? _profile;
  String? _directory;
  Future<bool>? _opening;
  bool _openingIsRestore = false;
  Timer? _timer;
  Timer? _autoBackupTimer;
  final MaintenanceScheduling _maintenanceScheduling =
      const MaintenanceScheduling();
  var _observingLifecycle = false;
  Future<void> _mobileLifecycleTail = Future.value();
  final _backgroundFlushes = <Future<bool> Function()>{};
  var _editingPaused = false;
  var _autoBackupGeneration = 0;
  final _backupStatus = ValueNotifier((
    enabled: false,
    running: false,
    failed: false,
  ));
  var _autoBackupEnabled = false;
  var _autoBackupRunning = false;
  var _autoBackupFailed = false;
  Timer? _foregroundTimer;
  RealtimeMode _realtimeMode = RealtimeMode.balanced;
  var _foregroundSyncEnabled = false;
  final _syncWorkers = <String, _ProfileSyncRun>{};
  Future<void> _syncControlTail = Future.value();
  var _retainedSyncWorkers = 0;
  var _foregroundSyncFailed = false;
  var _foregroundGeneration = 0;
  var _generation = 0;
  var _disposed = false;
  var _retrying = false;
  var _activeWrites = 0;
  int? _pendingCount;
  int? _failedCount;
  var _retryFailed = false;
  final _retired = <({WritableMailProfile profile, String? directory})>[];
  Future<void> _releasing = SynchronousFuture<void>(null);

  bool get authorized => !_disposed && _profile != null;
  bool get editingPaused => _editingPaused;
  bool get backgroundEditingSupported => Platform.isIOS || Platform.isAndroid;
  bool get supportsRememberedEditing => Platform.isIOS;

  Future<bool> rememberEditing(String directory) async {
    if (!supportsRememberedEditing || !authorized || _editingPaused ||
        directory != _directory || await loadDirectory() != directory) return false;
    return await channel.invokeMethod<bool>('rememberProfileEditing', {
      'profileDirectory': directory,
    }) ?? false;
  }

  Future<bool> forgetRememberedEditing(String directory) async {
    if (!supportsRememberedEditing || await loadDirectory() != directory) return false;
    return await channel.invokeMethod<bool>('forgetProfileEditing', {
      'profileDirectory': directory,
    }) ?? false;
  }


  /// Whether sync may only run while the app is in the foreground
  /// (`resumed`). True on mobile; on desktop the window normally sits
  /// on another Space or behind other apps, and sync must continue.
  bool get foregroundSyncRequiresResumed =>
      Platform.isIOS || Platform.isAndroid;

  void addBackgroundFlush(Future<bool> Function() flush) =>
      _backgroundFlushes.add(flush);
  void removeBackgroundFlush(Future<bool> Function() flush) =>
      _backgroundFlushes.remove(flush);
  int get authorizationGeneration => _generation;
  int? get pendingCount => _pendingCount;
  int? get failedCount => _failedCount;
  bool get retryFailed => _retryFailed;
  ValueListenable<({bool enabled, bool running, bool failed})>
  get backupStatus => _backupStatus;
  bool get autoBackupEnabled => _autoBackupEnabled;
  bool get autoBackupRunning => _autoBackupRunning;
  bool get autoBackupFailed => _autoBackupFailed;
  bool get foregroundSyncEnabled => _foregroundSyncEnabled;
  RealtimeMode get realtimeMode => _realtimeMode;
  SyncModePreferenceStatus get syncModePreferenceStatus =>
      _syncModePreferenceStatus;
  bool get syncModePreferenceBusy =>
      _syncModePreferenceStatus == SyncModePreferenceStatus.loading ||
      _syncModePreferenceStatus == SyncModePreferenceStatus.saving;
  bool get canEnableForegroundSync =>
      _realtimeMode != RealtimeMode.manual &&
      _syncModePreferenceStatus != SyncModePreferenceStatus.loadError &&
      _syncModePreferenceStatus != SyncModePreferenceStatus.loading;
  bool get foregroundSyncRunning =>
      _syncWorkers.values.any((run) => run.running);
  bool get foregroundSyncFailed =>
      _foregroundSyncFailed || _syncWorkers.values.any((run) => run.failed);
  int get imapIdleAccountCount =>
      _syncWorkers.values.where((run) => run.imapIdle && !run.stopping).length;
  bool get notificationsSupported =>
      Platform.isMacOS || Platform.isIOS || Platform.isAndroid;
  bool get pushRegistrationSupported => Platform.isIOS || Platform.isAndroid;
  bool get pushTokenRefreshSupported => Platform.isAndroid;
  String? get providerPushPlatform => Platform.isIOS
      ? 'ios'
      : Platform.isAndroid
      ? 'android'
      : null;
  String? get pushTokenCleanupPlatform => Platform.isIOS
      ? 'ios'
      : Platform.isAndroid
      ? 'android'
      : null;
  bool get notificationsEnabled => _notificationsEnabled; // active local delivery, not a saved preference
  bool get notificationPreferenceEnabled => _notificationWanted ?? notificationsEnabled;
  bool get notificationsFailed => _notificationsFailed;
  NotificationPermissionStatus get notificationPermission =>
      _notificationPermission;
  bool get _native => Platform.isMacOS || Platform.isIOS || Platform.isAndroid;

  Future<bool> setNotificationsEnabled(bool enabled) => _setNotificationsEnabled(enabled, userInitiated: true);

  Future<bool> _setNotificationsEnabled(bool enabled, {required bool userInitiated}) async {
    if (_disposed || (enabled && (!authorized || !notificationsSupported))) {
      throw StateError('Mail notifications are unavailable');
    }
    final generation = _generation;
    final request = ++_notificationGeneration;
    if (userInitiated) { _notificationChoiceEpoch++; _notificationWanted=enabled; }
    _notificationsEnabled = false;
    _notificationsFailed = false;
    _notificationPermission = NotificationPermissionStatus.unknown;
    notifyListeners();
    try {
      if (enabled && await loadDirectory() != _directory) {
        close();
        return false;
      }
      if (_disposed ||
          generation != _generation ||
          request != _notificationGeneration) {
        return false;
      }
      final intentDirectory = _directory;
      if (userInitiated && intentDirectory != null && modePreferences != null) {
        try { await modePreferences!.saveNotificationsEnabled(intentDirectory, enabled); } catch (_) { /* Permission and preference are independent. */ }
        if (_disposed || generation != _generation || request != _notificationGeneration) return false;
      }
      final method = !userInitiated && Platform.isIOS ? 'restoreEnabled' : 'setEnabled';
      final allowed =
          await notificationChannel.invokeMethod<bool>(method, enabled) ??
          false;
      if (_disposed ||
          generation != _generation ||
          request != _notificationGeneration) {
        return false;
      }
      _notificationsEnabled = enabled && allowed;
      _notificationsFailed = enabled && !allowed;
      _syncUnattendedMaintenanceSchedule();
      if (!enabled && Platform.isMacOS) {
        unawaited(desktopBackgroundMode.setTrayAttention(false));
      }
      if (_notificationsEnabled) {
        _updateLifecycleObservation();
      } else if (!_foregroundSyncEnabled && !_autoBackupEnabled) {
        _updateLifecycleObservation();
      }
    } catch (_) {
      if (!_disposed &&
          generation == _generation &&
          request == _notificationGeneration) {
        _notificationsFailed = enabled;
      }
    }
    if (!_disposed &&
        generation == _generation &&
        request == _notificationGeneration) {
      notifyListeners();
    }
    if (enabled &&
        !_disposed &&
        generation == _generation &&
        request == _notificationGeneration) {
      await refreshNotificationStatus();
    }
    return _notificationsEnabled;
  }

  Future<NotificationPermissionStatus> refreshNotificationStatus() async {
    if (_disposed || !notificationsSupported) {
      return NotificationPermissionStatus.unknown;
    }
    final generation = _generation;
    final request = _notificationGeneration;
    final wasEnabled = _notificationsEnabled;
    try {
      final raw = await notificationChannel.invokeMethod<String>('getStatus');
      final status = _notificationPermissionStatus(raw);
      if (_disposed ||
          generation != _generation ||
          request != _notificationGeneration) {
        return status;
      }
      _notificationPermission = status;
      if (wasEnabled && !status.allowsDelivery) {
        _notificationsEnabled = false;
        _notificationsFailed = true;
        _notificationGeneration++;
        unawaited(
          notificationChannel
              .invokeMethod<void>('setEnabled', false)
              .catchError((Object _) {}),
        );
        if (!_foregroundSyncEnabled) {
          _updateLifecycleObservation();
        }
      }
      notifyListeners();
      return status;
    } catch (_) {
      return NotificationPermissionStatus.unknown;
    }
  }

  Future<NotificationPermissionStatus> getMobilePushPermission() async {
    if (!notificationsSupported) return NotificationPermissionStatus.unknown;
    try {
      final raw = await notificationChannel.invokeMethod<String>('getStatus');
      return _notificationPermissionStatus(raw);
    } catch (_) {
      return NotificationPermissionStatus.unknown;
    }
  }

  Future<NotificationPermissionStatus> requestMobilePushPermission() async {
    if (!notificationsSupported) return NotificationPermissionStatus.unknown;
    try {
      final raw = await notificationChannel.invokeMethod<String>(
        'requestPermission',
      );
      return _notificationPermissionStatus(raw);
    } catch (_) {
      return NotificationPermissionStatus.unknown;
    }
  }

  Future<bool> showTestNotification({required bool chinese}) async {
    if (_disposed ||
        !authorized ||
        !notificationsSupported ||
        !_notificationsEnabled ||
        _notificationTestRunning) {
      return false;
    }
    final generation = _generation;
    final request = _notificationGeneration;
    final directory = _directory;
    final profile = _profile;
    bool current() =>
        !_disposed &&
        authorized &&
        _notificationsEnabled &&
        generation == _generation &&
        request == _notificationGeneration &&
        directory == _directory &&
        identical(profile, _profile);
    _notificationTestRunning = true;
    try {
      final actualDirectory = await loadDirectory();
      if (!current()) return false;
      if (actualDirectory != directory) {
        close();
        return false;
      }
      final permission = await refreshNotificationStatus();
      if (!current() || !permission.allowsDelivery) return false;
      final submitted = await notificationChannel.invokeMethod<bool>(
        'showTest',
        {'chinese': chinese},
      );
      return current() && submitted == true;
    } catch (_) {
      return false;
    } finally {
      _notificationTestRunning = false;
    }
  }

  Future<void> _notifyNewMail(int count, int request) async {
    if (!_notificationsEnabled ||
        _disposed ||
        request != _notificationGeneration ||
        count <= 0) {
      return;
    }
    try {
      final directory = await loadDirectory();
      if (!_notificationsEnabled ||
          _disposed ||
          request != _notificationGeneration) {
        return;
      }
      if (directory != _directory) {
        close();
        return;
      }
      final delivered = await notificationChannel.invokeMethod<bool>(
        'showNewMail',
        {
          'count': count,
          'chinese':
              WidgetsBinding.instance.platformDispatcher.locale.languageCode ==
              'zh',
        },
      );
      if (!_disposed &&
          request == _notificationGeneration &&
          delivered == true &&
          Platform.isMacOS) {
        unawaited(desktopBackgroundMode.setTrayAttention(true));
      }
      if (!_disposed &&
          request == _notificationGeneration &&
          delivered != true) {
        _notificationsFailed = true;
        notifyListeners();
      }
    } catch (_) {
      if (!_disposed && request == _notificationGeneration) {
        _notificationsFailed = true;
        notifyListeners();
      }
    }
  }

  void setForegroundSyncEnabled(bool enabled) {
    if (_disposed || (enabled && !authorized)) {
      throw StateError('Profile editing has not been authorized');
    }
    if (enabled && !canEnableForegroundSync) {
      throw StateError('Choose or reload an automatic sync mode first');
    }
    if (_foregroundSyncEnabled == enabled) return;
    _foregroundSyncEnabled = enabled;
    _foregroundSyncFailed = false;
    _foregroundGeneration++;
    _foregroundTimer?.cancel();
    _foregroundTimer = null;
    _updateLifecycleObservation();
    _scheduleForegroundSync();
    notifyListeners();
  }

  Future<void> setRealtimeMode(RealtimeMode mode) async {
    if (_disposed || (mode != RealtimeMode.manual && !authorized)) {
      throw StateError('Profile editing has not been authorized');
    }
    if (syncModePreferenceBusy) {
      throw StateError('Wait for the saved sync mode');
    }
    if (_realtimeMode == mode &&
        _syncModePreferenceStatus != SyncModePreferenceStatus.saveError &&
        _syncModePreferenceStatus != SyncModePreferenceStatus.loadError) {
      return;
    }
    final preferences = modePreferences;
    if (preferences == null) {
      _applyRealtimeMode(mode);
      return;
    }
    final directory = _directory;
    if (directory == null || !authorized) {
      throw StateError('Profile editing has not been authorized');
    }
    final generation = _generation;
    bool current() =>
        authorized && generation == _generation && _directory == directory;
    _syncModePreferenceStatus = SyncModePreferenceStatus.saving;
    notifyListeners();
    try {
      await _accountSettings(directory, current, (_) async {
        if (!current()) throw StateError('The profile changed');
        _applyRealtimeMode(mode);
        await preferences.save(directory, mode, isCurrent: current);
      });
      if (current()) {
        _syncModePreferenceStatus = SyncModePreferenceStatus.saved;
        notifyListeners();
      }
    } catch (_) {
      if (current()) {
        _syncModePreferenceStatus = SyncModePreferenceStatus.saveError;
        notifyListeners();
      }
      throw StateError(
        'The selected sync mode is temporary. Save it again to keep it.',
      );
    }
  }

  Future<bool> importRealtimeMode(RealtimeMode mode) async {
    final preferences = modePreferences;
    final directory = _directory;
    if (_disposed || !authorized || preferences == null || directory == null) {
      throw StateError('Profile editing has not been authorized');
    }
    if (syncModePreferenceBusy) {
      throw StateError('Wait for the saved sync mode');
    }
    final previousStatus = _syncModePreferenceStatus;
    final generation = _generation;
    bool current() =>
        authorized && generation == _generation && _directory == directory;
    _syncModePreferenceStatus = SyncModePreferenceStatus.saving;
    notifyListeners();
    try {
      final imported = await _accountSettings(directory, current, (_) async {
        return preferences.importIfAbsent(directory, mode, isCurrent: current);
      });
      if (current()) {
        if (imported) _applyRealtimeMode(mode, enableForegroundSync: false);
        _syncModePreferenceStatus = imported
            ? SyncModePreferenceStatus.saved
            : previousStatus;
        notifyListeners();
      }
      return imported;
    } catch (_) {
      if (current()) {
        _syncModePreferenceStatus = previousStatus;
        notifyListeners();
      }
      throw StateError('The sync mode could not be imported.');
    }
  }

  Future<void> retrySyncModePreference() async {
    if (_syncModePreferenceStatus == SyncModePreferenceStatus.saveError) {
      await setRealtimeMode(_realtimeMode);
      return;
    }
    final preferences = modePreferences;
    final directory = _directory;
    if (preferences == null ||
        directory == null ||
        !authorized ||
        _syncModePreferenceStatus != SyncModePreferenceStatus.loadError) {
      return;
    }
    final generation = _generation;
    bool current() =>
        authorized && generation == _generation && _directory == directory;
    _syncModePreferenceStatus = SyncModePreferenceStatus.loading;
    notifyListeners();
    try {
      final mode = await _accountSettings(
        directory,
        current,
        (_) => preferences.load(directory),
      );
      if (current()) {
        _realtimeMode = mode;
        _syncModePreferenceStatus = SyncModePreferenceStatus.ready;
        notifyListeners();
      }
    } catch (_) {
      if (current()) {
        _syncModePreferenceStatus = SyncModePreferenceStatus.loadError;
        notifyListeners();
      }
    }
  }

  void _applyRealtimeMode(
    RealtimeMode mode, {
    bool enableForegroundSync = true,
  }) {
    if (_realtimeMode == mode) return;
    _realtimeMode = mode;
    _foregroundGeneration++;
    _foregroundTimer?.cancel();
    _foregroundTimer = null;
    if (mode == RealtimeMode.manual) {
      _foregroundSyncEnabled = false;
    } else if (enableForegroundSync && authorized) {
      _foregroundSyncEnabled = true;
    }
    _updateLifecycleObservation();
    _scheduleForegroundSync();
    notifyListeners();
  }

  void _updateLifecycleObservation() {
    final observe =
        !_disposed &&
        (_foregroundSyncEnabled ||
            _notificationsEnabled ||
            _autoBackupEnabled ||
            (authorized && backgroundEditingSupported));
    if (observe == _observingLifecycle) return;
    _observingLifecycle = observe;
    if (observe) {
      WidgetsBinding.instance.addObserver(this);
    } else {
      WidgetsBinding.instance.removeObserver(this);
    }
  }

  void _notifyBackupStatus() {
    if (!_disposed) {
      _backupStatus.value = (
        enabled: _autoBackupEnabled,
        running: _autoBackupRunning,
        failed: _autoBackupFailed,
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foregroundGeneration++;
    _autoBackupGeneration++;
    final mobileResume =
        backgroundEditingSupported && state == AppLifecycleState.resumed;
    if (mobileResume) {
      _foregroundTimer?.cancel();
      _foregroundTimer = null;
      final generation = _generation;
      final foregroundGeneration = _foregroundGeneration;
      _mobileLifecycleTail = _mobileLifecycleTail.then(
        (_) => _recoverMobileForeground(generation, foregroundGeneration),
      );
    } else {
      _scheduleForegroundSync();
      if (backgroundEditingSupported &&
          (state == AppLifecycleState.paused ||
              state == AppLifecycleState.detached ||
              (Platform.isIOS && state == AppLifecycleState.inactive))) {
        final generation = _generation;
        _mobileLifecycleTail = _mobileLifecycleTail.then(
          (_) => _suspendMobileEditing(generation),
        );
      }
    }
    _scheduleAutoBackup();
    if (state == AppLifecycleState.resumed) {
      final generation = _generation;
      final foregroundGeneration = _foregroundGeneration;
      unawaited(_recoverWindowFocus(generation, foregroundGeneration));
      unawaited(_refreshMobilePushState());
      if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
        unawaited(desktopBackgroundMode.setTrayAttention(false));
      }
      if (_notificationsEnabled) unawaited(refreshNotificationStatus());
      // 回到前台时按已存未读数刷新角标。
      unawaited(refreshBadge());
    }
  }

  Future<void> _suspendMobileEditing(int generation) async {
    final profile = _profile;
    bool current() =>
        !_disposed &&
        profile != null &&
        identical(profile, _profile) &&
        generation == _generation &&
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed;
    if (!current()) return;
    _activeWrites++;
    var released = false;
    try {
      final grace = Stopwatch()..start();
      for (final flush in _backgroundFlushes.toList()) {
        if (!current()) return;
        // A failed autosave remains in the editor. It must not short-circuit
        // releasing the profile when iOS is about to freeze this process.
        try {
          if (!Platform.isIOS) {await flush(); continue;}
          final remaining = const Duration(seconds: 2) - grace.elapsed;
          if (remaining <= Duration.zero) break;
          await flush().timeout(remaining);
        } catch (_) {}
      }
      if (!current()) return;
      _editingPaused = true;
      notifyListeners();
      await profile!.suspendProfileEditing();
      released = true;
    } catch (_) {
      // Do not report a completed handoff if protected file work failed to pause.
    } finally {
      if (Platform.isIOS && released) {
        try {
          await channel.invokeMethod<void>('finishProfileEditingHandoff');
        } catch (_) {}
      }
      _activeWrites--;
      _drainRetired();
    }
  }

  Future<void> _recoverMobileForeground(
    int generation,
    int foregroundGeneration,
  ) async {
    final directory = _directory;
    bool current() =>
        !_disposed &&
        authorized &&
        generation == _generation &&
        foregroundGeneration == _foregroundGeneration &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (directory == null || !current()) return;
    final profile = _profile!;
    _activeWrites++;
    var resumed = false;
    try {
      if (await loadDirectory() != directory) {
        close();
        return;
      }
      if (!current()) return;
      await profile.resumeProfileEditing();
      resumed = true;
      if (!current()) return;
      _editingPaused = false;
      // Lease transitions must never wait behind OAuth/IMAP or relay network
      // recovery. An old completion is scoped to the captured foreground epoch.
      unawaited(_recoverMobileServices(directory, current));
    } catch (_) {
      if (current()) {
        if (!resumed) _editingPaused = true;
        _foregroundSyncFailed = true;
      }
    } finally {
      _activeWrites--;
      _drainRetired();
      if (current()) {
        _scheduleForegroundSync();
        _scheduleAutoBackup();
        notifyListeners();
      }
    }
  }

  Future<void> _recoverMobileServices(String directory, bool Function() current) async {
    try {
      await _withCurrentAuthorizedProfile(directory, (profile) async {
        if (!current()) return;
        final unread = await profile.recoverMobileForeground();
        if (current()) await _badge(unread);
      });
    } catch (_) {
      if (current()) {_foregroundSyncFailed = true; notifyListeners();}
    }
  }

  Future<void> _recoverWindowFocus(int generation, int epoch) async {
    if (_networkRecoveryRunning) return;
    _networkRecoveryRunning = true;
    try {
      final directory = _directory;
      bool current() =>
          _canRunSync &&
          generation == _generation &&
          epoch == _foregroundGeneration;
      if (directory == null || !current()) return;
      await _withCurrentAuthorizedProfile(directory, (profile) async {
        if (!current()) return;
        _queueSyncReconciliation();
        await _syncControlTail;
        for (final run in _syncWorkers.values.toList()) {
          if (!current()) return;
          if (run.stopping || !identical(run.owner, profile)) continue;
          try {
            await profile.windowFocus(worker: run.worker);
          } catch (_) {
            if (current()) {
              run.failed = true;
              notifyListeners();
            }
          }
        }
      });
    } catch (_) {
      if (!_disposed &&
          generation == _generation &&
          epoch == _foregroundGeneration) {
        _foregroundSyncFailed = true;
        notifyListeners();
      }
    } finally {
      _networkRecoveryRunning = false;
    }
  }

  int get _syncInterval => switch (_realtimeMode) {
    RealtimeMode.realtime => 15,
    RealtimeMode.balanced => 60,
    RealtimeMode.battery => 300,
    RealtimeMode.manual => 0,
  };

  bool get _canRunSync =>
      !_disposed &&
      authorized &&
      !_editingPaused &&
      _foregroundSyncEnabled &&
      _syncInterval > 0 &&
      _lifecycleAllowsSync;

  /// Whether the app lifecycle currently permits sync work. Mobile only
  /// syncs in the foreground (`resumed`); on desktop the window normally
  /// sits on another Space or behind other apps, where the state is
  /// `inactive`/`hidden` -- a desktop mail client must keep syncing
  /// there, so only `detached` blocks it.
  bool get _lifecycleAllowsSync {
    final state = WidgetsBinding.instance.lifecycleState;
    if (foregroundSyncRequiresResumed) {
      return state == AppLifecycleState.resumed;
    }
    return state != AppLifecycleState.detached;
  }

  void _requestWorkerStop(_ProfileSyncRun run) {
    if (run.stopping) return;
    run.stopping = true;
    run.worker.requestStop();
  }

  void _scheduleForegroundSync() {
    _foregroundTimer?.cancel();
    _foregroundTimer = null;
    _updateNetworkObservation();
    _updateProviderPushObservation();
    for (final run in _syncWorkers.values.toList()) {
      if (!_canRunSync ||
          run.epoch != _foregroundGeneration ||
          run.interval != _syncInterval) {
        _requestWorkerStop(run);
      }
    }
    _queueSyncReconciliation();
    if (_canRunSync) {
      // Discover added/removed accounts; provider passes are scheduled inside Rust.
      _foregroundTimer = Timer.periodic(
        const Duration(minutes: 1),
        (_) => _queueSyncReconciliation(),
      );
    }
  }

  void _updateProviderPushObservation() {
    if (!_canRunSync) {
      final subscription = _providerPushSubscription;
      _providerPushSubscription = null;
      _providerPushEpoch = null;
      if (subscription != null) unawaited(subscription.cancel());
      return;
    }
    if (_providerPushSubscription != null &&
        _providerPushEpoch == _foregroundGeneration) {
      return;
    }
    final previous = _providerPushSubscription;
    if (previous != null) unawaited(previous.cancel());
    final generation = _generation;
    final epoch = _foregroundGeneration;
    _providerPushEpoch = epoch;
    _providerPushSubscription = providerPushes().listen(
      (accountId) =>
          unawaited(_recoverProviderPush(accountId, generation, epoch)),
      onError: (Object _) {
        // Retained workers keep polling if native push hints are unavailable.
      },
    );
  }

  Future<void> _recoverProviderPush(
    String accountId,
    int generation,
    int epoch,
  ) async {
    final directory = _directory;
    final platform = providerPushPlatform;
    final pushGeneration = _pushSettingsGeneration;
    bool current() =>
        _canRunSync &&
        generation == _generation &&
        epoch == _foregroundGeneration &&
        pushGeneration == _pushSettingsGeneration;
    if (directory == null ||
        platform == null ||
        !current() ||
        !_syncWorkers.containsKey(accountId)) {
      return;
    }
    final key = (accountId, generation, epoch);
    if (!_providerPushInFlight.add(key)) return;
    try {
      await _withCurrentAuthorizedProfile(directory, (profile) async {
        if (!current()) return;
        final settings = await profile.pushSettings();
        if (!current() ||
            !settings.enabled ||
            !settings.registered ||
            !settings.hasPushToken ||
            settings.platform != platform) {
          return;
        }
        _queueSyncReconciliation();
        await _syncControlTail;
        if (!current()) return;
        final run = _syncWorkers[accountId];
        if (run == null || run.stopping || !identical(run.owner, profile)) {
          return;
        }
        await profile.providerPush(worker: run.worker);
      });
    } catch (_) {
      if (current()) {
        _syncWorkers[accountId]?.failed = true;
        _foregroundSyncFailed = true;
        notifyListeners();
      }
    } finally {
      _providerPushInFlight.remove(key);
    }
  }

  void _updateNetworkObservation() {
    if (!_canRunSync) {
      final subscription = _networkSubscription;
      _networkSubscription = null;
      _networkAvailable = null;
      _networkEpoch = null;
      if (subscription != null) unawaited(subscription.cancel());
      return;
    }
    if (_networkSubscription != null &&
        _networkEpoch == _foregroundGeneration) {
      return;
    }
    final previous = _networkSubscription;
    if (previous != null) unawaited(previous.cancel());
    _networkAvailable = null;
    final generation = _generation;
    final epoch = _foregroundGeneration;
    _networkEpoch = epoch;
    _networkSubscription = networkAvailability().listen(
      (available) {
        if (!_canRunSync ||
            generation != _generation ||
            epoch != _foregroundGeneration) {
          return;
        }
        final now = DateTime.now();
        final recover = shouldRecoverNetworkOnAvailability(
          previous: _networkAvailable,
          available: available,
          lastRecovery: _lastNetworkRecoveryAt,
          now: now,
        );
        _networkAvailable = available;
        if (recover) {
          _lastNetworkRecoveryAt = now;
          unawaited(_recoverNetworkSync(generation, epoch));
        }
      },
      onError: (Object _) {
        // Provider polling remains available when the OS monitor is unsupported.
      },
    );
  }

  Future<void> _recoverNetworkSync(int generation, int epoch) async {
    if (_networkRecoveryRunning) return;
    _networkRecoveryRunning = true;
    try {
      final directory = _directory;
      bool current() =>
          _canRunSync &&
          generation == _generation &&
          epoch == _foregroundGeneration;
      if (directory == null || !current()) return;
      await _withCurrentAuthorizedProfile(directory, (profile) async {
        if (!current()) return;
        _queueSyncReconciliation();
        await _syncControlTail;
        for (final run in _syncWorkers.values.toList()) {
          if (!current()) return;
          if (run.stopping || !identical(run.owner, profile)) continue;
          try {
            await profile.networkOnline(worker: run.worker);
          } catch (_) {
            if (current()) {
              run.failed = true;
              notifyListeners();
            }
          }
        }
      });
    } catch (_) {
      if (!_disposed &&
          generation == _generation &&
          epoch == _foregroundGeneration) {
        _foregroundSyncFailed = true;
        notifyListeners();
      }
    } finally {
      _networkRecoveryRunning = false;
    }
  }

  void _queueSyncReconciliation() {
    final generation = _generation;
    final epoch = _foregroundGeneration;
    _syncControlTail = _syncControlTail
        .then((_) => _reconcileSyncWorkers(generation, epoch))
        .catchError((Object _) {
          if (!_disposed &&
              generation == _generation &&
              epoch == _foregroundGeneration) {
            _foregroundSyncFailed = true;
            notifyListeners();
          }
        });
  }

  Future<void> _reconcileSyncWorkers(int generation, int epoch) async {
    if (generation != _generation || epoch != _foregroundGeneration) return;
    final directory = _directory;
    final owner = _profile;
    bool current() =>
        generation == _generation &&
        epoch == _foregroundGeneration &&
        identical(owner, _profile) &&
        _canRunSync;
    var accounts = <AccountSummary>[];
    if (directory != null && current()) {
      final source = await loadSyncAccounts();
      if (!current()) return;
      if (source.directory != directory) {
        close();
        return;
      }
      accounts = source.accounts.where((a) => !a.needsReconnectAfterRestore).toList();
    }
    final ids = accounts.map((account) => account.id).toSet();
    final stopping = _syncWorkers.entries
        .where(
          (entry) =>
              !current() ||
              !ids.contains(entry.key) ||
              entry.value.stopping ||
              entry.value.interval != _syncInterval ||
              entry.value.epoch != epoch,
        )
        .toList();
    for (final entry in stopping) {
      _requestWorkerStop(entry.value);
    }
    for (final entry in stopping) {
      await entry.value.done.future;
    }
    if (directory == null || owner == null || !current()) return;
    _foregroundSyncFailed = false;
    for (final account in accounts) {
      if (!current()) return;
      if (_syncWorkers.containsKey(account.id)) continue;
      try {
        await _startSyncWorker(
          owner,
          directory,
          account.id,
          generation,
          epoch,
          current,
        );
      } catch (_) {
        if (current()) _foregroundSyncFailed = true;
      }
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> _startSyncWorker(
    WritableMailProfile owner,
    String directory,
    String accountId,
    int generation,
    int epoch,
    bool Function() current,
  ) async {
    _retainedSyncWorkers++;
    MailSyncWorker? worker;
    var handedOff = false;
    try {
      final actualDirectory = await loadDirectory();
      if (!current()) return;
      if (actualDirectory != directory) {
        close();
        return;
      }
      final interval = _syncInterval;
      worker = await owner.startSync(
        accountId: accountId,
        pollIntervalSecs: interval,
      );
      if (!current()) {
        worker.requestStop();
        await owner.stopSync(worker: worker);
        return;
      }
      final run = _ProfileSyncRun(owner, worker, interval, generation, epoch);
      _syncWorkers[accountId] = run;
      handedOff = true;
      unawaited(_listenToSyncWorker(accountId, run));
    } finally {
      if (!handedOff) {
        worker?.dispose();
        _retainedSyncWorkers--;
        _drainRetired();
      }
    }
  }

  Future<void> _listenToSyncWorker(
    String accountId,
    _ProfileSyncRun run,
  ) async {
    bool current() =>
        !_disposed &&
        run.generation == _generation &&
        run.epoch == _foregroundGeneration &&
        _canRunSync &&
        !run.stopping;
    try {
      await for (final event in run.owner.runSync(worker: run.worker)) {
        if (!current()) {
          _requestWorkerStop(run);
          continue;
        }
        switch (event.phase) {
          case MailSyncPhase.preparing:
            run.running = true;
            run.notificationGeneration = _notificationsEnabled
                ? _notificationGeneration
                : null;
          case MailSyncPhase.fetching:
          case MailSyncPhase.processing:
            run.running = true;
          case MailSyncPhase.completed:
            run.running = false;
            run.failed = false;
            final unread = event.unreadCount;
            if (unread != null) unawaited(_badge(unread));
            final notificationGeneration = run.notificationGeneration;
            if (notificationGeneration != null) {
              unawaited(
                _notifyNewMail(event.newMailCount ?? 0, notificationGeneration),
              );
            }
            if ((Platform.isWindows || Platform.isLinux) &&
                (event.newMailCount ?? 0) > 0) {
              unawaited(desktopBackgroundMode.setTrayAttention(true));
            }
            unawaited(retry());
          case MailSyncPhase.failed:
            run.running = false;
            run.failed = true;
          case MailSyncPhase.waiting:
            run.running = false;
          case MailSyncPhase.stopped:
            run.running = false;
            _foregroundSyncFailed = true;
          case MailSyncPhase.imapIdle:
            run.imapIdle = true;
          case MailSyncPhase.imapPolling:
            run.imapIdle = false;
        }
        notifyListeners();
      }
      if (current()) _foregroundSyncFailed = true;
    } catch (_) {
      if (current()) _foregroundSyncFailed = true;
    } finally {
      try {
        _requestWorkerStop(run);
        await run.owner.stopSync(worker: run.worker);
      } catch (_) {
        if (current()) _foregroundSyncFailed = true;
      }
      if (identical(_syncWorkers[accountId], run)) {
        _syncWorkers.remove(accountId);
      }
      run.worker.dispose();
      _retainedSyncWorkers--;
      run.done.complete();
      _drainRetired();
      if (!_disposed) notifyListeners();
    }
  }

  Future<bool> authorize({
    String? expectedDirectory,
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) {
    if (_disposed) return Future.value(false);
    if (authorized) {
      if (expectedDirectory != null && expectedDirectory != _directory) {
        return Future.error(
          StateError('The profile changed; reopen the account list'),
        );
      }
      if (_editingPaused && backgroundEditingSupported) {
        final generation = _generation;
        final epoch = _foregroundGeneration;
        _mobileLifecycleTail = _mobileLifecycleTail.then(
          (_) => _recoverMobileForeground(generation, epoch),
        );
        return _mobileLifecycleTail.then(
          (_) => generation == _generation && authorized && !_editingPaused,
        );
      }
      return Future.value(true);
    }
    if (_retired.isNotEmpty) {
      return Future.error(
        StateError('Wait for the previous mail change to finish'),
      );
    }
    final previous = _opening;
    if (previous != null && _openingIsRestore && !restoreOnly) {
      return previous.then((opened) => opened
          ? authorize(expectedDirectory: expectedDirectory)
          : authorize(expectedDirectory: expectedDirectory, autoStartSync: autoStartSync));
    }
    if (previous == null) {
      _openingIsRestore = restoreOnly;
      _opening = _open(
        ++_generation,
        expectedDirectory,
        restoreOnly: restoreOnly,
        autoStartSync: autoStartSync,
      ).whenComplete(() { _opening = null; _openingIsRestore = false; });
    }
    final opening = _opening!;
    if (expectedDirectory == null) return opening;
    return opening.then((opened) {
      if (opened && expectedDirectory != _directory) {
        throw StateError('The profile changed; reopen the account list');
      }
      return opened;
    });
  }

  Future<bool> _open(
    int generation,
    String? expectedDirectory, {
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) async {
    await _releasing;
    final directory = await loadDirectory();
    if (_disposed || generation != _generation) return false;
    if (expectedDirectory != null && expectedDirectory != directory) {
      throw StateError('The profile changed; reopen the account list');
    }
    if (autoStartSync && notificationsSupported) {
      await _readNotificationChoice(generation, directory);
      if (_disposed || generation != _generation) return false;
    }
    var granted = false;
    WritableMailProfile? profile;
    try {
      if (_native) {
        if (Platform.isMacOS || supportsRememberedEditing) {
          try {
            granted =
                await channel.invokeMethod<bool>('restoreProfileEditing', {
                  'profileDirectory': directory,
                }) ??
                false;
          } catch (_) {
            granted = false;
          }
        }
        if (!granted && !restoreOnly) {
          granted =
              await channel.invokeMethod<bool>('authorizeProfileEditing', {
                'profileDirectory': directory,
              }) ??
              false;
        }
        if (!granted) return false;
      }
      if (_disposed || generation != _generation) {
        if (granted) await _release(directory);
        return false;
      }
      final preferences = modePreferences;
      if (preferences != null && !_disposed && generation == _generation) {
        _syncModePreferenceStatus = SyncModePreferenceStatus.loading;
        notifyListeners();
        try {
          final mode = await preferences.load(directory);
          if (!_disposed && generation == _generation) {
            _realtimeMode = mode;
            _syncModePreferenceStatus = SyncModePreferenceStatus.ready;
          }
        } catch (_) {
          if (!_disposed && generation == _generation) {
            _syncModePreferenceStatus = SyncModePreferenceStatus.loadError;
          }
        }
        if (await loadDirectory() != directory) {
          throw StateError('The profile changed; authorize editing again');
        }
      }
      // Preferences may await the OS. Don't take the shared writer lease
      // until then, and never start editing during iOS scene resignation.
      if (_disposed || generation != _generation ||
          (Platform.isIOS && WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed)) {
        if (granted) await _release(directory);
        return false;
      }
      profile = await openProfile(profileDir: directory);
      if (_disposed || generation != _generation) {
        profile.dispose();
        if (granted) await _release(directory);
        return false;
      }
      _directory = directory;
      _profile = profile;
      _updateLifecycleObservation();
      if (autoStartSync && _realtimeMode != RealtimeMode.manual) {
        _foregroundSyncEnabled = true;
        _foregroundSyncFailed = false;
        _foregroundGeneration++;
        _updateLifecycleObservation();
        _scheduleForegroundSync();
      }
      if (notificationsSupported) unawaited(_restoreNotificationsPreference(generation, directory, autoStartSync));
      if (autoStartSync) {
        // 角标不等同步完成：先按资料库里已存的未读数刷新一次。
        unawaited(refreshBadge());
      }
      final state = WidgetsBinding.instance.lifecycleState;
      if (backgroundEditingSupported &&
          (state == AppLifecycleState.paused ||
              state == AppLifecycleState.hidden ||
              state == AppLifecycleState.detached ||
              (Platform.isIOS && state == AppLifecycleState.inactive))) {
        _mobileLifecycleTail = _mobileLifecycleTail.then(
          (_) => _suspendMobileEditing(generation),
        );
      }
      notifyListeners();
      _timer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (_editingPaused &&
            backgroundEditingSupported &&
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed) {
          final epoch = _foregroundGeneration;
          _mobileLifecycleTail = _mobileLifecycleTail.then(
            (_) => _recoverMobileForeground(generation, epoch),
          );
          return;
        }
        unawaited(retry());
        unawaited(_refreshMobilePushState());
      });
      unawaited(retry());
      unawaited(_refreshMobilePushState());
      return true;
    } catch (_) {
      if (!_disposed && generation == _generation) {
        _realtimeMode = RealtimeMode.balanced;
        _syncModePreferenceStatus = SyncModePreferenceStatus.ready;
      }
      profile?.dispose();
      if (granted) await _release(directory);
      rethrow;
    }
  }

  Future<MailFlagUpdate> updateFlags({
    required String accountId,
    String? folderId,
    required String messageId,
    bool? isRead,
    bool? isStarred,
  }) async {
    final profile = _profile;
    final generation = _generation;
    if (_disposed || profile == null || _editingPaused) {
      throw StateError(
        'Profile editing is unavailable; resume the app and retry',
      );
    }
    if (await loadDirectory() != _directory) {
      close();
      throw StateError('The profile changed; authorize editing again');
    }
    if (_disposed || generation != _generation) {
      throw StateError('The editing session is no longer active');
    }
    _activeWrites++;
    try {
      final result = await profile.updateMessageFlags(
        accountId: accountId,
        folderId: folderId,
        messageId: messageId,
        isRead: isRead,
        isStarred: isStarred,
      );
      if (!_disposed && generation == _generation) {
        unawaited(_badge(result.unreadCount));
        notifyListeners();
      }
      return result;
    } finally {
      _activeWrites--;
      _drainRetired();
      if (!_disposed && generation == _generation) unawaited(retry());
    }
  }

  Future<AccountSyncFolders> getImapSyncFolders({
    required String profileDirectory,
    required String accountId,
    required String expectedEmail,
    required bool Function() isCurrent,
  }) => _accountSettings(profileDirectory, isCurrent, (profile) async {
    final result = await profile.getImapSyncFolders(
      accountId: accountId,
      expectedEmail: expectedEmail,
    );
    if (result.accountId != accountId) {
      throw StateError('Account scope changed');
    }
    return result;
  });

  Future<AccountSyncFolders> updateImapSyncFolders({
    required String profileDirectory,
    required String accountId,
    required String expectedEmail,
    required List<String> selectedRemoteIds,
    required bool Function() isCurrent,
  }) async {
    final ids = List<String>.unmodifiable(selectedRemoteIds);
    final result = await _accountSettings(profileDirectory, isCurrent, (
      profile,
    ) async {
      final saved = await profile.updateImapSyncFolders(
        accountId: accountId,
        expectedEmail: expectedEmail,
        selectedRemoteIds: ids,
      );
      if (saved.accountId != accountId) {
        throw StateError('Account scope changed');
      }
      return saved;
    });
    unawaited(_badge(result.unreadCount));
    notifyListeners();
    return result;
  }

  Future<AccountXOAuth2Status> getXoauth2Status({
    required String profileDirectory,
    required String accountId,
    required String expectedEmail,
    required bool Function() isCurrent,
  }) => _accountSettings(profileDirectory, isCurrent, (profile) async {
    final status = await profile.getXoauth2Status(
      accountId: accountId,
      expectedEmail: expectedEmail,
    );
    if (status.accountId != accountId) {
      throw StateError('Account scope changed');
    }
    return status;
  });

  Future<AccountXOAuth2Status> setXoauth2Refresh({
    required String profileDirectory,
    required String accountId,
    required String expectedEmail,
    required String tenant,
    required String clientId,
    String? clientSecret,
    String? refreshToken,
    required bool Function() isCurrent,
  }) => _accountSettings(profileDirectory, isCurrent, (profile) async {
    final status = await profile.setXoauth2Refresh(
      accountId: accountId,
      expectedEmail: expectedEmail,
      tenant: tenant,
      clientId: clientId,
      clientSecret: clientSecret,
      refreshToken: refreshToken,
    );
    if (status.accountId != accountId) {
      throw StateError('Account scope changed');
    }
    return status;
  });

  Future<AccountProxyPreferences> getAccountProxySetting({
    required String profileDirectory,
    required String accountId,
    bool Function()? isCurrent,
  }) => _accountSettings(profileDirectory, isCurrent ?? () => true, (
    profile,
  ) async {
    final result = await profile.getAccountProxySetting(accountId: accountId);
    if (result.accountId != accountId) {
      throw StateError('Account scope changed');
    }
    return result;
  });

  Future<void> updateAccountProxySetting({
    required String profileDirectory,
    required String accountId,
    required AccountProxyPolicy policy,
    String? host,
    int? port,
    bool Function()? isCurrent,
  }) => _accountSettings(
    profileDirectory,
    isCurrent ?? () => true,
    (profile) => profile.updateAccountProxySetting(
      accountId: accountId,
      policy: policy,
      host: host,
      port: port,
    ),
  );

  Future<void> testAccountConnection({
    required String profileDirectory,
    required String accountId,
  }) => _withAuthorizedProfile(
    profileDirectory,
    (profile) => profile.testAccountConnection(accountId: accountId),
  );

  Future<void> testDraftIncomingConnection({
    required String profileDirectory,
    required DraftIncomingProtocol protocol,
    required DraftConnectionSettings request,
  }) => _withCurrentAuthorizedProfile(
    profileDirectory,
    (profile) => profile.testDraftIncomingConnection(
      protocol: protocol,
      request: request,
    ),
  );

  Future<void> testDraftSmtpConnection({
    required String profileDirectory,
    required DraftConnectionSettings request,
  }) => _withCurrentAuthorizedProfile(
    profileDirectory,
    (profile) => profile.testDraftSmtpConnection(request: request),
  );

  Future<AccountSummary> addManualAccount({
    required String profileDirectory,
    required ManualAccountRequest request,
    bool Function()? isCurrent,
  }) async {
    final profile = _profile;
    final generation = _generation;
    if (_disposed || profile == null || _editingPaused) {
      throw StateError(
        'Profile editing is unavailable; resume the app and retry',
      );
    }
    if (profileDirectory != _directory || await loadDirectory() != _directory) {
      close();
      throw StateError('The profile changed; authorize editing again');
    }
    if (_disposed || generation != _generation) {
      throw StateError('The editing session is no longer active');
    }
    if (isCurrent?.call() == false) {
      throw StateError('The account setup is no longer active');
    }
    _activeWrites++;
    try {
      final result = await profile.addManualAccount(request: request);
      if (profileDirectory != _directory ||
          await loadDirectory() != _directory) {
        close();
        throw StateError('The profile changed; authorize editing again');
      }
      if (result.email != request.email.trim() ||
          result.provider != request.protocol.name) {
        throw StateError('Account scope changed');
      }
      if (_disposed ||
          generation != _generation ||
          isCurrent?.call() == false) {
        throw StateError('The editing session is no longer active');
      }
      if (!_disposed && generation == _generation) notifyListeners();
      return result;
    } finally {
      _activeWrites--;
      _drainRetired();
    }
  }

  /// A null column removes only the card, never its mail or encrypted notes.
  Future<void> updateBoardCard({
    required String profileDirectory,
    required String accountId,
    required String folderId,
    required String messageId,
    required BoardColumn? column,
    int? position,
  }) async {
    if (column == null && position != null) {
      throw StateError('A board position requires a target column');
    }
    final generation = _generation;
    await _withCurrentAuthorizedProfile(
      profileDirectory,
      (profile) => column == null
          ? profile.removeFromKanban(
              accountId: accountId,
              folderId: folderId,
              messageId: messageId,
            )
          : profile.moveToKanban(
              accountId: accountId,
              folderId: folderId,
              messageId: messageId,
              column: column,
              position: position,
            ),
    );
    if (!_disposed && generation == _generation) notifyListeners();
  }

  Future<BoardReorderSnapshot> getBoardReorderSnapshot({
    required String profileDirectory,
    required String? accountId,
    required BoardColumn column,
  }) async {
    late BoardReorderSnapshot snapshot;
    try {
      await _withCurrentAuthorizedProfile(profileDirectory, (profile) async {
        final result = await profile.kanbanReorderSnapshot(
          accountId: accountId,
          column: column,
        );
        if (result.accountId != accountId || result.column != column) {
          throw StateError('Board scope changed');
        }
        snapshot = BoardReorderSnapshot(
          accountId: result.accountId,
          column: result.column,
          cards: List.unmodifiable(result.cards),
        );
      });
      return snapshot;
    } catch (_) {
      throw StateError(
        'The board order could not be loaded. Refresh the board and retry.',
      );
    }
  }

  Future<void> reorderBoardCards({
    required String profileDirectory,
    required BoardReorderSnapshot expected,
    required List<String> orderedIds,
    bool Function()? isCurrent,
  }) async {
    final generation = _generation;
    final snapshot = BoardReorderSnapshot(
      accountId: expected.accountId,
      column: expected.column,
      cards: List.unmodifiable(expected.cards),
    );
    final order = List<String>.unmodifiable(orderedIds);
    try {
      await _withCurrentAuthorizedProfile(profileDirectory, (profile) async {
        if (isCurrent?.call() == false) {
          throw StateError('The board selection changed');
        }
        await profile.reorderKanbanCards(expected: snapshot, orderedIds: order);
      });
    } catch (_) {
      throw StateError(
        'The board order could not be saved. Reload the complete column and retry.',
      );
    }
    if (!_disposed && generation == _generation && isCurrent?.call() != false) {
      notifyListeners();
    }
  }

  Future<BoardCardPosition?> getBoardPosition({
    required String profileDirectory,
    required String accountId,
    required String folderId,
    required String messageId,
  }) async {
    BoardCardPosition? card;
    await _withCurrentAuthorizedProfile(profileDirectory, (profile) async {
      card = await profile.getKanbanCardPosition(
        accountId: accountId,
        folderId: folderId,
        messageId: messageId,
      );
    });
    return card;
  }

  Future<void> updateBoardPosition({
    required String profileDirectory,
    required String accountId,
    required String folderId,
    required String messageId,
    required BoardCardPosition expected,
    required int position,
  }) => _withCurrentAuthorizedProfile(
    profileDirectory,
    (profile) => profile.updateKanbanPosition(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      expected: expected,
      position: position,
    ),
  );

  Future<void> moveExistingBoardCard({
    required String profileDirectory,
    required String accountId,
    required String folderId,
    required String messageId,
    required BoardCardPosition expected,
    required BoardColumn column,
    required bool Function() isCurrent,
  }) async {
    final generation = _generation;
    try {
      if (expected.column == column) throw StateError('Choose another column');
      await _withCurrentAuthorizedProfile(profileDirectory, (profile) async {
        if (!isCurrent()) throw StateError('The board selection changed');
        await profile.moveExistingKanbanCard(
          accountId: accountId,
          folderId: folderId,
          messageId: messageId,
          expected: expected,
          column: column,
        );
      });
    } catch (_) {
      throw StateError(
        'The card could not be moved. Refresh the board and retry.',
      );
    }
    if (!_disposed && generation == _generation && isCurrent()) {
      notifyListeners();
    }
  }

  Future<String?> getBoardNote({
    required String profileDirectory,
    required String accountId,
    required String folderId,
    required String messageId,
  }) async {
    String? note;
    await _withCurrentAuthorizedProfile(profileDirectory, (profile) async {
      note = await profile.getKanbanContextNote(
        accountId: accountId,
        folderId: folderId,
        messageId: messageId,
      );
    });
    return note;
  }

  Future<void> setBoardNote({
    required String profileDirectory,
    required String accountId,
    required String folderId,
    required String messageId,
    required String note,
  }) => _withCurrentAuthorizedProfile(
    profileDirectory,
    (profile) => profile.setKanbanContextNote(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      note: note,
    ),
  );

  Future<String> mergeBoardNote({
    required String profileDirectory,
    required String accountId,
    required String folderId,
    required String messageId,
    required String note,
    required bool Function() isCurrent,
  }) => _accountSettings(
    profileDirectory,
    isCurrent,
    (profile) => profile.mergeKanbanContextNote(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      note: note,
    ),
  );

  Future<void> replaceManualPassword({
    required String profileDirectory,
    required String accountId,
    required ManualPasswordSlot slot,
    required String password,
  }) => _withCurrentAuthorizedProfile(
    profileDirectory,
    (profile) => profile.replaceManualPassword(
      accountId: accountId,
      slot: slot,
      password: password,
    ),
  );

  Future<T> _accountSettings<T>(
    String directory,
    bool Function() isCurrent,
    Future<T> Function(WritableMailProfile) action,
  ) async {
    final generation = _generation;
    late T result;
    await _withAuthorizedProfile(directory, (profile) async {
      if (!isCurrent()) throw StateError('The account settings changed');
      result = await action(profile);
      if (await loadDirectory() != directory) {
        close();
        throw StateError('The profile changed; authorize editing again');
      }
      if (_disposed || generation != _generation || !isCurrent()) {
        throw StateError('The account settings changed');
      }
    });
    return result;
  }

  Future<AccountSmtpSettings> getManualSmtpSettings({
    required String profileDirectory,
    required String accountId,
    required bool Function() isCurrent,
  }) => _accountSettings(profileDirectory, isCurrent, (profile) async {
    final settings = await profile.getManualSmtpSettings(accountId: accountId);
    if (settings.accountId != accountId) {
      throw StateError('Account scope changed');
    }
    return settings;
  });

  Future<void> updateManualSmtpSettings({
    required String profileDirectory,
    required String accountId,
    required AccountSmtpSettings expected,
    required DraftConnectionSettings request,
    required bool Function() isCurrent,
  }) => _accountSettings(profileDirectory, isCurrent, (profile) async {
    if (expected.accountId != accountId) {
      throw StateError('Account scope changed');
    }
    await profile.updateManualSmtpSettings(
      accountId: accountId,
      expected: expected,
      request: request,
    );
  });

  Future<void> testManualSmtpSettings({
    required String profileDirectory,
    required String accountId,
    required AccountSmtpSettings expected,
    required DraftConnectionSettings request,
    required bool Function() isCurrent,
  }) => _accountSettings(profileDirectory, isCurrent, (profile) async {
    if (expected.accountId != accountId) {
      throw StateError('Account scope changed');
    }
    await profile.testManualSmtpSettings(
      accountId: accountId,
      expected: expected,
      request: request,
    );
  });

  Future<AccountIncomingSettings> getManualIncomingSettings({
    required String profileDirectory,
    required String accountId,
    required bool Function() isCurrent,
  }) => _accountSettings(profileDirectory, isCurrent, (profile) async {
    final settings = await profile.getManualIncomingSettings(
      accountId: accountId,
    );
    if (settings.accountId != accountId) {
      throw StateError('Account scope changed');
    }
    return settings;
  });

  Future<void> updateManualIncomingSettings({
    required String profileDirectory,
    required String accountId,
    required AccountIncomingSettings expected,
    required int port,
    required DraftConnectionSecurity security,
    required String password,
    required bool Function() isCurrent,
  }) => _accountSettings(profileDirectory, isCurrent, (profile) async {
    if (expected.accountId != accountId) {
      throw StateError('Account scope changed');
    }
    await profile.updateManualIncomingSettings(
      accountId: accountId,
      expected: expected,
      port: port,
      security: security,
      password: password,
    );
  });

  Future<void> testManualIncomingSettings({
    required String profileDirectory,
    required String accountId,
    required AccountIncomingSettings expected,
    required int port,
    required DraftConnectionSecurity security,
    required String password,
    required bool Function() isCurrent,
  }) => _accountSettings(profileDirectory, isCurrent, (profile) async {
    if (expected.accountId != accountId) {
      throw StateError('Account scope changed');
    }
    await profile.testManualIncomingSettings(
      accountId: accountId,
      expected: expected,
      port: port,
      security: security,
      password: password,
    );
  });

  Future<void> syncAccount({
    required String profileDirectory,
    required String accountId,
    ValueChanged<MailboxSyncEvent>? onProgress,
  }) => _syncAccount(
    profileDirectory: profileDirectory,
    accountId: accountId,
    onProgress: onProgress,
  );

  Future<void> receiveInOpenEditor(String directory,String id) => _syncAccount(
    profileDirectory:directory, accountId:id, retryOperations:false);

  Future<void> _syncAccount({
    required String profileDirectory,
    required String accountId,
    ValueChanged<MailboxSyncEvent>? onProgress,
    bool Function()? canStart,
    bool retryOperations = true,
  }) async {
    final generation = _generation;
    final notificationGeneration = _notificationsEnabled
        ? _notificationGeneration
        : null;
    var started = false;
    try {
      await _withCurrentAuthorizedProfile(profileDirectory, (profile) async {
        if (canStart != null && !canStart()) return;
        started = true;
        final worker = _syncWorkers[accountId];
        if (worker != null &&
            !worker.stopping &&
            identical(worker.owner, profile)) {
          onProgress?.call(
            const MailboxSyncEvent(phase: MailboxSyncPhase.preparing),
          );
          // The retained worker owns notifications and terminal list/badge updates.
          await profile.triggerSync(worker: worker.worker);
          return;
        }
        int? unreadCount;
        var newMailCount = 0;
        var failed = false;
        await for (final event in profile.syncAccountOnce(
          accountId: accountId,
        )) {
          switch (event.phase) {
            case MailboxSyncPhase.completed:
              unreadCount = event.unreadCount;
              newMailCount = event.newMailCount ?? 0;
            case MailboxSyncPhase.failed:
              failed = true;
            default:
              if (!_disposed && generation == _generation) {
                onProgress?.call(event);
              }
          }
        }
        if (failed || unreadCount == null) {
          throw StateError('Mailbox synchronization did not finish');
        }
        if (!_disposed && generation == _generation) {
          unawaited(_badge(unreadCount));
          if (notificationGeneration != null) {
            unawaited(_notifyNewMail(newMailCount, notificationGeneration));
          }
        }
      });
    } finally {
      if (started && !_disposed && generation == _generation) {
        notifyListeners();
        if (retryOperations) unawaited(retry());
      }
    }
  }

  Future<T> _compose<T>(
    String directory,
    Future<T> Function(WritableMailProfile) action, {
    bool Function()? isCurrent,
    bool dispatchedSend = false,
  }) async {
    late T result;
    final generation = _generation;
    await _withAuthorizedProfile(directory, (profile) async {
      if (isCurrent?.call() == false) {
        throw StateError('The compose window changed');
      }
      result = await action(profile);
      // Once dispatched, return the receipt even if editing was revoked meanwhile.
      if (!dispatchedSend &&
          (_disposed ||
              generation != _generation ||
              isCurrent?.call() == false)) {
        throw StateError('The compose window changed');
      }
    });
    return result;
  }

  Future<void> _localProfileChange(
    String directory,
    Future<void> Function(WritableMailProfile) change,
    bool Function() isCurrent,
  ) async {
    await _compose(directory, change, isCurrent: isCurrent);
    if (!_disposed) notifyListeners();
  }

  Future<ProfileSettings> profileSettings({
    required String directory,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.profileSettings(),
    isCurrent: isCurrent,
  );

  Future<PushSettings> pushSettings({
    required String directory,
    required bool Function() isCurrent,
  }) => _accountSettings(
    directory,
    isCurrent,
    (profile) => profile.pushSettings(),
  );

  Future<PushSettings> savePushSettings({
    required String directory,
    required PushSettings expected,
    required bool enabled,
    required String serverUrl,
    required bool Function() isCurrent,
  }) {
    _pushSettingsGeneration++;
    return _accountSettings(
      directory,
      isCurrent,
      (profile) => profile.savePushSettings(
        expected: expected,
        enabled: enabled,
        serverUrl: serverUrl,
      ),
    );
  }

  Future<int> pushQuarantinedWatchCount({
    required String directory,
    required bool Function() isCurrent,
  }) => _accountSettings(
    directory,
    isCurrent,
    (profile) => profile.quarantinedPushWatchCount(),
  );

  Future<void> forgetQuarantinedPushWatches({
    required String directory,
    required bool Function() isCurrent,
  }) {
    _pushSettingsGeneration++;
    return _accountSettings(directory, isCurrent, (profile) async {
      await profile.forgetQuarantinedPushWatches();
    });
  }

  Future<PushSettings> registerPushDevice({
    required String directory,
    required PushSettings expected,
    required bool Function() isCurrent,
  }) {
    final pushGeneration = ++_pushSettingsGeneration;
    return _accountSettings(directory, isCurrent, (profile) async {
      if (!pushRegistrationSupported) {
        throw StateError('Native push is unavailable');
      }
      final generation = _generation;
      final permission = await requestMobilePushPermission();
      if (!permission.allowsDelivery ||
          !isCurrent() ||
          generation != _generation ||
          pushGeneration != _pushSettingsGeneration ||
          !authorized) {
        throw StateError(
          'Push permission was not granted or the session changed',
        );
      }
      final token = await pushChannel.invokeMapMethod<String, String>(
        'requestToken',
      );
      final actualDirectory = await loadDirectory();
      if (token == null ||
          !isCurrent() ||
          generation != _generation ||
          pushGeneration != _pushSettingsGeneration ||
          !authorized ||
          actualDirectory != directory) {
        throw StateError('Device registration was cancelled');
      }
      final saved = await profile.registerPushDevice(
        expected: expected,
        platform: token['platform'] ?? '',
        pushToken: token['pushToken'] ?? '',
        bundleId: token['bundleId'] ?? '',
      );
      if (isCurrent() &&
          generation == _generation &&
          pushGeneration == _pushSettingsGeneration &&
          authorized &&
          await loadDirectory() == directory &&
          generation == _generation &&
          pushGeneration == _pushSettingsGeneration &&
          isCurrent()) {
        await _acknowledgePushTokenRefresh(token);
      }
      return saved;
    });
  }

  Future<void> _acknowledgePushTokenRefresh(Map<String, String> token) async {
    final revision = token['refreshRevision'];
    if (!pushTokenRefreshSupported || revision == null || revision.isEmpty) {
      return;
    }
    try {
      await pushChannel.invokeMethod<bool>('acknowledgeTokenRefresh', revision);
    } catch (_) {
      // A failed acknowledgement leaves the durable refresh for the next pass.
    }
  }

  Future<void> refreshPushRegistration() async {
    final directory = _directory;
    if (!pushTokenRefreshSupported ||
        !authorized ||
        directory == null ||
        _refreshingPushToken ||
        _activeWrites > 0) {
      return;
    }
    final generation = _generation;
    final pushGeneration = _pushSettingsGeneration;
    bool current() =>
        authorized &&
        generation == _generation &&
        pushGeneration == _pushSettingsGeneration &&
        (WidgetsBinding.instance.lifecycleState == null ||
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed);
    if (!current()) return;
    _refreshingPushToken = true;
    try {
      await _accountSettings<void>(directory, current, (profile) async {
        final pending = await pushChannel.invokeMethod<String>(
          'getPendingTokenRefresh',
        );
        if (pending == null || pending.isEmpty || !current()) return;
        final settings = await profile.pushSettings();
        if (!settings.enabled ||
            !settings.registered ||
            !settings.hasPushToken ||
            settings.platform != 'android' ||
            !current()) {
          return;
        }
        final permission = await getMobilePushPermission();
        if (!permission.allowsDelivery || !current()) return;
        final token = await pushChannel.invokeMapMethod<String, String>(
          'requestToken',
        );
        if (token == null ||
            token['platform'] != 'android' ||
            token['refreshRevision'] == null ||
            token['refreshRevision']!.isEmpty ||
            !current()) {
          return;
        }
        if (await loadDirectory() != directory) {
          close();
          return;
        }
        if (!current()) return;
        await profile.registerPushDevice(
          expected: settings,
          platform: 'android',
          pushToken: token['pushToken'] ?? '',
          bundleId: token['bundleId'] ?? '',
        );
        if (!current() || await loadDirectory() != directory || !current()) {
          return;
        }
        await _acknowledgePushTokenRefresh(token);
      });
    } catch (_) {
      // Keep the native revision for retry after resume, authorization or timer.
    } finally {
      _refreshingPushToken = false;
    }
  }

  Future<void> _refreshMobilePushState() async {
    await refreshNativePushTokenCleanup();
    await refreshPushRegistration();
  }

  bool _needsNativePushTokenCleanup(PushSettings settings) =>
      pushTokenCleanupPlatform != null &&
      settings.platform == pushTokenCleanupPlatform &&
      !settings.enabled &&
      !settings.registered &&
      !settings.hasPushToken;

  Future<void> _unregisterNativePushToken() async {
    try {
      await pushChannel.invokeMethod<bool>('unregisterToken');
    } catch (_) {
      // The native state and cleared Rust registration allow a later retry.
    }
  }

  Future<void> refreshNativePushTokenCleanup() async {
    final directory = _directory;
    if (pushTokenCleanupPlatform == null ||
        !authorized ||
        directory == null ||
        _refreshingPushTokenCleanup ||
        _activeWrites > 0) {
      return;
    }
    final generation = _generation;
    final pushGeneration = _pushSettingsGeneration;
    bool current() =>
        authorized &&
        generation == _generation &&
        pushGeneration == _pushSettingsGeneration &&
        (WidgetsBinding.instance.lifecycleState == null ||
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed);
    if (!current()) return;
    _refreshingPushTokenCleanup = true;
    try {
      await _accountSettings<void>(directory, current, (profile) async {
        final needed = await pushChannel.invokeMethod<bool>(
          'needsTokenCleanup',
        );
        if (needed != true || !current()) return;
        final settings = await profile.pushSettings();
        if (!_needsNativePushTokenCleanup(settings) || !current()) return;
        if (await loadDirectory() != directory) {
          close();
          return;
        }
        if (!current()) return;
        await _unregisterNativePushToken();
      });
    } catch (_) {
      // Leave cleanup pending until the same cleared profile is authorized.
    } finally {
      _refreshingPushTokenCleanup = false;
    }
  }

  Future<Map<String,String>> gmailRelayConnection({required String directory,required PushSettings expected,required String accountId,
      required String operation,String? flow,String? code,required bool Function() isCurrent}) => _accountSettings(directory,isCurrent,
      (p)=>p.gmailRelayConnection(expected:expected,accountId:accountId,operation:operation,flow:flow,code:code));

  Future<PushWatchSync> syncPushWatches({
    required String directory,
    required PushSettings expected,
    required bool Function() isCurrent,
  }) => _accountSettings(
    directory,
    isCurrent,
    (profile) => profile.syncPushWatches(expected: expected),
  );

  Future<PushSettings> unregisterPushDevice({
    required String directory,
    required PushSettings expected,
    required bool Function() isCurrent,
  }) {
    final generation = _generation;
    final pushGeneration = ++_pushSettingsGeneration;
    bool current() =>
        authorized &&
        generation == _generation &&
        pushGeneration == _pushSettingsGeneration &&
        isCurrent();
    return _accountSettings(directory, isCurrent, (profile) async {
      if (!current()) throw StateError('Device unregistration was cancelled');
      final saved = await profile.unregisterPushDevice(expected: expected);
      if (_needsNativePushTokenCleanup(saved) &&
          current() &&
          await loadDirectory() == directory &&
          current()) {
        await _unregisterNativePushToken();
      }
      return saved;
    });
  }

  Future<int> rebuildSearchIndex({
    required String directory,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.rebuildSearchIndex(),
    isCurrent: isCurrent,
  );

  Future<BackupPreferences?> backupPreferences({
    required String directory,
    required bool Function() isCurrent,
  }) => _accountSettings(
    directory,
    isCurrent,
    (profile) => profile.backupPreferences(),
  );

  Future<void> testWebdavConnection({
    required String directory,
    required WebDavRequest request,
    required bool Function() isCurrent,
  }) => _accountSettings(
    directory,
    isCurrent,
    (profile) => profile.testWebdavConnection(request: request),
  );

  Future<AttachmentExport> exportSettingsBackup({
    required String directory,
    required bool includeCredentials,
    String? passphrase,
    required bool Function() isCurrent,
  }) => _accountSettings(
    directory,
    isCurrent,
    (profile) => profile.exportSettingsBackup(
      includeCredentials: includeCredentials,
      passphrase: passphrase,
    ),
  );

  Future<void> backupToWebdav({
    required String directory,
    required WebDavRequest request,
    required bool includeCredentials,
    String? passphrase,
    required bool Function() isCurrent,
  }) => _accountSettings(
    directory,
    isCurrent,
    (profile) => profile.backupToWebdav(
      request: request,
      includeCredentials: includeCredentials,
      passphrase: passphrase,
    ),
  );

  Future<BackupRestorePreview> previewSettingsBackup({
    required String directory,
    required List<int> data,
    required bool Function() isCurrent,
  }) {
    final frozen = Uint8List.fromList(data);
    return _accountSettings(
      directory,
      isCurrent,
      (profile) => profile.previewSettingsBackup(data: frozen),
    );
  }

  Future<BackupRestorePreview> previewWebdavBackup({
    required String directory,
    required WebDavRequest request,
    required bool Function() isCurrent,
  }) => _accountSettings(
    directory,
    isCurrent,
    (profile) => profile.previewWebdavBackup(request: request),
  );

  Future<BackupAccountReadiness> restoreSettingsBackup({
    required String directory,
    required BackupRestoreSnapshot snapshot,
    String? passphrase,
    required bool Function() isCurrent,
  }) async {
    final restored = await _accountSettings(
      directory,
      isCurrent,
      (profile) => profile.restoreSettingsBackup(
        snapshot: snapshot,
        passphrase: passphrase,
      ),
    );
    if (!_disposed) {
      // Restore stops provider workers. Reconcile now only when the user
      // already enabled foreground sync; never start networking on restore alone.
      if (_canRunSync) {
        _foregroundGeneration++;
        _scheduleForegroundSync();
      }
      notifyListeners();
      unawaited(retry());
    }
    return restored;
  }

  Future<void> saveBackupPreferences({
    required String directory,
    required WebDavRequest request,
    required bool includeCredentials,
    String? passphrase,
    required int intervalMinutes,
    required bool enabled,
    required bool Function() isCurrent,
  }) => _accountSettings(
    directory,
    isCurrent,
    (profile) => profile.saveBackupPreferences(
      request: request,
      includeCredentials: includeCredentials,
      passphrase: passphrase,
      intervalMinutes: intervalMinutes,
      enabled: enabled,
    ),
  );

  Future<void> deleteBackupPreferences({
    required String directory,
    required bool Function() isCurrent,
  }) async {
    final generation = _generation;
    try {
      await _accountSettings(
        directory,
        isCurrent,
        (profile) => profile.deleteBackupPreferences(),
      );
    } finally {
      if (!_disposed && generation == _generation && _directory == directory) {
        await setAutoBackupEnabled(false);
      }
    }
  }

  Future<void> setAutoBackupEnabled(bool enabled) async {
    if (_disposed || (enabled && !authorized)) {
      throw StateError('Authorize profile editing first');
    }
    _autoBackupGeneration++;
    _autoBackupEnabled = enabled;
    _autoBackupFailed = false;
    if (enabled) {
      _updateLifecycleObservation();
    } else if (!_foregroundSyncEnabled && !_notificationsEnabled) {
      _updateLifecycleObservation();
    }
    _scheduleAutoBackup();
    _syncUnattendedMaintenanceSchedule();
    _notifyBackupStatus();
  }

  void _syncUnattendedMaintenanceSchedule() {
    unawaited(
      _maintenanceScheduling.sync(
        scheduled: _autoBackupEnabled || _notificationsEnabled,
      ),
    );
  }

  void _scheduleAutoBackup() {
    _autoBackupTimer?.cancel();
    _autoBackupTimer = null;
    if (!_autoBackupEnabled ||
        !authorized ||
        _editingPaused ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    _autoBackupTimer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => unawaited(_runAutoBackup()),
    );
    unawaited(_runAutoBackup());
  }

  Future<void> _runAutoBackup() async {
    final directory = _directory;
    if (_disposed ||
        !_autoBackupEnabled ||
        _editingPaused ||
        _autoBackupRunning ||
        _activeWrites > 0 ||
        directory == null ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    final generation = _generation;
    final backupGeneration = _autoBackupGeneration;
    bool current() =>
        !_disposed &&
        _autoBackupEnabled &&
        generation == _generation &&
        backupGeneration == _autoBackupGeneration &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    _autoBackupRunning = true;
    _notifyBackupStatus();
    try {
      await _accountSettings(
        directory,
        current,
        (profile) => profile.runDueAutoBackup(),
      );
      if (current()) _autoBackupFailed = false;
    } catch (_) {
      if (current()) _autoBackupFailed = true;
    } finally {
      _autoBackupRunning = false;
      if (!_disposed) _notifyBackupStatus();
    }
  }

  Future<TrashCleanupPreview> prepareEmptyTrash({
    required String directory,
    required String accountId,
    required String expectedEmail,
    required bool Function() isCurrent,
  }) => _accountSettings(directory, isCurrent, (profile) async {
    final preview = await profile.prepareEmptyTrash(
      accountId: accountId,
      expectedEmail: expectedEmail,
    );
    if (preview.accountId != accountId || preview.folderId.isEmpty) {
      throw StateError('Trash scope changed');
    }
    return preview;
  });

  Future<TrashCleanupPreview> prepareEmptyJunk({
    required String directory,
    required String accountId,
    required String expectedEmail,
    required bool Function() isCurrent,
  }) => _accountSettings(directory, isCurrent, (profile) async {
    final preview = await profile.prepareEmptyJunk(
      accountId: accountId,
      expectedEmail: expectedEmail,
    );
    if (preview.accountId != accountId || preview.folderId.isEmpty) {
      throw StateError('Junk scope changed');
    }
    return preview;
  });

  Future<TrashCleanupResult> emptyTrash({
    required String directory,
    required TrashCleanupSnapshot snapshot,
    required bool Function() isCurrent,
  }) async {
    try {
      final result = await _accountSettings(
        directory,
        isCurrent,
        (profile) => profile.emptyTrash(snapshot: snapshot),
      );
      unawaited(_badge(result.unreadCount));
      notifyListeners();
      return result;
    } finally {
      if (!_disposed) unawaited(retry());
    }
  }

  Future<MeetingInvitationCheck> checkMeetingInvitation({
    required String directory,
    required String accountId,
    String? folderId,
    required String messageId,
    required bool Function() isCurrent,
  }) => _accountSettings(
    directory,
    isCurrent,
    (profile) => profile.checkMeetingInvitation(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
    ),
  );

  Future<bool> handoffOriginalCalendarInvitation({
    required String directory,
    required String accountId,
    String? folderId,
    required String messageId,
    required bool Function() isCurrent,
  }) => _accountSettings(directory, isCurrent, (profile) async {
    final generation = _generation;
    final file = await profile.calendarInvitationFile(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
    );
    if (!isCurrent() ||
        await loadDirectory() != directory ||
        !authorized ||
        generation != _generation ||
        !identical(profile, _profile)) {
      throw StateError('The original invitation scope changed');
    }
    return handoffCalendarInvitation(
      file,
      isCurrent: () =>
          authorized &&
          generation == _generation &&
          identical(profile, _profile) &&
          isCurrent(),
    );
  });

  Future<MailBatchResult> batchMail({
    required String directory,
    required List<MailSelection> selection,
    required MailBatchAction action,
    required bool Function() isCurrent,
  }) async {
    final frozen = List<MailSelection>.unmodifiable(selection);
    final result = await _compose(
      directory,
      (profile) => profile.batchMail(selection: frozen, action: action),
      isCurrent: isCurrent,
    );
    if (!_disposed) {
      unawaited(_badge(result.unreadCount));
      notifyListeners();
    }
    return result;
  }

  Future<MailBatchResult> markAllRead({
    required String directory,
    String? accountId,
    required bool Function() isCurrent,
  }) async {
    final result = await _compose(
      directory,
      (profile) => profile.markAllRead(accountId: accountId),
      isCurrent: isCurrent,
    );
    if (!_disposed) {
      unawaited(_badge(result.unreadCount));
      notifyListeners();
    }
    return result;
  }

  Future<IntelligenceSettings> intelligenceSettings({
    required String directory,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.intelligenceSettings(),
    isCurrent: isCurrent,
  );

  Future<void> saveIntelligenceSettings({
    required String directory,
    required bool ai,
    required ServiceConfiguration config,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.saveIntelligenceSettings(ai: ai, config: config),
    isCurrent: isCurrent,
  );

  Future<void> deleteIntelligenceSettings({
    required String directory,
    required bool ai,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.deleteIntelligenceSettings(ai: ai),
    isCurrent: isCurrent,
  );

  Future<void> testIntelligenceSettings({
    required String directory,
    required bool ai,
    required String config,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.testIntelligenceSettings(ai: ai, config: config),
    isCurrent: isCurrent,
  );

  Future<List<String>> intelligenceModels({
    required String directory,
    required bool ai,
    required String config,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.intelligenceModels(ai: ai, config: config),
    isCurrent: isCurrent,
  );

  Future<AssistantResult> readerIntelligence({
    required String directory,
    required String accountId,
    String? folderId,
    required String messageId,
    required bool summarize,
    required String targetLang,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.readerIntelligence(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      summarize: summarize,
      targetLang: targetLang,
    ),
    isCurrent: isCurrent,
  );

  Future<AssistantResult> assistCompose({
    required String directory,
    required String accountId,
    required ComposeAssistantRequest request,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.assistCompose(accountId: accountId, request: request),
    isCurrent: isCurrent,
  );

  Future<void> updateGlobalProxy({
    required String directory,
    String? host,
    int? port,
    required bool Function() isCurrent,
  }) => _localProfileChange(
    directory,
    (profile) => profile.updateGlobalProxy(host: host, port: port),
    isCurrent,
  );

  Future<MailRule> saveMailRule({
    required String directory,
    MailRule? expected,
    required String name,
    required int priority,
    required String conditions,
    required String actions,
    required bool isEnabled,
    required bool Function() isCurrent,
  }) async {
    final result = await _compose(
      directory,
      (profile) => profile.saveMailRule(
        expected: expected,
        name: name,
        priority: priority,
        conditions: conditions,
        actions: actions,
        isEnabled: isEnabled,
      ),
      isCurrent: isCurrent,
    );
    if (!_disposed) notifyListeners();
    return result;
  }

  Future<void> deleteMailRule({
    required String directory,
    required MailRule expected,
    required bool Function() isCurrent,
  }) => _localProfileChange(
    directory,
    (profile) => profile.deleteMailRule(expected: expected),
    isCurrent,
  );

  Future<void> dismissFailedOperations({
    required String directory,
    String? accountId,
    required bool Function() isCurrent,
  }) => _localProfileChange(directory, (profile) async {
    await profile.dismissFailedOperations(accountId: accountId);
  }, isCurrent);

  Future<MessageOrganization> messageOrganization({
    required String directory,
    required String accountId,
    String? folderId,
    required String messageId,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.messageOrganization(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
    ),
    isCurrent: isCurrent,
  );

  Future<void> changeMessageLabel({
    required String directory,
    required String accountId,
    String? folderId,
    required String messageId,
    required String name,
    required bool add,
    required bool Function() isCurrent,
  }) => _localProfileChange(
    directory,
    (profile) => profile.changeMessageLabel(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      name: name,
      add: add,
    ),
    isCurrent,
  );

  Future<void> setMessageSnooze({
    required String directory,
    required String accountId,
    String? folderId,
    required String messageId,
    int? until,
    required bool Function() isCurrent,
  }) => _localProfileChange(
    directory,
    (profile) => profile.setMessageSnooze(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      until: until,
    ),
    isCurrent,
  );

  Future<void> trustMessageSender({
    required String directory,
    required String accountId,
    String? folderId,
    required String messageId,
    SenderTrustLevel? level,
    required bool Function() isCurrent,
  }) => _localProfileChange(
    directory,
    (profile) => profile.trustMessageSender(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      level: level,
    ),
    isCurrent,
  );

  Future<List<SenderTrustEntry>> trustedSenders({
    required String directory,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.trustedSenders(),
    isCurrent: isCurrent,
  );

  Future<void> removeSenderTrust({
    required String directory,
    required String email,
    required bool Function() isCurrent,
  }) => _localProfileChange(
    directory,
    (profile) => profile.removeSenderTrust(email: email),
    isCurrent,
  );

  Future<ContactImportResult> importContactsVcard({
    required String directory,
    required String data,
    required bool Function() isCurrent,
  }) async {
    final result = await _compose(
      directory,
      (profile) => profile.importContactsVcard(data: data),
      isCurrent: isCurrent,
    );
    if (!_disposed) notifyListeners();
    return result;
  }

  Future<String> exportContactsVcard({
    required String directory,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.exportContactsVcard(),
    isCurrent: isCurrent,
  );

  Future<void> exportDocument({
    required String directory,
    required String destination,
    required Uint8List bytes,
    required bool Function() isCurrent,
  }) {
    final frozen = Uint8List.fromList(bytes);
    return _compose(
      directory,
      (profile) =>
          profile.exportDocument(destination: destination, bytes: frozen),
      isCurrent: isCurrent,
    );
  }

  Future<ComposeFile> stageComposeFile({
    required String directory,
    required String accountId,
    required String filename,
    required Uint8List bytes,
    required bool Function() isCurrent,
  }) {
    final frozen = Uint8List.fromList(bytes);
    return _compose(
      directory,
      (profile) => profile.stageComposeFile(
        accountId: accountId,
        filename: filename,
        bytes: frozen,
      ),
      isCurrent: isCurrent,
    );
  }

  Future<void> cleanupComposeFile({
    required String directory,
    required String accountId,
    required String attachmentId,
  }) => _compose(
    directory,
    (profile) => profile.cleanupComposeFile(
      accountId: accountId,
      attachmentId: attachmentId,
    ),
  );

  Future<List<ComposeDraft>> listCompose({
    required String directory,
    required String accountId,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.listCompose(accountId: accountId),
    isCurrent: isCurrent,
  );

  Future<RemoteComposePage> listRemoteCompose({
    required String directory,
    required String accountId,
    String? cursor,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) =>
        profile.listRemoteCompose(accountId: accountId, cursor: cursor),
    isCurrent: isCurrent,
  );

  Future<ComposeDraft> recoverRemoteCompose({
    required String directory,
    required String accountId,
    required String remoteId,
    required bool Function() isCurrent,
  }) async {
    final result = await _compose(
      directory,
      (profile) => profile.recoverRemoteCompose(
        accountId: accountId,
        remoteId: remoteId,
      ),
      isCurrent: isCurrent,
    );
    if (!_disposed) notifyListeners();
    return result;
  }

  Future<ComposeDraft> prepareReply({
    required String directory,
    required String accountId,
    String? folderId,
    required String messageId,
    required ReplyIntent intent,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.prepareReply(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      intent: intent,
    ),
    isCurrent: isCurrent,
  );

  ComposeRequest _frozenCompose(ComposeRequest request) => ComposeRequest(
    draftId: request.draftId,
    to: List.unmodifiable(request.to),
    cc: List.unmodifiable(request.cc),
    bcc: List.unmodifiable(request.bcc),
    subject: request.subject,
    bodyText: request.bodyText,
    bodyHtml: request.bodyHtml,
    inReplyTo: request.inReplyTo,
    attachmentIds: List.unmodifiable(request.attachmentIds),
  );

  Future<ComposeDraft> saveCompose({
    required String directory,
    required String accountId,
    required ComposeRequest request,
    required bool Function() isCurrent,
  }) async {
    final frozen = _frozenCompose(request);
    final result = await _compose(
      directory,
      (profile) => profile.saveCompose(accountId: accountId, request: frozen),
      isCurrent: isCurrent,
    );
    notifyListeners();
    return result;
  }

  Future<DeliveryStatus> sendCompose({
    required String directory,
    required String accountId,
    required ComposeRequest request,
    required bool Function() isCurrent,
  }) async {
    final frozen = _frozenCompose(request);
    final result = await _compose(
      directory,
      (profile) => profile.sendCompose(accountId: accountId, request: frozen),
      isCurrent: isCurrent,
      dispatchedSend: true,
    );
    if (!_disposed) notifyListeners();
    return result;
  }

  Future<void> deleteCompose({
    required String directory,
    required String accountId,
    required String draftId,
    required bool Function() isCurrent,
  }) async {
    await _compose(
      directory,
      (profile) =>
          profile.deleteCompose(accountId: accountId, draftId: draftId),
      isCurrent: isCurrent,
    );
    notifyListeners();
  }

  Future<List<SavedEmailTemplate>> listEmailTemplates({
    required String directory,
    required String accountId,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.listEmailTemplates(accountId: accountId),
    isCurrent: isCurrent,
  );

  Future<SavedEmailTemplate> saveEmailTemplate({
    required String directory,
    required String accountId,
    required String name,
    required String subject,
    required String bodyText,
    String? bodyHtml,
    bool deduplicateByContent = false,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.saveEmailTemplate(
      accountId: accountId,
      name: name,
      subject: subject,
      bodyText: bodyText,
      bodyHtml: bodyHtml,
      deduplicateByContent: deduplicateByContent,
    ),
    isCurrent: isCurrent,
  );

  Future<SavedEmailTemplate> updateEmailTemplate({
    required String directory,
    required String accountId,
    required String templateId,
    required String name,
    required String subject,
    required String bodyText,
    String? bodyHtml,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.updateEmailTemplate(
      accountId: accountId,
      templateId: templateId,
      name: name,
      subject: subject,
      bodyText: bodyText,
      bodyHtml: bodyHtml,
    ),
    isCurrent: isCurrent,
  );

  Future<SavedEmailTemplate> importEmailTemplate({
    required String directory,
    required String accountId,
    required String name,
    required String subject,
    required String bodyHtml,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.importEmailTemplate(
      accountId: accountId,
      name: name,
      subject: subject,
      bodyHtml: bodyHtml,
    ),
    isCurrent: isCurrent,
  );

  Future<void> deleteEmailTemplate({
    required String directory,
    required String accountId,
    required String templateId,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.deleteEmailTemplate(
      accountId: accountId,
      templateId: templateId,
    ),
    isCurrent: isCurrent,
  );

  Future<SavedEmailSignature> getEmailSignature({
    required String directory,
    required String accountId,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.getEmailSignature(accountId: accountId),
    isCurrent: isCurrent,
  );

  Future<void> setEmailSignature({
    required String directory,
    required String accountId,
    required String signature,
    String? signatureHtml,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.setEmailSignature(
      accountId: accountId,
      signature: signature,
      signatureHtml: signatureHtml,
    ),
    isCurrent: isCurrent,
  );

  Future<String> migrateEmailSignatureIfAbsent({
    required String directory,
    required String accountId,
    required String signature,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.migrateEmailSignatureIfAbsent(
      accountId: accountId,
      signature: signature,
    ),
    isCurrent: isCurrent,
  );

  ContactSnapshot _frozenContact(ContactSnapshot snapshot) => ContactSnapshot(
    id: snapshot.id,
    displayName: snapshot.displayName,
    notes: snapshot.notes,
    isFavorite: snapshot.isFavorite,
    emails: List.unmodifiable(snapshot.emails),
    createdAt: snapshot.createdAt,
    updatedAt: snapshot.updatedAt,
  );

  Future<ContactSnapshot> contactForEditing({
    required String directory,
    required String contactId,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.contactForEditing(contactId: contactId),
    isCurrent: isCurrent,
  );

  Future<ContactSnapshot> saveContact({
    required String directory,
    required ContactSaveRequest request,
    required bool Function() isCurrent,
  }) {
    final frozen = ContactSaveRequest(
      expected: request.expected == null
          ? null
          : _frozenContact(request.expected!),
      displayName: request.displayName,
      notes: request.notes,
      isFavorite: request.isFavorite,
      emails: List.unmodifiable(request.emails),
    );
    return _compose(
      directory,
      (profile) => profile.saveContact(request: frozen),
      isCurrent: isCurrent,
    );
  }

  Future<void> deleteContact({
    required String directory,
    required ContactSnapshot expected,
    required bool suppressAddresses,
    required bool Function() isCurrent,
  }) {
    final frozen = _frozenContact(expected);
    return _compose(
      directory,
      (profile) => profile.deleteContact(
        expected: frozen,
        suppressAddresses: suppressAddresses,
      ),
      isCurrent: isCurrent,
    );
  }

  Future<ContactSnapshot> setContactFavorite({
    required String directory,
    required ContactSnapshot expected,
    required bool isFavorite,
    required bool Function() isCurrent,
  }) {
    final frozen = _frozenContact(expected);
    return _compose(
      directory,
      (profile) =>
          profile.setContactFavorite(expected: frozen, isFavorite: isFavorite),
      isCurrent: isCurrent,
    );
  }

  Future<List<RecipientSuggestion>> searchContactSuggestions({
    required String directory,
    required String accountId,
    required String query,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) =>
        profile.searchContactSuggestions(accountId: accountId, query: query),
    isCurrent: isCurrent,
  );

  Future<void> suppressContactSuggestion({
    required String directory,
    required String accountId,
    required String address,
    required bool Function() isCurrent,
  }) => _compose(
    directory,
    (profile) => profile.suppressContactSuggestion(
      accountId: accountId,
      address: address,
    ),
    isCurrent: isCurrent,
  );

  Future<void> _withCurrentAuthorizedProfile(
    String profileDirectory,
    Future<void> Function(WritableMailProfile) check,
  ) {
    final generation = _generation;
    return _withAuthorizedProfile(profileDirectory, (profile) async {
      await check(profile);
      if (_disposed || generation != _generation) {
        throw StateError('The editing session is no longer active');
      }
    });
  }

  Future<void> _withAuthorizedProfile(
    String profileDirectory,
    Future<void> Function(WritableMailProfile) check,
  ) async {
    final profile = _profile;
    final generation = _generation;
    if (_disposed || profile == null || _editingPaused) {
      throw StateError(
        'Profile editing is unavailable; resume the app and retry',
      );
    }
    if (profileDirectory != _directory || await loadDirectory() != _directory) {
      close();
      throw StateError('The profile changed; authorize editing again');
    }
    if (_disposed || generation != _generation || _editingPaused) {
      throw StateError('The editing session is no longer active');
    }
    _activeWrites++;
    try {
      await check(profile);
    } finally {
      _activeWrites--;
      _drainRetired();
    }
  }

  Future<AccountSummary> signInOAuth({
    String? reconnectAccountId,
    required String directory,
    required OAuthProvider provider,
    required String displayName,
    required String accountLabel,
    required AccountProxyPolicy proxyPolicy,
    String? proxyHost,
    int? proxyPort,
    required bool Function() isCurrent,
  }) async {
    if (_oauthRequestId != null) throw StateError('A sign-in is already open');
    final generation = _generation;
    final requestId = '$generation:${++_oauthRequestSequence}';
    _oauthRequestId = requestId;
    AccountSummary? result;
    OAuthSignInTicket? ticket;
    bool current() =>
        !_disposed &&
        generation == _generation &&
        _oauthRequestId == requestId &&
        isCurrent();
    try {
      await _withAuthorizedProfile(directory, (profile) async {
        if (!current()) throw StateError('The account selection changed');
        final launch = await profile.beginOauthSignIn(
          provider: provider,
          displayName: displayName,
          accountLabel: accountLabel,
          proxyPolicy: proxyPolicy,
          proxyHost: proxyHost,
          proxyPort: proxyPort,
        );
        ticket = launch.ticket;
        if (!current()) throw StateError('The editing session changed');
        _oauthSignInTicket = ticket;
        final callback = await oauthBrowser.authorize(launch, requestId);
        if (!current()) throw StateError('Sign-in was cancelled');
        if (await loadDirectory() != directory) {
          close();
          throw StateError('The profile changed');
        }
        if (!current()) throw StateError('Sign-in was cancelled');
        if (_editingPaused || !authorized) throw StateError('Resume and unlock the editing session to finish sign-in');
        final account = await profile.finishOauthSignIn(
          reconnectAccountId: reconnectAccountId,
          ticket: ticket!,
          callbackUrl: callback,
        );
        if (account.provider != provider.name || account.id.isEmpty) {
          throw StateError('The returned account does not match the provider');
        }
        result = account;
      });
      if (!_disposed && generation == _generation && result != null) {
        notifyListeners();
      }
      if (!current() || result == null) {
        throw StateError('The editing session changed');
      }
      return result!;
    } finally {
      try {
        await ticket?.cancel();
      } catch (_) {}
      try {
        await oauthBrowser.cancel(requestId);
      } catch (_) {}
      if (_oauthRequestId == requestId) {
        _oauthRequestId = null;
        _oauthSignInTicket = null;
      }
    }
  }

  Future<void> cancelOAuthSignIn() async {
    final requestId = _oauthRequestId;
    final ticket = _oauthSignInTicket;
    _oauthRequestId = null;
    _oauthSignInTicket = null;
    if (ticket != null) {
      try {
        await ticket.cancel();
      } catch (_) {}
    }
    if (requestId != null) {
      try {
        await oauthBrowser.cancel(requestId);
      } catch (_) {}
    }
  }

  Future<AccountSummary> updateAccountNames({
    required String profileDirectory,
    required String accountId,
    required String displayName,
    required String accountLabel,
  }) async {
    final profile = _profile;
    final generation = _generation;
    if (_disposed || profile == null || _editingPaused) {
      throw StateError(
        'Profile editing is unavailable; resume the app and retry',
      );
    }
    if (profileDirectory != _directory || await loadDirectory() != _directory) {
      close();
      throw StateError('The profile changed; authorize editing again');
    }
    if (_disposed || generation != _generation) {
      throw StateError('The editing session is no longer active');
    }
    _activeWrites++;
    try {
      final result = await profile.updateAccountNames(
        accountId: accountId,
        displayName: displayName,
        accountLabel: accountLabel,
      );
      if (result.id != accountId) throw StateError('Account scope changed');
      if (!_disposed && generation == _generation) notifyListeners();
      return result;
    } finally {
      _activeWrites--;
      _drainRetired();
    }
  }

  Future<AccountIdentityPreview> previewOauthIdentity({
    required String profileDirectory,
    required String accountId,
    required String expectedEmail,
    required String provider,
    required bool Function() isCurrent,
  }) async {
    try {
      return await _accountSettings(profileDirectory, isCurrent, (
        profile,
      ) async {
        if (!['gmail', 'outlook'].contains(provider)) {
          throw StateError('Unsupported mailbox');
        }
        final preview = await profile.previewOauthIdentity(
          accountId: accountId,
        );
        if (preview.accountId != accountId ||
            preview.previousEmail != expectedEmail ||
            !preview.subject.startsWith('$provider:') ||
            preview.email.isEmpty) {
          throw StateError('Account scope changed');
        }
        return preview;
      });
    } catch (_) {
      throw StateError(
        'Mailbox verification failed. Check authorization and retry.',
      );
    }
  }

  Future<AccountSummary> applyOauthIdentity({
    required String profileDirectory,
    required AccountIdentityPreview preview,
    required String provider,
    required bool Function() isCurrent,
  }) async {
    try {
      final saved = await _accountSettings(profileDirectory, isCurrent, (
        profile,
      ) async {
        if (!['gmail', 'outlook'].contains(provider) ||
            !preview.subject.startsWith('$provider:')) {
          throw StateError('Unsupported mailbox');
        }
        final saved = await profile.applyOauthIdentity(preview: preview);
        if (saved.id != preview.accountId ||
            saved.email != preview.email ||
            saved.provider != provider) {
          throw StateError('Account scope changed');
        }
        return saved;
      });
      notifyListeners();
      return saved;
    } catch (_) {
      throw StateError(
        'Mailbox details could not be saved. Verify the mailbox again.',
      );
    }
  }

  Future<AccountSummary> updateAccountColor({
    required String profileDirectory,
    required String accountId,
    required String expectedEmail,
    required String? expectedColor,
    required String color,
    required bool Function() isCurrent,
  }) async {
    final generation = _generation;
    try {
      final result = await _accountSettings(profileDirectory, isCurrent, (
        profile,
      ) async {
        final saved = await profile.updateAccountColor(
          accountId: accountId,
          expectedEmail: expectedEmail,
          expectedColor: expectedColor,
          color: color,
        );
        if (saved.id != accountId ||
            saved.email != expectedEmail ||
            saved.color != color) {
          throw StateError('Account scope changed');
        }
        return saved;
      });
      if (_disposed || generation != _generation || !isCurrent()) {
        throw StateError('The account settings changed');
      }
      notifyListeners();
      return result;
    } catch (_) {
      throw StateError(
        'Account color could not be saved. Refresh the accounts and retry.',
      );
    }
  }

  Future<void> deleteAccount({
    required String profileDirectory,
    required String accountId,
    required String expectedEmail,
    required bool Function() isCurrent,
  }) async {
    final generation = _generation;
    var resumeForegroundSync = false;
    int? pausedGeneration;
    try {
      final unreadCount = await _accountSettings(profileDirectory, isCurrent, (
        profile,
      ) async {
        resumeForegroundSync = _foregroundSyncEnabled;
        if (resumeForegroundSync) {
          _foregroundGeneration++;
          _foregroundTimer?.cancel();
          _foregroundTimer = null;
          for (final run in _syncWorkers.values.toList()) {
            _requestWorkerStop(run);
          }
        }
        pausedGeneration = _foregroundGeneration;
        _notificationGeneration++;
        return profile.deleteAccount(
          accountId: accountId,
          expectedEmail: expectedEmail,
        );
      });
      if (unreadCount != null) unawaited(_badge(unreadCount));
      notifyListeners();
      unawaited(retry());
    } catch (_) {
      throw StateError(
        'The account could not be removed. Refresh the account list and retry.',
      );
    } finally {
      if (resumeForegroundSync &&
          authorized &&
          generation == _generation &&
          pausedGeneration == _foregroundGeneration) {
        if (_foregroundSyncEnabled) _scheduleForegroundSync();
      }
    }
  }

  Future<MailArchiveUpdate> archiveOrRestore({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    final profile = _profile;
    final generation = _generation;
    if (_disposed || profile == null || _editingPaused) {
      throw StateError(
        'Profile editing is unavailable; resume the app and retry',
      );
    }
    if (await loadDirectory() != _directory) {
      close();
      throw StateError('The profile changed; authorize editing again');
    }
    if (_disposed || generation != _generation) {
      throw StateError('The editing session is no longer active');
    }
    _activeWrites++;
    try {
      final result = await profile.archiveOrRestoreMessage(
        accountId: accountId,
        folderId: folderId,
        messageId: messageId,
      );
      if (!_disposed && generation == _generation) {
        unawaited(_badge(result.unreadCount));
        notifyListeners();
      }
      return result;
    } finally {
      _activeWrites--;
      _drainRetired();
      if (!_disposed && generation == _generation) unawaited(retry());
    }
  }

  Future<MailLifecycleUpdate> delete({
    required String accountId,
    String? folderId,
    required String messageId,
  }) => _lifecycle(
    call: (profile) => profile.deleteMessage(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
    ),
  );

  Future<MailLifecycleUpdate> move({
    required String accountId,
    String? folderId,
    required String messageId,
    required String targetFolderId,
  }) => _lifecycle(
    call: (profile) => profile.moveToFolder(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      targetFolderId: targetFolderId,
    ),
  );

  Future<MailLifecycleUpdate> restore({
    required String accountId,
    String? folderId,
    required String messageId,
  }) => _lifecycle(
    call: (profile) => profile.restoreMessage(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
    ),
  );

  Future<MailLifecycleUpdate> _lifecycle({
    required Future<MailLifecycleUpdate> Function(WritableMailProfile) call,
  }) async {
    final profile = _profile;
    final generation = _generation;
    if (_disposed || profile == null || _editingPaused) {
      throw StateError(
        'Profile editing is unavailable; resume the app and retry',
      );
    }
    if (await loadDirectory() != _directory) {
      close();
      throw StateError('The profile changed; authorize editing again');
    }
    if (_disposed || generation != _generation) {
      throw StateError('The editing session is no longer active');
    }
    _activeWrites++;
    try {
      final result = await call(profile);
      if (!_disposed && generation == _generation) {
        unawaited(_badge(result.unreadCount));
        notifyListeners();
      }
      return result;
    } finally {
      _activeWrites--;
      _drainRetired();
      if (!_disposed && generation == _generation) unawaited(retry());
    }
  }

  Future<void> retry() async {
    final profile = _profile;
    final generation = _generation;
    if (_disposed ||
        profile == null ||
        _editingPaused ||
        _retrying ||
        _activeWrites > 0) {
      return;
    }
    _retrying = true;
    try {
      if (await loadDirectory() != _directory) {
        close();
        return;
      }
      if (_disposed || generation != _generation) return;
      final result = await profile.retryMessageFlags();
      if (_disposed || generation != _generation) return;
      final woken = await profile.wakeDueSnoozes();
      if (_disposed || generation != _generation) return;
      final statusChanged =
          _retryFailed ||
          _pendingCount != result.pendingCount ||
          _failedCount != result.failedCount;
      _retryFailed = false;
      _pendingCount = result.pendingCount;
      _failedCount = result.failedCount;
      unawaited(_badge(result.unreadCount));
      if (result.changed || statusChanged || woken > 0) notifyListeners();
    } catch (_) {
      if (!_disposed && generation == _generation && !_retryFailed) {
        _retryFailed = true;
        notifyListeners();
      }
    } finally {
      _retrying = false;
      _drainRetired();
    }
  }

  /// 直接从资料库读未读数刷新应用角标（2026-12-08）。
  ///
  /// 之前角标只在同步完成或邮件状态变更后更新，启动时若同步还没跑完，
  /// Dock/启动台角标会一直是空的。
  Future<void> refreshBadge({String? readOnlyDirectory}) async {
    if (!_native || _disposed) return;
    final fromReadOnly = Platform.isIOS && readOnlyDirectory != null;
    final directory = fromReadOnly ? readOnlyDirectory : _directory;
    if (directory == null || (!fromReadOnly && !authorized)) return;
    try {
      if (fromReadOnly && await loadDirectory() != directory) return;
      final counts = await loadProfileUnreadCounts(
        directory: directory,
        accountId: null,
      );
      if (_disposed ||
          (fromReadOnly ? await loadDirectory() != directory : directory != _directory)) {
        return;
      }
      var total = 0;
      for (final value in counts.accounts.values) {
        total += value;
      }
      await _badge(total);
    } catch (_) {
      // Badge reconciliation must not affect mail delivery.
    }
  }

  Future<void> _badge(int count) async {
    if (!_native || _disposed) return;
    try {
      await channel.invokeMethod<void>('setUnreadCount', count);
    } catch (_) {
      // Badge permission must not turn a completed mail write into a retry.
    }
  }

  Future<bool?> _readNotificationChoice(int generation, String directory) async {
    final epoch = _notificationChoiceEpoch;
    final stored = await modePreferences?.loadNotificationsPreference(directory).catchError((Object _) => null);
    if (!_disposed && generation == _generation && epoch == _notificationChoiceEpoch) {
      _notificationWanted = stored;
      notifyListeners();
    }
    return stored;
  }

  Future<void> _restoreNotificationsPreference(
    int generation,
    String directory,
    bool autoStartSync,
  ) async {
    final preferences = modePreferences;
    if (preferences == null) return;
    try {
      // 从未做过选择时默认开启（2026-12-08）：新邮件要能收到通知；
      // 用户在设置里关掉后偏好会落盘，之后尊重该选择。
      final epoch = _notificationChoiceEpoch;
      final stored = await _readNotificationChoice(generation, directory);
      if (epoch != _notificationChoiceEpoch) return;
      final enabled = stored ?? autoStartSync;
      if (!enabled || _disposed || generation != _generation || !authorized) {
        return;
      }
      await _setNotificationsEnabled(true, userInitiated: false);
    } catch (_) {
      // Notification restore is best-effort; sync already recovered.
    }
  }

  Future<void> _release(String directory) async {
    if (!_native) return;
    try {
      await channel.invokeMethod<void>('releaseProfileEditing', {
        'profileDirectory': directory,
      });
    } catch (_) {
      // The native process also releases the security scope when it terminates.
    }
  }

  void close() {
    unawaited(cancelOAuthSignIn());
    _autoBackupGeneration++;
    _autoBackupEnabled = false;
    _autoBackupFailed = false;
    _autoBackupTimer?.cancel();
    _autoBackupTimer = null;
    _notificationChoiceEpoch++;
    _notificationWanted = null;
    _notificationsEnabled = false;
    _notificationsFailed = false;
    unawaited(_maintenanceScheduling.sync(scheduled: false));
    if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      unawaited(desktopBackgroundMode.setTrayAttention(false));
    }
    _notificationPermission = NotificationPermissionStatus.unknown;
    _notificationGeneration++;
    if (notificationsSupported) {
      unawaited(
        notificationChannel
            .invokeMethod<void>('setEnabled', false)
            .catchError((Object _) {}),
      );
    }
    _foregroundSyncEnabled = false;
    _realtimeMode = RealtimeMode.balanced;
    _syncModePreferenceStatus = SyncModePreferenceStatus.ready;
    _updateNetworkObservation();
    _updateProviderPushObservation();
    for (final run in _syncWorkers.values.toList()) {
      _requestWorkerStop(run);
    }
    _notifyBackupStatus();
    _foregroundSyncFailed = false;
    _foregroundGeneration++;
    _foregroundTimer?.cancel();
    _foregroundTimer = null;
    _generation++;
    _timer?.cancel();
    _timer = null;
    final directory = _directory;
    _directory = null;
    _pendingCount = null;
    _failedCount = null;
    _retryFailed = false;
    final profile = _profile;
    _profile = null;
    _editingPaused = false;
    _updateLifecycleObservation();
    if (profile != null) _retired.add((profile: profile, directory: directory));
    _drainRetired();
    if (!_disposed) notifyListeners();
  }

  void _drainRetired() {
    if (_activeWrites > 0 || _retrying || _retainedSyncWorkers > 0) return;
    for (final retired in _retired) {
      retired.profile.dispose();
      final directory = retired.directory;
      if (directory != null) {
        _releasing = _releasing.then((_) => _release(directory));
      }
    }
    _retired.clear();
  }

  @override
  void dispose() {
    _disposed = true;
    close();
    _backupStatus.dispose();
    super.dispose();
  }
}
