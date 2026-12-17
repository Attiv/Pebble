/// Portable settings backups and WebDAV auto-backup; port of
/// crates/pebble-mail/src/backup.rs, session/backup.rs and
/// pebble-store/src/cloud_sync.rs. Deviation: the translate
/// config secret passes through an injected codec until the
/// intelligence block (P4) supplies the real config
/// encryption; the default codec is the identity, matching a
/// profile whose stored translate config is plaintext JSON.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'compose.dart';
import 'credential_store.dart';
import 'kanban.dart';
import 'passphrase.dart';
import 'pebble_crypto.dart';
import 'raw_message.dart';
import 'store_write.dart';

const maxBackupSizeBytes = 16 * 1024 * 1024;
const backupSchemaVersion = 3;
const settingsBackupFilename = 'pebble-settings-backup.json';
const autoBackupConfigKey = 'auto-backup-config';
const autoBackupLastRunKey = 'auto-backup-last-run';
const supportedAutoBackupIntervals = [30, 60, 180, 360, 720, 1440];

// ---------------------------------------------------------------------------
// Preview and payload validation (cloud_sync.rs)

class BackupPreview {
  const BackupPreview({
    required this.version,
    required this.exportedAt,
    required this.accountCount,
    required this.ruleCount,
    required this.kanbanCardCount,
    required this.kanbanNoteCount,
    required this.contactCount,
    required this.hasTranslateConfig,
    required this.hasEncryptedSecrets,
    required this.secretAccountCount,
    required this.hasTranslateSecret,
    required this.sizeBytes,
  });

  final int version;
  final int exportedAt;
  final int accountCount;
  final int ruleCount;
  final int kanbanCardCount;
  final int kanbanNoteCount;
  final int contactCount;
  final bool hasTranslateConfig;
  final bool hasEncryptedSecrets;
  final int secretAccountCount;
  final bool hasTranslateSecret;
  final int sizeBytes;
}

void _validateBackupPayloadShape(Uint8List data) {
  var bytes = data;
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    bytes = bytes.sublist(3);
  }
  int? first;
  for (final byte in bytes) {
    if (byte != 0x20 && byte != 0x09 && byte != 0x0a && byte != 0x0d) {
      first = byte;
      break;
    }
  }
  if (first == null) {
    throw MailValidationError(
        'Remote WebDAV backup file is empty. Check that the WebDAV URL points to the same directory used for backup and run a settings backup first.');
  }
  if (first == 0x3c) {
    throw MailValidationError(
        'WebDAV returned a page or directory listing instead of a Pebble settings backup. Check that $settingsBackupFilename exists and that the WebDAV URL points to the backup directory, not a browser share page.');
  }
  if (first != 0x7b) {
    throw MailValidationError(
        'Remote WebDAV file does not look like a Pebble settings backup. Check that $settingsBackupFilename was created by Pebble and that the WebDAV URL points to the backup directory.');
  }
}

Map<String, dynamic> _parseBackup(Uint8List data) {
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(data));
  } catch (error) {
    throw MailValidationError(
        'Backup file is not a valid settings backup: $error');
  }
  if (decoded is! Map<String, dynamic>) {
    throw MailValidationError(
        'Backup file is not a valid settings backup: not an object');
  }
  return decoded;
}

void _validateBackupSchema(Map<String, dynamic> backup) {
  final version = (backup['version'] as num?)?.toInt() ?? 0;
  if (version == 0 || version > backupSchemaVersion) {
    throw MailValidationError(
        'Unsupported backup version $version (this build supports up to $backupSchemaVersion)');
  }
  if (version >= 2 && backup['contacts'] == null) {
    throw MailValidationError(
        'Backup version 2 is missing the required contacts field');
  }
}

