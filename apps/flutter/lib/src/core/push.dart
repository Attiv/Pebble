/// Mobile push registration, relay watch synchronization,
/// watch discovery/cleanup and foreground recovery; port of
/// crates/pebble-mail/src/session/push.rs with its
/// watch_discovery.rs and watch_cleanup.rs submodules.
/// Deviations: package:http follows redirects (the Rust client
/// refuses them; watch bodies carry credentials, so a relay
/// redirect remains a known residual risk until the host HTTP
/// stack can pin no-redirect), and response size caps are
/// enforced after download rather than while streaming.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'connector.dart';
import 'credential_changes.dart';
import 'credential_store.dart';
import 'models.dart';
import 'oauth.dart';
import 'pebble_crypto.dart';
import 'raw_message.dart';
import 'store_write.dart';
import 'thread.dart';

const pushConfigKey = 'mobile_push_config_v1';
const defaultPushServerUrl = 'https://pebble-push.vitta.eu.org';
const watchReconcileIntervalSecs = 6 * 60 * 60;
const pushCleanupKey = 'pending_push_watch_cleanup_v1';

class PushException implements Exception {
  PushException(this.message);
  final String message;
  @override
  String toString() => message;
}

PushException _networkError() =>
    PushException('Push server operation failed; retry or reload settings');

class PushSettings {
  const PushSettings({
    required this.enabled,
    required this.serverUrl,
    required this.deviceId,
    required this.platform,
    required this.registered,
    required this.hasPushToken,
    required this.lastSyncedAt,
  });

  final bool enabled;
  final String serverUrl;
  final String deviceId;
  final String? platform;
  final bool registered;
  final bool hasPushToken;
  final int? lastSyncedAt;

  @override
  bool operator ==(Object other) =>
      other is PushSettings &&
      enabled == other.enabled &&
      serverUrl == other.serverUrl &&
      deviceId == other.deviceId &&
      platform == other.platform &&
      registered == other.registered &&
      hasPushToken == other.hasPushToken &&
      lastSyncedAt == other.lastSyncedAt;

  @override
  int get hashCode => Object.hash(
      enabled, serverUrl, deviceId, platform, registered, hasPushToken, lastSyncedAt);
}

class PushWatchSync {
  const PushWatchSync({required this.syncedCount, required this.failedCount});
  final int syncedCount;
  final int failedCount;
}

class WatchInventoryScan {
  WatchInventoryScan({required this.after, required this.discoverNext});
  String? after;
  bool discoverNext;

  Map<String, dynamic> toJson() => {'after': after, 'discover_next': discoverNext};

  static WatchInventoryScan fromJson(Map<String, dynamic> json) =>
      WatchInventoryScan(
        after: json['after'] as String?,
        discoverNext: json['discover_next'] == true,
      );
}

class StoredPushConfig {
  StoredPushConfig({
    required this.enabled,
    required this.serverUrl,
    required this.deviceId,
    this.deviceSecret,
    this.platform,
    this.pushToken,
    this.bundleId,
    this.lastSyncedAt,
    this.watchInventoryScan,
    this.watchSyncConsented = false,
    this.watchSyncPending,
    this.watchSyncStartedAt,
    List<String>? quarantinedWatchIds,
  }) : quarantinedWatchIds = quarantinedWatchIds ?? [];

  factory StoredPushConfig.fresh() => StoredPushConfig(
        enabled: false,
        serverUrl: defaultPushServerUrl,
        deviceId: newId(),
      );

  bool enabled;
  String serverUrl;
  String deviceId;
  String? deviceSecret;
  String? platform;
  String? pushToken;
  String? bundleId;
  int? lastSyncedAt;
  WatchInventoryScan? watchInventoryScan;
  bool watchSyncConsented;
  List<String>? watchSyncPending;
  int? watchSyncStartedAt;
  List<String> quarantinedWatchIds;

