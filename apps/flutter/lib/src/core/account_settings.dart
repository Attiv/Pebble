// Account connection diagnostics and manual server settings
// (port of pebble-mail account/connection.rs,
// account/incoming_settings.rs, account/smtp_settings.rs and
// oauth/proxy.rs).
//
// The IMAP connection test is the Rust raw-socket diagnostic:
// TCP connect, TLS handshake / STARTTLS upgrade, greeting, each
// step timed into a plain-text report. Deviations: Dart has a
// single platform TLS stack, so the Rust rustls -> native-tls
// fallback chain collapses to one attempt (the Rust mobile
// behavior) and report lines omit the stack name; a configured
// SOCKS5 proxy is not honoured (the same documented gap as the
// other Dart protocol ports). The per-account lock registry of
// the Rust code has no Dart counterpart; the CAS on the auth
// ciphertext provides the same lost-update protection.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'account_admin.dart';
import 'connector.dart';
import 'credential_store.dart';
import 'credentials.dart';
import 'imap_provider.dart';
import 'network_proxy.dart';
import 'oauth.dart';
import 'gmail_provider.dart';
import 'mobile_google_oauth.dart';
import 'pebble_crypto.dart';
import 'pending.dart';
import 'pop3_provider.dart';
import 'raw_message.dart';
import 'smtp.dart';
import 'store_write.dart';

String connectionSecurityJson(ImapSecurity security) => switch (security) {
      ImapSecurity.tls => 'tls',
      ImapSecurity.startTls => 'starttls',
      ImapSecurity.plain => 'plain',
    };

ImapSecurity connectionSecurityFromSlot(Map<String, dynamic> slot) {
  final raw = (slot['security'] as String?)?.toLowerCase();
  if (raw == 'starttls') return ImapSecurity.startTls;
  if (raw == 'plain') return ImapSecurity.plain;
  if (raw == 'tls') return ImapSecurity.tls;
  return slot['use_tls'] == false ? ImapSecurity.plain : ImapSecurity.tls;
}

Pop3Security pop3SecurityOf(ImapSecurity security) => switch (security) {
      ImapSecurity.tls => Pop3Security.tls,
      ImapSecurity.startTls => Pop3Security.startTls,
      ImapSecurity.plain => Pop3Security.plain,
    };

bool _isControlRune(int rune) => rune < 0x20 || (rune >= 0x7f && rune <= 0x9f);

bool _hasControl(String value) => value.runes.any(_isControlRune);