BackupPreview previewBackup(Uint8List data) {
  if (data.length > maxBackupSizeBytes) {
    throw MailValidationError(
        'Backup file is too large (${data.length} bytes, max $maxBackupSizeBytes)');
  }
  _validateBackupPayloadShape(data);
  final backup = _parseBackup(data);
  _validateBackupSchema(backup);
  final summary = backup['secret_summary'];
  final translate = backup['translate_config'];
  return BackupPreview(
    version: (backup['version'] as num).toInt(),
    exportedAt: (backup['exported_at'] as num?)?.toInt() ?? 0,
    accountCount: (backup['accounts'] as List?)?.length ?? 0,
    ruleCount: (backup['rules'] as List?)?.length ?? 0,
    kanbanCardCount: (backup['kanban_cards'] as List?)?.length ?? 0,
    kanbanNoteCount: (backup['kanban_context_notes'] as Map?)?.length ?? 0,
    contactCount: (backup['contacts'] as List?)?.length ?? 0,
    hasTranslateConfig: translate is Map<String, dynamic> &&
        (translate['config'] as String? ?? '').isNotEmpty,
    hasEncryptedSecrets: backup['encrypted_secrets'] != null,
    secretAccountCount: summary is Map<String, dynamic>
        ? (summary['account_auth_count'] as num?)?.toInt() ?? 0
        : 0,
    hasTranslateSecret: summary is Map<String, dynamic> &&
        summary['has_translate_config'] == true,
    sizeBytes: data.length,
  );
}

Uint8List serializeBackup(Map<String, dynamic> backup) {
  final json = const JsonEncoder.withIndent('  ').convert(backup);
  final bytes = utf8.encode(json);
  if (bytes.length > maxBackupSizeBytes) {
    throw MailValidationError(
        'Backup file is too large (${bytes.length} bytes, max $maxBackupSizeBytes)');
  }
  return Uint8List.fromList(bytes);
}

// ---------------------------------------------------------------------------
// Secrets (backup.rs)

class NoMailboxLoginToExport implements Exception {
  const NoMailboxLoginToExport();
}

class BackupSecrets {
  BackupSecrets({required this.accountAuth, this.translateConfig});

  final List<Map<String, dynamic>> accountAuth;
  final String? translateConfig;

  bool get isEmpty => accountAuth.isEmpty && translateConfig == null;

  Map<String, dynamic> toJson() => {
        'account_auth': accountAuth,
        if (translateConfig != null) 'translate_config': translateConfig,
      };

  static BackupSecrets fromJson(Map<String, dynamic> json) => BackupSecrets(
        accountAuth: [
          for (final entry
              in (json['account_auth'] as List? ?? const [])
                  .whereType<Map<String, dynamic>>())
            entry,
        ],
        translateConfig: json['translate_config'] as String?,
      );
}

// ---------------------------------------------------------------------------
// Core build/restore (backup.rs)

class BackupCoreService {
  final String? Function()? iosGoogleClient;
  BackupCoreService({
    this.iosGoogleClient,
    required this.store,
    required this.creds,
    required this.crypto,
    Future<String> Function(String storedConfig)? translateDecrypt,
    Future<String> Function(String plainConfig)? translateEncrypt,
  })  : _translateDecrypt = translateDecrypt ?? _identity,
        _translateEncrypt = translateEncrypt ?? _identity;

  static Future<String> _identity(String value) async => value;

  final PebbleStoreWriter store;
  final CredentialStore creds;
  final PebbleCrypto crypto;
  final Future<String> Function(String) _translateDecrypt;
  final Future<String> Function(String) _translateEncrypt;

  Future<BackupSecrets> _collectSecrets() async {
    final accountAuth = <Map<String, dynamic>>[];
    for (final account in store.listFullAccounts()) {
      final decrypted = await creds.loadAccountAuthData(account.id);
      if (decrypted == null) continue;
      final Object? authData;
      try {
        authData = jsonDecode(utf8.decode(decrypted));
      } catch (_) {
        throw StateError('Saved mailbox login settings could not be read');
      }
      accountAuth.add({
        'account_id': account.id,
        'provider': account.provider,
        'auth_data': authData,
      });
    }
    String? translateConfig;
    final stored = store.getTranslateConfig();
    if (stored != null) {
      translateConfig = await _translateDecrypt(stored.config);
    }
    return BackupSecrets(
      accountAuth: accountAuth,
      translateConfig: translateConfig,
    );
  }