  PushSettings toSettings() => PushSettings(
        enabled: enabled,
        serverUrl: serverUrl,
        deviceId: deviceId,
        platform: platform,
        registered: deviceSecret != null,
        hasPushToken: pushToken != null && pushToken!.trim().isNotEmpty,
        lastSyncedAt: lastSyncedAt,
      );

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'server_url': serverUrl,
        'device_id': deviceId,
        if (deviceSecret != null) 'device_secret': deviceSecret,
        if (platform != null) 'platform': platform,
        if (pushToken != null) 'push_token': pushToken,
        if (bundleId != null) 'bundle_id': bundleId,
        if (lastSyncedAt != null) 'last_synced_at': lastSyncedAt,
        if (watchInventoryScan != null)
          'watch_inventory_scan': watchInventoryScan!.toJson(),
        'watch_sync_consented': watchSyncConsented,
        if (watchSyncPending != null) 'watch_sync_pending': watchSyncPending,
        if (watchSyncStartedAt != null)
          'watch_sync_started_at': watchSyncStartedAt,
        if (quarantinedWatchIds.isNotEmpty)
          'quarantined_watch_ids': quarantinedWatchIds,
      };

  static StoredPushConfig fromJson(Map<String, dynamic> json) {
    final scan = json['watch_inventory_scan'];
    return StoredPushConfig(
      enabled: json['enabled'] == true,
      serverUrl: json['server_url'] as String,
      deviceId: json['device_id'] as String,
      deviceSecret: json['device_secret'] as String?,
      platform: json['platform'] as String?,
      pushToken: json['push_token'] as String?,
      bundleId: json['bundle_id'] as String?,
      lastSyncedAt: (json['last_synced_at'] as num?)?.toInt(),
      watchInventoryScan: scan is Map<String, dynamic>
          ? WatchInventoryScan.fromJson(scan)
          : null,
      watchSyncConsented: json['watch_sync_consented'] == true,
      watchSyncPending: (json['watch_sync_pending'] as List?)
          ?.whereType<String>()
          .toList(),
      watchSyncStartedAt: (json['watch_sync_started_at'] as num?)?.toInt(),
      quarantinedWatchIds:
          (json['quarantined_watch_ids'] as List?)?.whereType<String>().toList(),
    );
  }
}

bool _isControl(int r) => r < 0x20 || r == 0x7f;

String validatePushServerUrl(String raw) {
  var trimmed = raw.trim();
  while (trimmed.endsWith('/')) {
    trimmed = trimmed.substring(0, trimmed.length - 1);
  }
  final Uri url;
  try {
    url = Uri.parse(trimmed);
  } catch (_) {
    throw MailValidationError('Invalid push server URL');
  }
  final local = const {'127.0.0.1', 'localhost', '10.0.2.2', '::1'}
      .contains(url.host);
  final valid = trimmed.length <= 2048 &&
      url.host.isNotEmpty &&
      (url.scheme == 'https' || (url.scheme == 'http' && local)) &&
      url.userInfo.isEmpty &&
      !url.hasQuery &&
      url.fragment.isEmpty &&
      !trimmed.runes.any((r) => _isControl(r) || r == 0x20);
  if (!valid) {
    throw MailValidationError('Push server URL must use HTTPS');
  }
  return trimmed;
}

Uri endpointForServer(String serverUrl, List<String> path) {
  final base = Uri.parse(validatePushServerUrl(serverUrl));
  final segments = [
    ...base.pathSegments.where((s) => s.isNotEmpty),
    ...path,
  ];
  return base.replace(pathSegments: segments, queryParameters: null);
}

/// deletable_id (watch_discovery.rs).
bool deletableWatchId(String id) =>
    id.isNotEmpty &&
    id.length <= 512 &&
    id != '.' &&
    id != '..' &&
    !id.runes.any((r) => _isControl(r) || r == 0x20 || r == 0x09 || r == 0x0a || r == 0x0d);

bool _validCursor(String id) =>
    id.isNotEmpty && id.length <= 512 && !id.runes.any(_isControl);

bool _malformedId(String id) => id.length > 512 || id.runes.any(_isControl);

/// validate_page (watch_discovery.rs): pages are strictly
/// increasing, bounded, and the cursor must be the last ID.
void validateInventoryPage(List<String> accountIds, String? nextAfter, String? after) {
  PushException error() => PushException('Relay watch discovery remains pending');
  if (accountIds.length > 64) throw error();
  String? previous = after;
  for (final id in accountIds) {
    if (_malformedId(id) || (previous != null && id.compareTo(previous) <= 0)) {
      throw error();
    }
    previous = id;
  }
  if (nextAfter != null && (accountIds.isEmpty || accountIds.last != nextAfter)) {
    throw error();
  }
}

class WatchCleanup {
  const WatchCleanup({
    required this.serverUrl,
    required this.deviceId,
    required this.deviceSecret,
    required this.accountId,
  });

  final String serverUrl;
  final String deviceId;
  final String deviceSecret;
  final String accountId;

  Map<String, dynamic> toJson() => {
        'server_url': serverUrl,
        'device_id': deviceId,
        'device_secret': deviceSecret,
        'account_id': accountId,
      };

  static WatchCleanup fromJson(Map<String, dynamic> json) => WatchCleanup(
        serverUrl: json['server_url'] as String,
        deviceId: json['device_id'] as String,
        deviceSecret: json['device_secret'] as String,
        accountId: json['account_id'] as String,
      );

  bool sameWatch(WatchCleanup other) =>
      serverUrl == other.serverUrl &&
      deviceId == other.deviceId &&
      accountId == other.accountId;

  void validate() {
    validatePushServerUrl(serverUrl);
    if (!_validAtom(deviceId, 512) ||
        deviceId.contains(':') ||
        !_validAtom(deviceSecret, 4096) ||
        !_validAtom(accountId, 512)) {
      throw _invalidCleanup();
    }
  }
}