bool _validSettingsHost(String host) {
  if (host.isEmpty) return false;
  for (final rune in host.runes) {
    if (_isControlRune(rune)) return false;
    final ch = String.fromCharCode(rune);
    if (ch == '@' || ch == '/' || ch == '\\' || ch == '?' || ch == '#') {
      return false;
    }
    if (ch.trim().isEmpty) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// IMAP connection diagnostic (imap.rs test_connection).
// ---------------------------------------------------------------------------

Future<String> _readGreeting(
  Stream<Uint8List> stream, {
  required String timeoutMessage,
  required String errorPrefix,
}) async {
  final List<int> bytes;
  try {
    bytes = await stream.first.timeout(const Duration(seconds: 10));
  } on TimeoutException {
    throw ImapMailException(timeoutMessage);
  } catch (e) {
    throw ImapMailException('$errorPrefix: $e');
  }
  return utf8.decode(bytes, allowMalformed: true).trim();
}

/// test_connection: TCP + TLS/greeting diagnostic report.
Future<String> imapTestConnection(ImapConfig config) async {
  final addr = '${config.host}:${config.port}';
  final report = StringBuffer();
  final t0 = Stopwatch()..start();
  late Socket tcp;
  try {
    tcp = await Socket.connect(config.host, config.port).timeout(
      const Duration(seconds: 10),
      onTimeout: () =>
          throw ImapMailException('TCP connect to $addr timed out (10s)'),
    );
  } on ImapMailException {
    rethrow;
  } catch (e) {
    throw ImapMailException('TCP connect: $e');
  }
  report.write('TCP direct to $addr (IP: ${tcp.remoteAddress.address}:'
      '${tcp.remotePort}): OK (${t0.elapsedMilliseconds}ms)\n');

  try {
    switch (config.security) {
      case ImapSecurity.tls:
        final t1 = Stopwatch()..start();
        late SecureSocket secure;
        try {
          secure = await SecureSocket.secure(
            tcp,
            host: config.host,
            onBadCertificate:
                config.acceptInvalidCerts ? (_) => true : null,
          ).timeout(
            const Duration(seconds: 10),
            onTimeout: () =>
                throw ImapMailException('TLS handshake timed out (10s)'),
          );
        } on ImapMailException {
          rethrow;
        } catch (e) {
          throw ImapMailException('$e');
        }
        report.write(
            'TLS handshake: OK (${t1.elapsedMilliseconds}ms)\n');
        final t2 = Stopwatch()..start();
        final greeting = await _readGreeting(
          secure,
          timeoutMessage: 'Read IMAP greeting timed out (10s)',
          errorPrefix: 'Read greeting',
        );
        report.write(
            'IMAP greeting (${t2.elapsedMilliseconds}ms): $greeting\n');
        secure.destroy();
      case ImapSecurity.startTls:
        final t1 = Stopwatch()..start();
        final greeting = await _readGreeting(
          tcp,
          timeoutMessage: 'Read plain greeting timed out (10s)',
          errorPrefix: 'Read greeting',
        );
        report.write(
            'Plain greeting (${t1.elapsedMilliseconds}ms): $greeting\n');
        try {
          tcp.write('A001 STARTTLS\r\n');
        } catch (e) {
          throw ImapMailException('Send STARTTLS: $e');
        }
        try {
          await tcp.flush();
        } catch (e) {
          throw ImapMailException('Flush: $e');
        }
        final t2 = Stopwatch()..start();
        final response = await _readGreeting(
          tcp,
          timeoutMessage: 'STARTTLS response timed out (10s)',
          errorPrefix: 'Read STARTTLS response',
        );
        report.write(
            'STARTTLS response (${t2.elapsedMilliseconds}ms): $response\n');
        final t3 = Stopwatch()..start();
        late SecureSocket secure;
        try {
          secure = await SecureSocket.secure(
            tcp,
            host: config.host,
            onBadCertificate:
                config.acceptInvalidCerts ? (_) => true : null,
          ).timeout(
            const Duration(seconds: 10),
            onTimeout: () =>
                throw ImapMailException('TLS upgrade timed out (10s)'),
          );
        } on ImapMailException {
          rethrow;
        } catch (e) {
          throw ImapMailException('$e');
        }
        report.write('TLS upgrade (STARTTLS): OK '
            '(${t3.elapsedMilliseconds}ms)\n');
        secure.destroy();
      case ImapSecurity.plain:
        final t1 = Stopwatch()..start();
        final greeting = await _readGreeting(
          tcp,
          timeoutMessage: 'Read plain greeting timed out (10s)',
          errorPrefix: 'Read greeting',
        );
        report.write(
            'Plain greeting (${t1.elapsedMilliseconds}ms): $greeting\n');
        tcp.destroy();
    }
  } catch (_) {
    tcp.destroy();
    rethrow;
  }
  report.write('Connection test: PASSED');
  return report.toString();
}

/// test_connection_with_login: the diagnostic plus a real
/// connect (LOGIN or XOAUTH2, per the stored password shape).
Future<String> imapTestConnectionWithLogin(ImapConfig config) async {
  final report = StringBuffer(await imapTestConnection(config));
  report.write('\n--- Login test ---\n');
  final provider = ImapProvider(config);
  try {
    await provider.connect();
    report.write('LOGIN: OK\n');
    report.write('Authentication test: PASSED');
  } catch (e) {
    throw ImapMailException('Authentication failed: $e');
  } finally {
    try {
      await provider.disconnect();
    } catch (_) {}
  }
  return report.toString();
}

// ---------------------------------------------------------------------------
// Connection test requests (connection.rs).
// ---------------------------------------------------------------------------

class TestConnectionRequest {
  const TestConnectionRequest({
    required this.host,
    required this.port,
    required this.security,
    this.acceptInvalidCerts = false,
    this.proxyHost,
    this.proxyPort,
    this.username,
    this.password,
    this.email,
    this.allowPlaintext = false,
  });

  final String host;
  final int port;
  final ImapSecurity security;
  final bool acceptInvalidCerts;
  final String? proxyHost;
  final int? proxyPort;
  final String? username;
  final String? password;
  final String? email;
  final bool allowPlaintext;
}

class TestPop3ConnectionRequest {
  const TestPop3ConnectionRequest({
    required this.host,
    required this.port,
    required this.security,
    this.acceptInvalidCerts = false,
    this.proxyHost,
    this.proxyPort,
    this.username,
    this.password,
    this.allowPlaintext = false,
  });

  final String host;
  final int port;
  final ImapSecurity security;
  final bool acceptInvalidCerts;
  final String? proxyHost;
  final int? proxyPort;
  final String? username;
  final String? password;
  final bool allowPlaintext;
}

class ConnectionTestService {
  ConnectionTestService(this.store, this.creds, this.connector);

  final PebbleStoreWriter store;
  final CredentialStore creds;
  final PebbleMailConnector connector;

  Future<HttpProxyConfig?> _testProxy(String? host, int? port) async {
    final requested =
        proxyConfigFromParts(host, port, 'Connection test proxy');
    return requested ?? await getGlobalProxy(creds);
  }

  /// test_imap_connection. A blank username falls back to the
  /// account email, so a blank username still produces a real
  /// LOGIN test instead of a connectivity-only pass.
  Future<String> testImapConnection(TestConnectionRequest request) async {
    validateConnectionSecurity('IMAP', request.host,
        connectionSecurityJson(request.security), request.allowPlaintext);
    final proxy = await _testProxy(request.proxyHost, request.proxyPort);
    final password = request.password ?? '';
    final username =
        resolveUsername(request.username ?? '', request.email ?? '');
    final config = ImapConfig(
      host: request.host,
      port: request.port,
      username: username,
      password: password,
      security: request.security,
      acceptInvalidCerts: request.acceptInvalidCerts,
      proxyHost: proxy?.host,
      proxyPort: proxy?.port,
    );
    if (username.isNotEmpty && password.isNotEmpty) {
      return imapTestConnectionWithLogin(config);
    }
    return imapTestConnection(config);
  }

  /// test_pop3_connection.
  Future<String> testPop3Connection(TestPop3ConnectionRequest request) async {
    validateConnectionSecurity('POP3', request.host,
        connectionSecurityJson(request.security), request.allowPlaintext);
    final proxy = await _testProxy(request.proxyHost, request.proxyPort);
    final username = request.username ?? '';
    final password = request.password ?? '';
    if (username.isEmpty || password.isEmpty) {
      throw MailValidationError(
          'POP3 username and password are required for connection test');
    }
    final config = Pop3Config(
      host: request.host,
      port: request.port,
      username: username,
      password: password,
      security: pop3SecurityOf(request.security),
      acceptInvalidCerts: request.acceptInvalidCerts,
      proxyHost: proxy?.host,
      proxyPort: proxy?.port,
    );
    return Pop3Provider(config).testConnection();
  }

  /// test_account_connection for an existing account.
  Future<String> testAccountConnection(String accountId) async {
    final account = store.getFullAccount(accountId);
    if (account == null) {
      throw StateError('Account not found: $accountId');
    }
    if (account.provider == 'gmail') {
      final provider = await connector.connectGmail(accountId);
      try {
        final (email, _) = await provider.getProfile();
        if (email.isEmpty) return 'Gmail connection successful';
        return 'Gmail connection successful ($email)';
      } on GmailException catch (error) {
        if (error.statusCode == 401) throw SignInIssue.needsReauth;
        if (error.statusCode == 403) throw SignInIssue.denied;
        if (error.transport || error.statusCode == 429 || (error.statusCode ?? 0) >= 500) throw SignInIssue.network;
        rethrow;
      }
    }
    if (account.provider == 'outlook') {
      final provider = await connector.connectOutlook(accountId);
      final folders = await provider.listFolders();
      return 'Outlook connection successful (${folders.length} folders)';
    }
    if (account.provider == 'pop3') {
      final config = await loadPop3Config(creds, accountId);
      return Pop3Provider(config).testConnection();
    }
    final config = await loadImapConfig(creds, accountId);
    return imapTestConnectionWithLogin(config);
  }
}

// ---------------------------------------------------------------------------
// Manual incoming / SMTP settings (incoming_settings.rs /
// smtp_settings.rs).
// ---------------------------------------------------------------------------

class ManualIncomingSettings {
  const ManualIncomingSettings({
    required this.host,
    required this.port,
    required this.username,
    required this.security,
  });

  final String host;
  final int port;
  final String username;
  final ImapSecurity security;

  @override
  bool operator ==(Object other) =>
      other is ManualIncomingSettings &&
      other.host == host &&
      other.port == port &&
      other.username == username &&
      other.security == security;

  @override
  int get hashCode => Object.hash(host, port, username, security);
}

class ManualSmtpSettings {
  const ManualSmtpSettings({
    required this.host,
    required this.port,
    required this.username,
    required this.security,
  });

  final String host;
  final int port;
  final String username;
  final ImapSecurity security;

  @override
  bool operator ==(Object other) =>
      other is ManualSmtpSettings &&
      other.host == host &&
      other.port == port &&
      other.username == username &&
      other.security == security;

  @override
  int get hashCode => Object.hash(host, port, username, security);
}

const incomingSettingsInvalidText =
    'Valid password-based IMAP or POP3 settings with verified TLS are required';
const smtpSettingsInvalidText =
    'Valid password-based SMTP settings with verified TLS are required';

/// The restored row has metadata but no saved login envelope. This is
/// different from a broken encrypted envelope or an unsafe SMTP config.
class RestoredSmtpLoginMissing extends MailValidationError {
  RestoredSmtpLoginMissing(this.canReconnect) : super('Restored mailbox sign-in is missing');
  final bool canReconnect;
}

class SmtpOAuthManaged extends MailValidationError {
  SmtpOAuthManaged() : super('OAuth-managed credentials cannot be edited as a password');
}

class ManualSettingsService {
  ManualSettingsService(this.store, this.creds, this.crypto);

  final PebbleStoreWriter store;
  final CredentialStore creds;
  final PebbleCrypto crypto;

  MailValidationError _invalid(String text) => MailValidationError(text);

  /// Shared read path: a password-based IMAP/POP3 account whose
  /// stored config still passes the verified-TLS checks.
  Future<(Uint8List, Map<String, dynamic>, FullAccountRecord)> _readAuth(
      String accountId, String invalidText) async {
    final account = store.getFullAccount(accountId);
    if (account == null ||
        (account.provider != 'imap' && account.provider != 'pop3')) {
      throw _invalid(invalidText);
    }
    final ciphertext = store.getAuthDataCiphertext(accountId);
    if (ciphertext == null) {
      if (invalidText == smtpSettingsInvalidText &&
          store.getSyncStateRaw(accountId)?['restored_from_backup_at'] != null) {
        throw RestoredSmtpLoginMissing(
            store.reconnectablePlaceholder(account.provider, account.email)?.id == accountId);
      }
      throw _invalid(invalidText);
    }
    final decrypted =
        await crypto.decryptFor('accounts.auth_data', accountId, ciphertext);
    final Map<String, dynamic> auth;
    try {
      auth = jsonDecode(utf8.decode(decrypted.plaintext))
          as Map<String, dynamic>;
    } catch (_) {
      throw _invalid(invalidText);
    }
    if (auth.containsKey('xoauth2')) {
      if (invalidText == smtpSettingsInvalidText) throw SmtpOAuthManaged();
      throw _invalid(invalidText);
    }
    return (ciphertext, auth, account);
  }

  void _validateSlot(
      Map<String, dynamic> slot, String invalidText) {
    final host = slot['host'] as String? ?? '';
    final port = (slot['port'] as num?)?.toInt() ?? 0;
    final username = slot['username'] as String? ?? '';
    final transport = slot['security'];
    if (!_validSettingsHost(host) ||
        (transport != null && (transport is! String ||
            !const {'tls', 'starttls', 'plain'}.contains(transport.toLowerCase()))) ||
        port < 1 || port > 65535 ||
        username.trim().isEmpty ||
        _hasControl(username) ||
        connectionSecurityFromSlot(slot) == ImapSecurity.plain ||
        slot['accept_invalid_certs'] == true ||
        looksLikeAccessToken(slot['password'] as String? ?? '')) {
      throw _invalid(invalidText);
    }
  }

  void _validateIncomingSettings(
      ManualIncomingSettings settings, String invalidText) {
    if (!_validSettingsHost(settings.host) ||
        settings.port == 0 ||
        settings.username.trim().isEmpty ||
        _hasControl(settings.username) ||
        settings.security == ImapSecurity.plain) {
      throw _invalid(invalidText);
    }
  }

  void _validateSmtpSettings(
      ManualSmtpSettings settings, String invalidText) {
    if (!_validSettingsHost(settings.host) ||
        (settings.port < 1 || settings.port > 65535) ||
        settings.username.trim().isEmpty ||
        _hasControl(settings.username) ||
        settings.security == ImapSecurity.plain) {
      throw _invalid(invalidText);
    }
  }

  void _validateNewPassword(String password, String invalidText) {
    if (password.isEmpty ||
        _hasControl(password) ||
        looksLikeAccessToken(password)) {
      throw _invalid(invalidText);
    }
  }

  Future<void> _commit(
      String accountId, Uint8List ciphertext, Map<String, dynamic> auth) async {
    final replacement = await crypto.encryptFor(
        'accounts.auth_data', accountId, utf8.encode(jsonEncode(auth)));
    if (!store.compareAndSwapAuthData(accountId, ciphertext, replacement)) {
      throw MailValidationError('Account credentials changed; retry');
    }
  }

  Map<String, dynamic> _incomingSlot(Map<String, dynamic> auth) {
    final slot = auth['imap'];
    return slot is Map<String, dynamic> ? slot : auth;
  }

  ManualIncomingSettings _incomingMetadata(Map<String, dynamic> slot) =>
      ManualIncomingSettings(
        host: slot['host'] as String? ?? '',
        port: (slot['port'] as num?)?.toInt() ?? 0,
        username: slot['username'] as String? ?? '',
        security: connectionSecurityFromSlot(slot),
      );

  Future<ManualIncomingSettings> getManualIncomingSettings(
      String accountId) async {
    final (_, auth, _) =
        await _readAuth(accountId, incomingSettingsInvalidText);
    final slot = _incomingSlot(auth);
    _validateSlot(slot, incomingSettingsInvalidText);
    return _incomingMetadata(slot);
  }

  /// Validates and patches the incoming slot in the raw auth
  /// JSON (host and username are identity and cannot change).
  Future<(Uint8List, Map<String, dynamic>, Map<String, dynamic>, String)>
      _prepareIncoming(
    String accountId,
    ManualIncomingSettings expected,
    ManualIncomingSettings settings,
    String password,
  ) async {
    _validateIncomingSettings(settings, incomingSettingsInvalidText);
    if (settings.host != expected.host ||
        settings.username != expected.username) {
      throw _invalid(incomingSettingsInvalidText);
    }
    _validateNewPassword(password, incomingSettingsInvalidText);
    final (ciphertext, auth, account) =
        await _readAuth(accountId, incomingSettingsInvalidText);
    final slot = _incomingSlot(auth);
    _validateSlot(slot, incomingSettingsInvalidText);
    if (_incomingMetadata(slot) != expected) {
      throw MailValidationError(
          'Incoming settings changed; reopen the editor');
    }
    slot['port'] = settings.port;
    slot['security'] = connectionSecurityJson(settings.security);
    slot.remove('use_tls');
    slot['password'] = password;
    return (ciphertext, auth, slot, account.provider);
  }

  Future<void> updateManualIncomingSettings(
    String accountId,
    ManualIncomingSettings expected,
    ManualIncomingSettings settings,
    String password,
  ) async {
    final (ciphertext, auth, _, _) =
        await _prepareIncoming(accountId, expected, settings, password);
    await _commit(accountId, ciphertext, auth);
  }

  Future<void> testManualIncomingSettings(
    String accountId,
    ManualIncomingSettings expected,
    ManualIncomingSettings settings,
    String password,
  ) async {
    final (_, auth, slot, provider) =
        await _prepareIncoming(accountId, expected, settings, password);
    final proxy = await resolveMailProxyFromMode(
      creds,
      accountProxyModeFromAuthValue(auth),
      HttpProxyConfig.fromJson(slot['proxy']),
    );
    if (provider == 'pop3') {
      await Pop3Provider(Pop3Config(
        host: slot['host'] as String,
        port: settings.port,
        username: slot['username'] as String,
        password: password,
        security: pop3SecurityOf(settings.security),
        acceptInvalidCerts: slot['accept_invalid_certs'] == true,
        proxyHost: proxy?.host,
        proxyPort: proxy?.port,
      )).testConnection();
      return;
    }
    await imapTestConnectionWithLogin(ImapConfig(
      host: slot['host'] as String,
      port: settings.port,
      username: slot['username'] as String,
      password: password,
      security: settings.security,
      acceptInvalidCerts: slot['accept_invalid_certs'] == true,
      proxyHost: proxy?.host,
      proxyPort: proxy?.port,
    ));
  }

  ManualSmtpSettings _smtpMetadata(Map<String, dynamic> slot) =>
      ManualSmtpSettings(
        host: slot['host'] as String? ?? '',
        port: (slot['port'] as num?)?.toInt() ?? 0,
        username: slot['username'] as String? ?? '',
        security: connectionSecurityFromSlot(slot),
      );

  Future<ManualSmtpSettings> getManualSmtpSettings(String accountId) async {
    final (_, auth, _) = await _readAuth(accountId, smtpSettingsInvalidText);
    return _readSmtpMetadata(auth);
  }

  // No inferred host, username or port. Only a wholly absent SMTP section
  // may be initialized; a corrupt, plaintext or unverified one fails closed.
  static const _noSmtp = ManualSmtpSettings(
      host: '', port: 0, username: '', security: ImapSecurity.tls);

  ManualSmtpSettings _readSmtpMetadata(Map<String, dynamic> auth) {
    final slot = auth['smtp'];
    if (slot == null || (slot is Map && slot.isEmpty)) {
      final incoming = auth['imap'];
      if (incoming is! Map<String, dynamic>) throw _invalid(smtpSettingsInvalidText);
      _validateSlot(incoming, smtpSettingsInvalidText);
      return _noSmtp;
    }
    if (slot is! Map<String, dynamic>) throw _invalid(smtpSettingsInvalidText);
    _validateSlot(slot, smtpSettingsInvalidText);
    return _smtpMetadata(slot);
  }

  Future<(Uint8List, Map<String, dynamic>, Map<String, dynamic>)>
      _prepareSmtp(
    String accountId,
    ManualSmtpSettings expected,
    ManualSmtpSettings settings,
    String password,
  ) async {
    _validateSmtpSettings(settings, smtpSettingsInvalidText);
    _validateNewPassword(password, smtpSettingsInvalidText);
    final (ciphertext, auth, _) =
        await _readAuth(accountId, smtpSettingsInvalidText);
    if (_readSmtpMetadata(auth) != expected) {
      throw MailValidationError('SMTP settings changed; reopen the editor');
    }
    final slot = (auth['smtp'] as Map<String, dynamic>?) ?? <String, dynamic>{};
    auth['smtp'] = slot;
    slot['host'] = settings.host;
    slot['port'] = settings.port;
    slot['username'] = settings.username;
    slot['security'] = connectionSecurityJson(settings.security);
    slot.remove('use_tls');
    slot['password'] = password;
    return (ciphertext, auth, slot);
  }

  /// SMTP edits never retarget the incoming mailbox or reuse its
  /// saved password.
  Future<void> updateManualSmtpSettings(
    String accountId,
    ManualSmtpSettings expected,
    ManualSmtpSettings settings,
    String password,
  ) async {
    final (ciphertext, auth, _) =
        await _prepareSmtp(accountId, expected, settings, password);
    await _commit(accountId, ciphertext, auth);
  }

  Future<void> testManualSmtpSettings(
    String accountId,
    ManualSmtpSettings expected,
    ManualSmtpSettings settings,
    String password,
  ) async {
    final (_, auth, slot) =
        await _prepareSmtp(accountId, expected, settings, password);
    final proxy = await resolveMailProxyFromMode(
      creds,
      accountProxyModeFromAuthValue(auth),
      HttpProxyConfig.fromJson(slot['proxy']),
    );
    await SmtpSender(SmtpConfig(
      host: settings.host,
      port: settings.port,
      username: settings.username,
      password: password,
      security: settings.security,
      acceptInvalidCerts: slot['accept_invalid_certs'] == true,
      proxyHost: proxy?.host,
      proxyPort: proxy?.port,
    )).testConnection();
  }
}

// ---------------------------------------------------------------------------
// OAuth account proxy setting (oauth/proxy.rs).
// ---------------------------------------------------------------------------

class OAuthProxyService {
  OAuthProxyService(this.store, this.crypto, this.oauth);

  final PebbleStoreWriter store;
  final PebbleCrypto crypto;
  final OAuthService oauth;

  void _ensureOAuthAccount(String accountId) {
    final account = store.getFullAccount(accountId);
    if (account == null) {
      throw StateError('Account not found: $accountId');
    }
    if (account.provider != 'gmail' && account.provider != 'outlook') {
      throw UnsupportedProviderError(account.provider);
    }
  }

  Future<AccountProxySetting> getOAuthAccountProxySetting(
      String accountId) async {
    _ensureOAuthAccount(accountId);
    final stored = await oauth.readStored(accountId);
    if (stored == null) {
      throw StateError('No auth data found for account $accountId');
    }
    return normalizeAccountProxySetting(stored.proxyMode, stored.proxy);
  }

  Future<void> updateOAuthAccountProxySetting(
    String accountId,
    AccountProxyMode mode,
    String? host,
    int? port,
  ) async {
    _ensureOAuthAccount(accountId);
    final setting =
        accountProxySettingFromParts(mode, host, port, 'OAuth proxy');
    final ciphertext = store.getAuthDataCiphertext(accountId);
    if (ciphertext == null) {
      throw StateError('No auth data found for account $accountId');
    }
    final decrypted =
        await crypto.decryptFor('accounts.auth_data', accountId, ciphertext);
    final Map<String, dynamic> value;
    try {
      value = jsonDecode(utf8.decode(decrypted.plaintext))
          as Map<String, dynamic>;
    } catch (e) {
      throw StateError('Invalid OAuth record: $e');
    }
    // Validate the record shape before patching it, so token and
    // extension fields survive unchanged.
    try {
      StoredOAuthAuthData.fromJson(value);
    } catch (_) {
      throw MailValidationError('Invalid OAuth credentials');
    }
    if (setting.mode == AccountProxyMode.inherit) {
      value.remove('proxy_mode');
    } else {
      value['proxy_mode'] = setting.mode.name;
    }
    if (setting.proxy != null) {
      value['proxy'] = setting.proxy!.toJson();
    } else {
      value.remove('proxy');
    }
    final replacement = await crypto.encryptFor('accounts.auth_data',
        accountId, utf8.encode(jsonEncode(value)));
    if (!store.compareAndSwapAuthData(accountId, ciphertext, replacement)) {
      throw MailValidationError('OAuth credentials changed; retry');
    }
  }
}