  Future<Uint8List> buildBackupData(String? secretPassphrase) async {
    final backup = store.exportSettingsMap();
    backup['kanban_context_notes'] = await loadContextNotes(creds);
    if (secretPassphrase != null) {
      final secrets = await _collectSecrets();
      if (secrets.isEmpty && (backup['accounts'] as List).isNotEmpty) {
        throw const NoMailboxLoginToExport();
      }
      if (!secrets.isEmpty) {
        final encrypted = await encryptWithPassphrase(
          utf8.encode(jsonEncode(secrets.toJson())),
          secretPassphrase,
        );
        backup['secret_summary'] = {
          'account_auth_count': secrets.accountAuth.length,
          'has_translate_config': secrets.translateConfig != null,
        };
        backup['encrypted_secrets'] = encrypted.toJson();
      }
    }
    return serializeBackup(backup);
  }

  bool _accountIsBound(String accountId) {
    if (store.getAuthDataCiphertext(accountId) != null) return true;
    if (store.listFoldersFull(accountId).isNotEmpty) return true;
    if (store.accountHasMessages(accountId)) return true;
    final cursor = store.getSyncStateRaw(accountId)?['last_sync_cursor'];
    return cursor is String && cursor.isNotEmpty;
  }

  Future<void> _validateRestoreTargets(
    Map<String, dynamic> backup,
    BackupSecrets? secrets,
  ) async {
    final ids = <String>{};
    final accounts = (backup['accounts'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
    for (final incoming in accounts) {
      final id = incoming['id'] as String;
      if (!ids.add(id)) {
        throw MailValidationError('Backup contains duplicate mailbox IDs');
      }
      final current = store.getFullAccount(id);
      if (current != null &&
          (current.provider != incoming['provider'] ||
              ((current.provider == 'imap' || current.provider == 'pop3') &&
                  current.email != incoming['email'] &&
                  _accountIsBound(id)))) {
        throw MailValidationError(
            'Restore cannot retarget an existing connected mailbox');
      }
    }
    if (secrets == null) return;
    final authIds = <String>{};
    for (final auth in secrets.accountAuth) {
      final accountId = auth['account_id'] as String;
      final matching = accounts.any((account) =>
          account['id'] == accountId && account['provider'] == auth['provider']);
      if (!matching || !authIds.add(accountId)) {
        throw MailValidationError(
            'Backup credentials do not match its mailbox inventory');
      }
      final current = store.getFullAccount(accountId);
      if (current == null) continue;
      final section = switch (current.provider) {
        'imap' => 'imap',
        'pop3' => 'pop3',
        _ => null,
      };
      if (section == null) continue;
      if (!_accountIsBound(accountId)) continue;
      final raw = await creds.loadAccountAuthData(accountId);
      if (raw == null) {
        throw MailValidationError(
            'Reconnect this mailbox before restoring its credentials');
      }
      final Object? existing;
      try {
        existing = jsonDecode(utf8.decode(raw));
      } catch (_) {
        throw MailValidationError('Existing mailbox identity is unavailable');
      }
      String? field(Object? container, String key) {
        if (container is Map<String, dynamic>) {
          final value = container[key];
          if (value is String) return value;
        }
        return null;
      }

      final existingSection =
          existing is Map<String, dynamic> ? existing[section] : null;
      final newSection = (auth['auth_data'] as Map<String, dynamic>?)?[section];
      final oldHost = field(existingSection, 'host');
      final newHost = field(newSection, 'host');
      final oldUser = field(existingSection, 'username');
      final newUser = field(newSection, 'username');
      final hostOk = oldHost != null &&
          newHost != null &&
          oldHost.isNotEmpty &&
          oldHost.toLowerCase() == newHost.toLowerCase();
      final userOk = oldUser != null &&
          newUser != null &&
          oldUser.isNotEmpty &&
          oldUser == newUser;
      if (!hostOk || !userOk) {
        throw MailValidationError(
            'Restore cannot change a connected mailbox host or login');
      }
    }
  }

  Future<String> restoreBackupData(
    Uint8List data,
    String? secretPassphrase,
  ) async {
    previewBackup(data);
    final backup = _parseBackup(data);
    final hasNotes = backup.containsKey('kanban_context_notes');
    BackupSecrets? secrets;
    final encryptedValue = backup['encrypted_secrets'];
    if (encryptedValue != null) {
      if (secretPassphrase == null) {
        throw MailValidationError(
            'This backup contains encrypted account passwords, OAuth tokens, or API keys. Enter the backup encryption password to restore them.');
      }
      if (encryptedValue is! Map<String, dynamic>) {
        throw MailValidationError(
            'Invalid encrypted backup secret payload: not an object');
      }
      final blob = PassphraseEncryptedBlob.fromJson(encryptedValue);
      final plaintext = await decryptWithPassphrase(blob, secretPassphrase);
      final Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(plaintext));
      } catch (error) {
        throw MailValidationError('Failed to parse backup secrets: $error');
      }
      if (decoded is! Map<String, dynamic>) {
        throw MailValidationError('Failed to parse backup secrets: not an object');
      }
      secrets = BackupSecrets.fromJson(decoded);
    }
    await _validateRestoreTargets(backup, secrets);
    // prepare_restored_private_data
    final secureUserData = <RestoredSecureUserData>[];
    if (hasNotes) {
      final notes = <String, String>{};
      final rawNotes = backup['kanban_context_notes'];
      if (rawNotes is Map<String, dynamic>) {
        for (final entry in rawNotes.entries) {
          if (entry.value is String) notes[entry.key] = entry.value as String;
        }
      }
      secureUserData.add(RestoredSecureUserData(
        key: kanbanContextNotesKey,
        encrypted: await encryptContextNotes(crypto, notes),
      ));
    }
    final authData = <RestoredAuthData>[];
    TranslateConfigRecord? translateRecord;
    if (secrets != null) {
      for (final auth in secrets.accountAuth) {
        final accountId = auth['account_id'] as String;
        // Authorization belongs to the OAuth client that issued it. Older Mac
        // backups lack this binding; restore their inventory, never try their
        // refresh token as the new iOS client or mark it ready to sync.
        if (auth['provider'] == 'gmail' && iosGoogleClient != null) {
          final local = iosGoogleClient!();
          final data = auth['auth_data'];
          if (local == null || data is! Map || data['oauth_client_id'] != local) continue;
        }
        final bytes = utf8.encode(jsonEncode(auth['auth_data']));
        final encrypted = await crypto.encryptFor(
          'accounts.auth_data',
          accountId,
          bytes,
        );
        authData.add(RestoredAuthData(
          accountId: accountId,
          provider: auth['provider'] as String,
          encrypted: encrypted,
        ));
      }
      final secretTranslate = secrets.translateConfig;
      final backupTranslate = backup['translate_config'];
      if (secretTranslate != null && backupTranslate is Map<String, dynamic>) {
        final record = TranslateConfigRecord.fromJson(backupTranslate);
        translateRecord = TranslateConfigRecord(
          id: record.id,
          providerType: record.providerType,
          config: await _translateEncrypt(secretTranslate),
          isEnabled: record.isEnabled,
          createdAt: record.createdAt,
          updatedAt: record.updatedAt,
        );
      }
    }
    store.importSettingsWithPrivateData(
      backup,
      RestoredPrivateData(
        authData: authData,
        secureUserData: secureUserData,
        translateConfig: translateRecord,
      ),
    );
    if (secrets != null) {
      return 'Settings backup restored with saved credentials. Existing OAuth connections and mailboxes with local data were preserved.';
    }
    return 'Settings backup restored. Reconnect accounts to continue syncing.';
  }
}