bool _validAtom(String value, int max) =>
    value.isNotEmpty &&
    value.length <= max &&
    !value.runes.any((r) => _isControl(r) || r == 0x20);

MailValidationError _invalidCleanup() => MailValidationError(
    'Push watch cleanup is unavailable; retain the account and retry');

class PushService {
  PushService({
    required this.store,
    required this.creds,
    required this.crypto,
    required this.oauth,
    required this.configFor,
    http.Client? client,
    this.onSearchRefresh,
  }) : _client = client ?? http.Client();

  final PebbleStoreWriter store;
  final CredentialStore creds;
  final PebbleCrypto crypto;
  final OAuthService oauth;
  final OAuthConfigLoader configFor;
  final http.Client _client;
  final void Function()? onSearchRefresh;

  int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Future<StoredPushConfig> _loadConfig() async {
    final bytes = await creds.loadSecureUserData(pushConfigKey);
    if (bytes == null) return StoredPushConfig.fresh();
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map<String, dynamic>) {
        return StoredPushConfig.fromJson(decoded);
      }
      throw const FormatException('not an object');
    } catch (_) {
      throw StateError('Invalid stored push configuration');
    }
  }

  Future<void> _saveConfig(StoredPushConfig config) async {
    try {
      await creds.storeSecureUserData(
        pushConfigKey,
        utf8.encode(jsonEncode(config.toJson())),
      );
    } catch (_) {
      throw StateError('Push settings could not be saved');
    }
  }

  void _checkExpected(StoredPushConfig config, PushSettings expected) {
    if (config.toSettings() != expected) {
      throw MailValidationError('Push settings changed; reload and retry');
    }
  }

  Map<String, String> _headers(StoredPushConfig config) => {
        'User-Agent': 'Pebble-Mobile/0.1',
        if (config.deviceSecret != null)
          'Authorization': 'Bearer ${config.deviceId}:${config.deviceSecret}',
      };

  Future<http.Response> _send(Future<http.Response> request, int cap) async {
    final http.Response response;
    try {
      response = await request.timeout(const Duration(seconds: 15));
    } catch (_) {
      throw _networkError();
    }
    if (response.bodyBytes.length > cap) throw _networkError();
    return response;
  }

  // -------------------------------------------------------------------------
  // Settings and registration

  Future<PushSettings> pushSettings() async {
    final config = await _loadConfig();
    // A default device ID must survive the next snapshot-checked
    // write.
    await _saveConfig(config);
    return config.toSettings();
  }

  Future<int> quarantinedPushWatchCount() async {
    final config = await _loadConfig();
    return config.quarantinedWatchIds.length;
  }

  Future<void> forgetQuarantinedPushWatches() async {
    final config = await _loadConfig();
    config.quarantinedWatchIds = [];
    await _saveConfig(config);
  }

  Future<PushSettings> savePushSettings(
    PushSettings expected,
    bool enabled,
    String serverUrl,
  ) async {
    final validated = validatePushServerUrl(serverUrl);
    final config = await _loadConfig();
    _checkExpected(config, expected);
    if (config.serverUrl != validated) {
      config.deviceSecret = null;
      config.lastSyncedAt = null;
      config.watchInventoryScan = null;
      config.watchSyncConsented = false;
      config.watchSyncPending = null;
      config.watchSyncStartedAt = null;
    }
    config.enabled = enabled;
    if (!enabled) {
      config.watchSyncConsented = false;
      config.watchSyncPending = null;
      config.watchSyncStartedAt = null;
    }
    config.serverUrl = validated;
    await _saveConfig(config);
    return config.toSettings();
  }

  Future<String> _registerRequest(
    StoredPushConfig config,
    String platform,
    String pushToken,
    String bundleId,
  ) async {
    final response = await _send(
      _client.post(
        endpointForServer(config.serverUrl, const ['v1', 'devices', 'register']),
        headers: {..._headers(config), 'Content-Type': 'application/json'},
        body: jsonEncode({
          'device_id': config.deviceId,
          'platform': platform,
          'push_token': pushToken,
          'bundle_id': bundleId,
        }),
      ),
      16 * 1024,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _networkError();
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (_) {
      throw _networkError();
    }
    final secret = decoded is Map<String, dynamic>
        ? decoded['device_secret']
        : null;
    if (secret is! String ||
        secret.isEmpty ||
        secret.length > 4096 ||
        secret.runes.any((r) => _isControl(r) || r == 0x20)) {
      throw _networkError();
    }
    return secret;
  }

  /// No OAuth token ever leaves the phone: the relay independently obtains a metadata-only grant.
  Future<Map<String,String>> gmailRelayConnection(PushSettings expected,String accountId,String operation,
      {String? flow,String? code}) async {
    if(!{'start','status','finish','remove'}.contains(operation) || !deletableWatchId(accountId)){
      throw MailValidationError('Invalid Gmail connection');
    }
    final c=await _loadConfig();_checkExpected(c,expected);
    final account=store.getFullAccount(accountId);
    if(!c.enabled || c.deviceSecret==null || account==null || account.provider!='gmail'){
      throw MailValidationError('Register this device first');
    }
    final uri=endpointForServer(c.serverUrl,['v1','gmail','connection',operation]);
    if(uri.scheme!='https'){throw MailValidationError('Gmail monitoring needs HTTPS');}
    final request=http.Request('POST',uri)
      ..followRedirects=false
      ..headers.addAll({..._headers(c),'Content-Type':'application/json'})
      ..body=jsonEncode({'account_id':accountId, if(operation=='start')'address':account.email, if(flow!=null)'flow':flow,if(code!=null)'code':code});
    final result=await _send(_client.send(request).then(http.Response.fromStream),8192);
    if(result.statusCode!=200)throw MailValidationError('Connection unavailable or authorization expired');
    final obj=jsonDecode(result.body); if(obj is! Map)throw MailValidationError('Invalid response');
    if(operation=='start'){
      final url=Uri.tryParse(obj['url'] is String?obj['url'] as String:'');
      final id=obj['flow'];
      if(url==null||url.scheme!='https'||url.host!='accounts.google.com'||url.hasPort||url.userInfo.isNotEmpty||
        url.path!='/o/oauth2/v2/auth'||url.hasFragment||url.queryParametersAll.values.any((v)=>v.length!=1)||
        url.queryParameters['response_type']!='code'||url.queryParameters.containsKey('include_granted_scopes')||
        url.queryParameters['client_id']?.endsWith('.apps.googleusercontent.com')!=true||
        !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(url.queryParameters['state']??'')||
        !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(url.queryParameters['code_challenge']??'')||
        url.queryParameters['redirect_uri']!='${uri.origin}/v1/gmail/oauth/callback'||
        url.queryParameters['scope']!='https://www.googleapis.com/auth/gmail.metadata'||
        url.queryParameters['code_challenge_method']!='S256'||id is! String||!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(id)){
        throw MailValidationError('Untrusted Google authorization');
      }
      return {'flow':id,'url':url.toString()};
    }
    if(obj['enabled'] is! bool)throw MailValidationError('Invalid connection status');
    return {'enabled':obj['enabled']==true?'true':'false'};
  }

  Future<PushSettings> registerPushDevice(
    PushSettings expected,
    String platform,
    String pushToken,
    String bundleId,
  ) async {
    final valid = (platform == 'ios' || platform == 'android') &&
        pushToken.isNotEmpty &&
        pushToken.length <= 4096 &&
        !pushToken.runes.any((r) => _isControl(r) || r == 0x20) &&
        bundleId.isNotEmpty &&
        bundleId.length <= 255 &&
        bundleId.codeUnits.every((c) =>
            (c >= 0x30 && c <= 0x39) ||
            (c >= 0x41 && c <= 0x5a) ||
            (c >= 0x61 && c <= 0x7a) ||
            c == 0x2e ||
            c == 0x2d ||
            c == 0x5f);
    if (!valid) {
      throw MailValidationError('Invalid native push registration');
    }
    final config = await _loadConfig();
    _checkExpected(config, expected);
    if (!config.enabled) {
      throw MailValidationError('Enable and save push settings first');
    }
    config.deviceSecret =
        await _registerRequest(config, platform, pushToken, bundleId);
    config.platform = platform;
    config.pushToken = pushToken;
    config.bundleId = bundleId;
    config.lastSyncedAt = null;
    config.watchSyncPending = null;
    config.watchSyncStartedAt = null;
    await _saveConfig(config);
    return config.toSettings();
  }

  /// renew_unattended_push_token_locked: only an existing
  /// registration is renewed; any failure leaves the stored
  /// registration for the foreground to repair.
  Future<bool> renewUnattendedPushToken(String? platformToken) async {
    final token = platformToken;
    if (token == null ||
        token.isEmpty ||
        token.length > 4096 ||
        token.runes.any((r) => _isControl(r) || r == 0x20)) {
      return false;
    }
    final StoredPushConfig config;
    try {
      config = await _loadConfig();
    } catch (_) {
      return false;
    }
    if (!config.enabled || config.deviceSecret == null) return false;
    final platform = config.platform;
    final bundleId = config.bundleId;
    if (platform == null || bundleId == null) return false;
    if (config.pushToken == token) return false;
    final String secret;
    try {
      secret = await _registerRequest(config, platform, token, bundleId);
    } catch (_) {
      return false;
    }
    config.deviceSecret = secret;
    config.pushToken = token;
    config.lastSyncedAt = null;
    config.watchSyncPending = null;
    config.watchSyncStartedAt = null;
    try {
      await _saveConfig(config);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<PushSettings> unregisterPushDevice(PushSettings expected) async {
    final config = await _loadConfig();
    _checkExpected(config, expected);
    if (config.deviceSecret != null) {
      final response = await _send(
        _client.delete(
          endpointForServer(config.serverUrl, const ['v1', 'devices', 'me']),
          headers: _headers(config),
        ),
        16 * 1024,
      );
      if ((response.statusCode < 200 || response.statusCode >= 300) &&
          response.statusCode != 404) {
        // Keep the secret on failure so remote deletion remains
        // retryable.
        throw _networkError();
      }
      try {
        await forgetRemovedDeviceWatchCleanups(config);
      } catch (_) {}
    }
    final reset = StoredPushConfig(
      enabled: false,
      serverUrl: config.serverUrl,
      deviceId: newId(),
      platform: config.platform,
      bundleId: config.bundleId,
    );
    await _saveConfig(reset);
    return reset.toSettings();
  }

  // -------------------------------------------------------------------------
  // Watch uploads and reconciliation

  Future<void> invalidateConsentedPushWatches() async {
    if (store.getSecureUserDataCiphertext(pushConfigKey) == null) return;
    final config = await _loadConfig();
    if (config.enabled && config.watchSyncConsented && config.deviceSecret != null) {
      // Save before the account write so interruption cannot hide
      // a credential change.
      config.lastSyncedAt = null;
      config.watchSyncPending = null;
      config.watchSyncStartedAt = null;
      await _saveConfig(config);
    }
  }

  Future<PushWatchSync> syncPushWatches(PushSettings expected) async {
    final config = await _loadConfig();
    _checkExpected(config, expected);
    if (!config.enabled || config.deviceSecret == null) {
      throw MailValidationError('Enable push and register this device first');
    }
    // Persist consent before any relay I/O.
    config.watchSyncConsented = true;
    _beginWatchUploads(config);
    await _saveConfig(config);
    await _startWatchInventoryScan(config);
    var synced = 0;
    var failed = 0;
    final count = config.watchSyncPending?.length ?? 0;
    for (var i = 0; i < count; i++) {
      final ok = await _uploadNextPushWatch(config);
      if (ok == true) {
        synced++;
      } else {
        failed++;
      }
    }
    return PushWatchSync(syncedCount: synced, failedCount: failed);
  }

  void _beginWatchUploads(StoredPushConfig config) {
    final ids = store.listAccountIds()..sort();
    config.watchSyncPending = ids;
    config.watchSyncStartedAt = _now();
    config.lastSyncedAt = null;
    _finishProgressIfDone(config);
  }

  /// When the pending list drains, the pass is complete and
  /// lastSyncedAt stamps it. Mutation only; callers save.
  void _finishProgressIfDone(StoredPushConfig config) {
    if (config.watchSyncPending != null && config.watchSyncPending!.isEmpty) {
      config.watchSyncPending = null;
      config.watchSyncStartedAt = null;
      config.lastSyncedAt = _now();
    }
  }

  Future<bool?> _uploadNextPushWatch(StoredPushConfig config) async {
    final pending = config.watchSyncPending;
    if (pending == null || pending.isEmpty) return false;
    final id = pending.first;
    pending.removeAt(0);
    pending.add(id);
    // Rotate durably before credential refresh/network I/O so a
    // timeout yields to other accounts.
    await _saveConfig(config);
    var uploaded = false;
    final account = store.getFullAccount(id);
    if (account != null) {
      await _uploadPushWatch(config, account);
      uploaded = true;
    }
    config.watchSyncPending?.removeWhere((pending) => pending == id);
    _finishProgressIfDone(config);
    await _saveConfig(config);
    return uploaded;
  }

  Future<void> _uploadPushWatch(
    StoredPushConfig config,
    FullAccountRecord account,
  ) async {
    if (!deletableWatchId(account.id)) {
      throw MailValidationError('Invalid mailbox watch identity');
    }
    final secret = config.deviceSecret;
    if (secret == null) throw _networkError();
    Object? watchSecret;
    switch (account.provider) {
      case 'gmail':
        watchSecret = null;
      case 'outlook':
        final auth = await oauth.ensureAuth(
          account.id,
          () => configFor('outlook'),
        );
        watchSecret = {
          'access_token': auth.tokens.accessToken,
          'refresh_token': auth.tokens.refreshToken,
          'expires_at': auth.tokens.expiresAt,
        };
      default:
        final bytes = await creds.loadAccountAuthData(account.id);
        if (bytes == null) {
          throw MailValidationError('Mailbox credentials are unavailable');
        }
        final Object? value;
        try {
          value = jsonDecode(utf8.decode(bytes));
        } catch (_) {
          throw MailValidationError('Invalid mailbox credentials');
        }
        if (account.provider == 'imap') {
          final imap = value is Map<String, dynamic> ? value['imap'] : null;
          if (imap is! Map<String, dynamic>) {
            throw MailValidationError('IMAP credentials are unavailable');
          }
          watchSecret = imap;
        } else {
          watchSecret = value;
        }
    }
    String? cursor;
    if (account.provider == 'gmail' || account.provider == 'outlook') {
      final raw = store.getSyncStateRaw(account.id)?['last_sync_cursor'];
      if (raw is String) cursor = raw;
    }
    final body = <String, dynamic>{
      'provider': account.provider,
      'email': account.email,
      if (cursor != null) 'cursor': cursor,
      if (watchSecret != null) 'watch_secret': watchSecret,
    };
    final response = await _send(
      _client.put(
        endpointForServer(config.serverUrl, ['v1', 'watches', account.id]),
        headers: {..._headers(config), 'Content-Type': 'application/json'},
        body: jsonEncode(body),
      ),
      16 * 1024,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _networkError();
    }
  }

  /// reconcile_consented_push_watches (foreground, bounded).
  Future<void> reconcileConsentedPushWatches() async {
    await reconcileConsentedPushWatchesBounded(
      const Duration(seconds: 5),
      3,
    );
  }

  /// Returns (attempted, synced, failed); attempted is false
  /// when push is disabled, unconsented, unregistered or not
  /// yet due.
  Future<(bool, int, int)> reconcileConsentedPushWatchesBounded(
    Duration timeout,
    int maxUploads,
  ) async {
    final StoredPushConfig config;
    try {
      config = await _loadConfig();
    } catch (_) {
      return (false, 0, 0);
    }
    if (!config.enabled || !config.watchSyncConsented || config.deviceSecret == null) {
      return (false, 0, 0);
    }
    final last = config.lastSyncedAt;
    if (config.watchSyncPending == null &&
        last != null &&
        _now() - last < watchReconcileIntervalSecs) {
      return (false, 0, 0);
    }
    try {
      final result = await _reconcileUploads(config, maxUploads)
          .timeout(timeout);
      return (true, result.$1, result.$2);
    } catch (_) {
      return (true, 0, 0);
    }
  }

  Future<(int, int)> _reconcileUploads(
    StoredPushConfig config,
    int maxUploads,
  ) async {
    final started = config.watchSyncStartedAt;
    if (config.watchSyncPending == null ||
        (started != null && _now() - started >= watchReconcileIntervalSecs)) {
      _beginWatchUploads(config);
      await _saveConfig(config);
    }
    final pendingCount = config.watchSyncPending?.length ?? 0;
    final count = pendingCount < maxUploads ? pendingCount : maxUploads;
    var synced = 0;
    var failed = 0;
    for (var i = 0; i < count; i++) {
      try {
        final ok = await _uploadNextPushWatch(config);
        if (ok == true) {
          synced++;
        } else {
          failed++;
        }
      } catch (_) {
        failed++;
      }
    }
    return (synced, failed);
  }

  // -------------------------------------------------------------------------
  // Watch discovery (watch_discovery.rs)

  Future<void> _startWatchInventoryScan(StoredPushConfig config) async {
    config.watchInventoryScan ??= WatchInventoryScan(after: null, discoverNext: false);
    config.watchInventoryScan!.discoverNext = false;
    await _saveConfig(config);
    try {
      await _watchInventoryPage(config)
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      // Discovery remains pending; mailbox uploads are separate.
    }
  }

  Future<bool> takeWatchInventoryTurn() async {
    if (store.getSecureUserDataCiphertext(pushConfigKey) == null) return false;
    final config = await _loadConfig();
    if (config.deviceSecret == null) {
      if (config.watchInventoryScan != null) {
        config.watchInventoryScan = null;
        await _saveConfig(config);
      }
      return false;
    }
    final scan = config.watchInventoryScan;
    if (scan == null) return false;
    final discover = scan.discoverNext;
    scan.discoverNext = !discover;
    await _saveConfig(config);
    return discover;
  }

  Future<void> resumeWatchInventoryScan() async {
    final config = await _loadConfig();
    await _watchInventoryPage(config);
  }

  Future<void> _watchInventoryPage(StoredPushConfig config) async {
    final scan = config.watchInventoryScan;
    if (scan == null) return;
    final after = scan.after;
    if (after != null && !_validCursor(after)) {
      throw PushException('Relay watch discovery remains pending');
    }
    final secret = config.deviceSecret;
    if (secret == null) {
      throw PushException('Relay watch discovery remains pending');
    }
    var url = endpointForServer(config.serverUrl, const ['v1', 'watches']);
    if (after != null) {
      url = url.replace(queryParameters: {'after': after});
    }
    final response = await _send(_client.get(url, headers: _headers(config)), 64 * 1024);
    if (response.statusCode == 404 || response.statusCode == 405) {
      config.watchInventoryScan = null;
      await _saveConfig(config);
      return;
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw PushException('Relay watch discovery remains pending');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (_) {
      throw PushException('Relay watch discovery remains pending');
    }
    if (decoded is! Map<String, dynamic>) {
      throw PushException('Relay watch discovery remains pending');
    }
    final ids = (decoded['account_ids'] as List?)?.whereType<String>().toList();
    final nextAfter = decoded['next_after'] as String?;
    if (ids == null) {
      throw PushException('Relay watch discovery remains pending');
    }
    validateInventoryPage(ids, nextAfter, after);
    final deletable = <String>[];
    final quarantined = <String>[];
    for (final id in ids) {
      (deletableWatchId(id) ? deletable : quarantined).add(id);
    }
    if (quarantined.isNotEmpty) {
      final merged = [...config.quarantinedWatchIds];
      for (final id in quarantined) {
        if (!merged.contains(id)) merged.add(id);
      }
      if (merged.length > 256) {
        throw PushException('Relay watch discovery remains pending');
      }
      config.quarantinedWatchIds = merged;
    }
    if (await enqueueDiscoveredWatchCleanups(config, deletable)) {
      config.watchInventoryScan = nextAfter == null
          ? null
          : WatchInventoryScan(after: nextAfter, discoverNext: false);
    }
    await _saveConfig(config);
  }

  // -------------------------------------------------------------------------
  // Watch cleanup (watch_cleanup.rs)

  Future<(Uint8List?, List<WatchCleanup>)> _cleanupSnapshot() async {
    final encrypted = store.getSecureUserDataCiphertext(pushCleanupKey);
    if (encrypted == null) return (null, <WatchCleanup>[]);
    if (encrypted.length > 2 * 1024 * 1024 + 1024 ||
        PebbleCrypto.ciphertextNeedsMigration(encrypted)) {
      throw _invalidCleanup();
    }
    final result = await crypto.decryptFor(
      'secure_user_data.value',
      pushCleanupKey,
      encrypted,
    );
    final plaintext = result.plaintext;
    if (plaintext.length > 2 * 1024 * 1024) throw _invalidCleanup();
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(plaintext));
    } catch (_) {
      throw _invalidCleanup();
    }
    if (decoded is! List) throw _invalidCleanup();
    final entries = <WatchCleanup>[];
    for (final entry in decoded) {
      if (entry is! Map<String, dynamic>) throw _invalidCleanup();
      final cleanup = WatchCleanup.fromJson(entry);
      cleanup.validate();
      entries.add(cleanup);
    }
    if (entries.length > 256) throw _invalidCleanup();
    return (encrypted, entries);
  }

  Future<Uint8List> _encryptCleanups(List<WatchCleanup> entries) async {
    final bytes = utf8.encode(jsonEncode([for (final e in entries) e.toJson()]));
    if (entries.length > 256 || bytes.length > 2 * 1024 * 1024) {
      throw _invalidCleanup();
    }
    return crypto.encryptFor('secure_user_data.value', pushCleanupKey, bytes);
  }

  Future<Uint8List> _replaceCleanups(
    Uint8List expected,
    List<WatchCleanup> entries,
  ) async {
    final encrypted = await _encryptCleanups(entries);
    if (!store.compareAndSwapSecureUserData(pushCleanupKey, expected, encrypted)) {
      throw _invalidCleanup();
    }
    return encrypted;
  }

  /// prepare_push_watch_cleanup: the secure write an account
  /// deletion commits atomically with the row removal.
  Future<AccountDeletionSecureWrite?> preparePushWatchCleanup(
    String accountId,
  ) async {
    if (store.getFullAccount(accountId) == null) return null;
    final encryptedConfig = store.getSecureUserDataCiphertext(pushConfigKey);
    if (encryptedConfig == null) return null;
    final result = await crypto.decryptFor(
      'secure_user_data.value',
      pushConfigKey,
      encryptedConfig,
    );
    final StoredPushConfig config;
    try {
      final decoded = jsonDecode(utf8.decode(result.plaintext));
      if (decoded is! Map<String, dynamic>) throw const FormatException();
      config = StoredPushConfig.fromJson(decoded);
    } catch (_) {
      throw _invalidCleanup();
    }
    final secret = config.deviceSecret;
    if (secret == null) return null;
    final entry = WatchCleanup(
      serverUrl: validatePushServerUrl(config.serverUrl),
      deviceId: config.deviceId,
      deviceSecret: secret,
      accountId: accountId,
    );
    entry.validate();
    final (expected, entries) = await _cleanupSnapshot();
    if (entries.any((existing) => existing.sameWatch(entry))) return null;
    final encrypted = await _encryptCleanups([...entries, entry]);
    return AccountDeletionSecureWrite(
      key: pushCleanupKey,
      expected: expected,
      value: encrypted,
    );
  }

  Future<bool> enqueueDiscoveredWatchCleanups(
    StoredPushConfig config,
    List<String> accountIds,
  ) async {
    final secret = config.deviceSecret;
    if (secret == null) throw _invalidCleanup();
    final serverUrl = validatePushServerUrl(config.serverUrl);
    final (expected, entries) = await _cleanupSnapshot();
    final working = [...entries];
    var size = utf8.encode(jsonEncode([for (final e in working) e.toJson()])).length;
    var complete = true;
    for (final accountId in accountIds) {
      if (store.getFullAccount(accountId) != null) continue;
      final entry = WatchCleanup(
        serverUrl: serverUrl,
        deviceId: config.deviceId,
        deviceSecret: secret,
        accountId: accountId,
      );
      entry.validate();
      if (working.any((existing) => existing.sameWatch(entry))) continue;
      final added = utf8.encode(jsonEncode(entry.toJson())).length +
          (working.isEmpty ? 0 : 1);
      if (working.length >= 256 || size + added > 2 * 1024 * 1024) {
        complete = false;
        continue;
      }
      size += added;
      working.add(entry);
    }
    if (working.length != entries.length) {
      if (expected != null) {
        await _replaceCleanups(expected, working);
      } else {
        final encrypted = await _encryptCleanups(working);
        if (!store.insertSecureUserDataIfAbsent(pushCleanupKey, encrypted)) {
          throw _invalidCleanup();
        }
      }
    }
    return complete;
  }

  Future<void> retryPushWatchCleanup() async {
    var discover = false;
    try {
      discover = await takeWatchInventoryTurn();
    } catch (_) {
      discover = false;
    }
    if (discover) {
      try {
        await resumeWatchInventoryScan().timeout(const Duration(seconds: 5));
      } catch (_) {}
      return;
    }
    try {
      await _cleanupPass().timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  Future<void> _cleanupPass() async {
    final (expectedRaw, entriesRaw) = await _cleanupSnapshot();
    final expected = expectedRaw;
    if (expected == null) return;
    final entries = [...entriesRaw];
    final selected = <WatchCleanup>[];
    for (final entry in entries) {
      if (store.getFullAccount(entry.accountId) == null) {
        selected.add(entry);
        if (selected.length == 3) break;
      }
    }
    if (selected.isEmpty) return;
    var currentExpected = expected;
    var failed = false;
    for (final entry in selected) {
      final index = entries.indexWhere((c) => c.sameWatch(entry));
      if (index < 0) throw _invalidCleanup();
      if (index + 1 != entries.length) {
        final queued = entries.removeAt(index);
        entries.add(queued);
        // Rotate durably before I/O so an unreachable relay
        // cannot starve other work.
        currentExpected = await _replaceCleanups(currentExpected, entries);
      }
      final http.Response response;
      try {
        response = await _client
            .delete(
              endpointForServer(entry.serverUrl, ['v1', 'watches', entry.accountId]),
              headers: {
                'User-Agent': 'Pebble-Mobile/0.1',
                'Authorization': 'Bearer ${entry.deviceId}:${entry.deviceSecret}',
              },
            )
            .timeout(const Duration(seconds: 15));
      } catch (_) {
        failed = true;
        continue;
      }
      if ((response.statusCode >= 200 && response.statusCode < 300) ||
          response.statusCode == 404) {
        entries.removeLast();
        currentExpected = await _replaceCleanups(currentExpected, entries);
      } else {
        failed = true;
      }
    }
    if (failed) throw _networkError();
  }

  Future<void> forgetRemovedDeviceWatchCleanups(
    StoredPushConfig config,
  ) async {
    final (expected, entries) = await _cleanupSnapshot();
    if (expected == null) return;
    final server = validatePushServerUrl(config.serverUrl);
    final retained = [
      for (final entry in entries)
        if (entry.serverUrl != server || entry.deviceId != config.deviceId) entry,
    ];
    if (retained.length != entries.length) {
      await _replaceCleanups(expected, retained);
    }
  }

  // -------------------------------------------------------------------------
  // Foreground recovery (push.rs recover_mobile_foreground)

  Future<int> recoverMobileForeground({
    required CredentialChangeDetector detector,
    required int Function() unreadTotal,
  }) async {
    try {
      final changed = await detector.detectExternalCredentialChanges();
      if (changed.isNotEmpty) {
        await invalidateConsentedPushWatches();
      }
    } catch (_) {
      // Periodic reconciliation still applies.
    }
    await retryPushWatchCleanup();
    await reconcileConsentedPushWatches();
    try {
      onSearchRefresh?.call();
    } catch (_) {
      rethrow;
    }
    return unreadTotal();
  }
}