// ---------------------------------------------------------------------------
// Auto-backup config and WebDAV (backup.rs + session/backup.rs)

class AutoBackupConfig {
  const AutoBackupConfig({
    required this.url,
    required this.username,
    required this.password,
    required this.secretPassphrase,
    required this.intervalMinutes,
    required this.enabled,
  });

  final String url;
  final String username;
  final String password;
  final String? secretPassphrase;
  final int intervalMinutes;
  final bool enabled;

  Map<String, dynamic> toJson() => {
        'url': url,
        'username': username,
        'password': password,
        'secret_passphrase': secretPassphrase,
        'interval_minutes': intervalMinutes,
        'enabled': enabled,
      };

  static AutoBackupConfig fromJson(Map<String, dynamic> json) =>
      AutoBackupConfig(
        url: json['url'] as String,
        username: json['username'] as String,
        password: json['password'] as String,
        secretPassphrase: json['secret_passphrase'] as String?,
        intervalMinutes: (json['interval_minutes'] as num).toInt(),
        enabled: json['enabled'] == true,
      );
}

int autoBackupIntervalSeconds(int intervalMinutes) {
  if (!supportedAutoBackupIntervals.contains(intervalMinutes)) {
    throw StateError('Unsupported auto-backup interval: $intervalMinutes minutes');
  }
  return intervalMinutes * 60;
}

void validateWebdav(String url, String username, String password) {
  final Uri parsed;
  try {
    parsed = Uri.parse(url);
  } catch (_) {
    throw MailValidationError('Use an HTTPS WebDAV directory URL');
  }
  final valid = url.length <= 4096 &&
      parsed.scheme == 'https' &&
      parsed.host.isNotEmpty &&
      parsed.userInfo.isEmpty &&
      !parsed.hasQuery &&
      parsed.fragment.isEmpty &&
      !url.runes.any((r) => r < 0x20 || r == 0x7f) &&
      username.length <= 1024 &&
      !username.runes.any((r) => r < 0x20 || r == 0x7f) &&
      password.length <= 65536;
  if (!valid) {
    throw MailValidationError('Invalid WebDAV directory or credentials');
  }
}

class WebDavClient {
  WebDavClient(String url, this.username, this.password, {http.Client? client})
      : url = url.replaceAll(RegExp(r'/+$'), ''),
        _client = client ?? http.Client() {
    if (!this.url.startsWith('https://')) {
      throw MailValidationError(
          'WebDAV URL must use HTTPS to protect credentials');
    }
  }

  final String url;
  final String username;
  final String password;
  final http.Client _client;

  Map<String, String> get _authHeaders => {
        'Authorization':
            'Basic ${base64Encode(utf8.encode('$username:$password'))}',
      };

  Future<void> testConnection() async {
    final request = http.Request('PROPFIND', Uri.parse(url))
      ..headers.addAll({
        ..._authHeaders,
        'Depth': '0',
        'Content-Type': 'application/xml',
      });
    final http.StreamedResponse response;
    try {
      response = await _client.send(request);
      await response.stream.drain<void>();
    } catch (error) {
      throw SendNetworkError('WebDAV PROPFIND failed: $error');
    }
    final status = response.statusCode;
    if (status == 207 || status == 200) return;
    if (status == 401 || status == 403) {
      throw SendNetworkError('WebDAV authentication failed (HTTP $status)');
    }
    throw SendNetworkError('WebDAV returned unexpected status $status');
  }

  Future<void> upload(String path, List<int> data) async {
    final target = '$url/${path.replaceAll(RegExp(r'^/+'), '')}';
    final http.Response response;
    try {
      response = await _client.put(
        Uri.parse(target),
        headers: {..._authHeaders, 'Content-Type': 'application/json'},
        body: data,
      );
    } catch (error) {
      throw SendNetworkError('WebDAV PUT failed: $error');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw SendNetworkError(
          'WebDAV PUT returned ${response.statusCode}: ${response.body}');
    }
  }

  Future<Uint8List> download(String path) async {
    final target = '$url/${path.replaceAll(RegExp(r'^/+'), '')}';
    final http.Response response;
    try {
      response = await _client.get(Uri.parse(target), headers: _authHeaders);
    } catch (error) {
      throw SendNetworkError('WebDAV GET failed: $error');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw SendNetworkError('WebDAV GET returned ${response.statusCode}');
    }
    if (response.bodyBytes.length > maxBackupSizeBytes) {
      throw MailValidationError(
          'Backup file is too large (${response.bodyBytes.length} bytes, max $maxBackupSizeBytes)');
    }
    return response.bodyBytes;
  }
}

class WebDavRequest {
  const WebDavRequest({required this.url, required this.username, this.password});

  final String url;
  final String username;
  final String? password;
}

class BackupEncryption {
  const BackupEncryption({required this.includeCredentials, this.passphrase});

  final bool includeCredentials;
  final String? passphrase;
}

String? _encryptionPassphrase(BackupEncryption request) {
  if (!request.includeCredentials) return null;
  final passphrase = request.passphrase;
  if (passphrase == null ||
      passphrase.trim().isEmpty ||
      passphrase.length > 65536) {
    throw MailValidationError('Enter a backup encryption password');
  }
  return passphrase;
}

class BackupSessionService {
  BackupSessionService({
    required this.store,
    required this.creds,
    required this.core,
    this.stopAllSyncs,
    http.Client? client,
  }) : _client = client ?? http.Client();

  final PebbleStoreWriter store;
  final CredentialStore creds;
  final BackupCoreService core;
  final Future<void> Function()? stopAllSyncs;
  final http.Client _client;

  (Uint8List, int)? _autoBackupRuntime;

  Future<Uint8List> exportSettingsBackup(BackupEncryption encryption) async {
    return core.buildBackupData(_encryptionPassphrase(encryption));
  }

  BackupPreview previewSettingsBackup(Uint8List data) => previewBackup(data);

  Future<({List<String> configuredAccountIds, int needsSignIn})> restoreSettingsBackup(
    Uint8List data,
    String? passphrase,
  ) async {
    previewBackup(data);
    if (passphrase != null && passphrase.length > 65536) {
      throw MailValidationError('Backup password is too large');
    }
    await stopAllSyncs?.call();
    await core.restoreBackupData(data, passphrase);
    // Inspect only local presence, never decrypt accounts just to report readiness.
    // Encrypted sections can cover a subset of mailboxes or only a translation key.
    final accounts = _parseBackup(data)['accounts'] as List? ?? const [];
    final ids = [
      for (final account in accounts.whereType<Map<String, dynamic>>())
        account['id'] as String,
    ];
    final configured = List<String>.unmodifiable(
      ids.where(store.hasLocalLoginForBackup),
    );
    return (
      configuredAccountIds: configured,
      needsSignIn: ids.length - configured.length,
    );
  }

  // --- Auto-backup settings ---

  Future<AutoBackupConfig?> backupSettings() async {
    final json = await creds.loadSecureUserData(autoBackupConfigKey);
    if (json == null) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(json));
    } catch (_) {
      throw MailValidationError('Invalid saved backup settings');
    }
    if (decoded is! Map<String, dynamic>) {
      throw MailValidationError('Invalid saved backup settings');
    }
    final config = AutoBackupConfig.fromJson(decoded);
    autoBackupIntervalSeconds(config.intervalMinutes);
    validateWebdav(config.url, config.username, config.password);
    return config;
  }

  Future<void> saveBackupSettings(
    WebDavRequest request, {
    required bool includeCredentials,
    required String? passphrase,
    required int intervalMinutes,
    required bool enabled,
  }) async {
    final existing = await backupSettings();
    final trimmedUrl = request.url.replaceAll(RegExp(r'/+$'), '');
    final sameDestination = existing != null &&
        existing.url.replaceAll(RegExp(r'/+$'), '') == trimmedUrl &&
        existing.username == request.username;
    final String password;
    if (request.password != null) {
      password = request.password!;
    } else if (sameDestination) {
      password = existing!.password;
    } else {
      throw MailValidationError(
          'Enter the WebDAV password for this destination');
    }
    String? secretPassphrase;
    if (includeCredentials) {
      final candidate = passphrase ??
          (sameDestination ? existing!.secretPassphrase : null);
      if (candidate == null || candidate.trim().isEmpty) {
        throw MailValidationError('Enter a backup encryption password');
      }
      secretPassphrase = candidate;
    }
    await _saveAutoBackupConfig(AutoBackupConfig(
      url: trimmedUrl,
      username: request.username,
      password: password,
      secretPassphrase: secretPassphrase,
      intervalMinutes: intervalMinutes,
      enabled: enabled,
    ));
  }

  Future<void> _saveAutoBackupConfig(AutoBackupConfig config) async {
    autoBackupIntervalSeconds(config.intervalMinutes);
    validateWebdav(config.url, config.username, config.password);
    final secret = config.secretPassphrase;
    if (secret != null && (secret.trim().isEmpty || secret.length > 65536)) {
      throw MailValidationError(
          'A nonempty backup encryption password is required');
    }
    await creds.storeSecureUserData(
      autoBackupConfigKey,
      utf8.encode(jsonEncode(config.toJson())),
    );
  }

  Future<void> deleteBackupSettings() async {
    store.deleteSecureUserData(autoBackupConfigKey);
    store.deleteSecureUserData(autoBackupLastRunKey);
  }

  Future<int?> _loadLastRun() async {
    final bytes = await creds.loadSecureUserData(autoBackupLastRunKey);
    if (bytes == null) return null;
    final text = utf8.decode(bytes).trim();
    final parsed = int.tryParse(text);
    if (parsed == null) {
      throw MailValidationError('Invalid saved backup run time');
    }
    return parsed;
  }

  // --- WebDAV operations ---

  Future<WebDavClient> _webdavClient(WebDavRequest request) async {
    var password = request.password;
    if (password == null) {
      final existing = await backupSettings();
      final match = existing != null &&
          existing.url.replaceAll(RegExp(r'/+$'), '') ==
              request.url.replaceAll(RegExp(r'/+$'), '') &&
          existing.username == request.username;
      if (!match) {
        throw MailValidationError(
            'Enter the WebDAV password for this destination');
      }
      password = existing!.password;
    }
    validateWebdav(request.url, request.username, password);
    return WebDavClient(request.url, request.username, password, client: _client);
  }

  Future<void> testWebdavConnection(WebDavRequest request) async {
    final client = await _webdavClient(request);
    try {
      await client.testConnection().timeout(const Duration(seconds: 60));
    } on TimeoutException {
      throw SendNetworkError('WebDAV connection check timed out');
    }
  }

  Future<void> backupToWebdav(
    WebDavRequest request,
    BackupEncryption encryption,
  ) async {
    final client = await _webdavClient(request);
    final data = await exportSettingsBackup(encryption);
    try {
      await client
          .upload(settingsBackupFilename, data)
          .timeout(const Duration(seconds: 90));
    } on TimeoutException {
      throw SendNetworkError('WebDAV backup timed out');
    }
  }

  Future<Uint8List> downloadWebdavBackup(WebDavRequest request) async {
    final client = await _webdavClient(request);
    final Uint8List data;
    try {
      data = await client
          .download(settingsBackupFilename)
          .timeout(const Duration(seconds: 60));
    } on TimeoutException {
      throw SendNetworkError('WebDAV preview timed out');
    }
    if (data.length > maxBackupSizeBytes) {
      throw MailValidationError('Backup exceeds 16 MiB');
    }
    previewBackup(data);
    return data;
  }

  /// run_due_auto_backup (session/backup.rs): the last
  /// successful run is persisted, so a fresh background session
  /// honors the same interval.
  Future<bool> runDueAutoBackup() async {
    final AutoBackupConfig? config;
    final Uint8List fingerprint;
    try {
      config = await backupSettings();
      fingerprint =
          store.getSecureUserDataCiphertext(autoBackupConfigKey) ??
              Uint8List(0);
    } catch (_) {
      rethrow;
    }
    if (config == null || !config.enabled) {
      _autoBackupRuntime = null;
      return false;
    }
    final interval = autoBackupIntervalSeconds(config.intervalMinutes);
    final now = PebbleStoreWriter.nowSeconds();
    int? lastRun;
    final runtime = _autoBackupRuntime;
    if (runtime != null && _bytesEqual(runtime.$1, fingerprint)) {
      lastRun = runtime.$2;
    } else {
      lastRun = await _loadLastRun();
      if (lastRun != null) _autoBackupRuntime = (fingerprint, lastRun);
    }
    if (lastRun != null && now - lastRun < interval) return false;
    validateWebdav(config.url, config.username, config.password);
    final client =
        WebDavClient(config.url, config.username, config.password, client: _client);
    final data = await core.buildBackupData(config.secretPassphrase);
    try {
      await client
          .upload(settingsBackupFilename, data)
          .timeout(const Duration(seconds: 90));
    } on TimeoutException {
      throw SendNetworkError('Scheduled backup timed out');
    }
    try {
      await creds.storeSecureUserData(
        autoBackupLastRunKey,
        utf8.encode('$now'),
      );
    } catch (_) {
      // The backup completed; only the run stamp failed.
    }
    _autoBackupRuntime = (fingerprint, now);
    return true;
  }
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
