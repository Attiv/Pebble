/// Account administration; port of crates/pebble-mail/src/
/// account.rs (+ colors/update/deletion submodules) and
/// oauth/identity.rs. Deviations: the Rust per-account async
/// lock registry has no Dart counterpart (single-isolate callers
/// serialize naturally); Rust's Internal/UnsupportedProvider
/// errors surface as StateError carrying the same text, and the
/// stored credentials' legacy `security: null + use_tls` pair is
/// re-serialized as an explicit security string (both parsers
/// read it identically).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'compose.dart';
import 'credential_store.dart';
import 'imap_provider.dart';
import 'models.dart';
import 'network_proxy.dart';
import 'oauth.dart';
import 'pebble_crypto.dart';
import 'pending.dart';
import 'raw_message.dart';
import 'store_write.dart';
import 'thread.dart';

// ---------------------------------------------------------------------------
// Colors (account/colors.rs)

const accountColorPresets = [
  '#0ea5e9', '#22c55e', '#f59e0b', '#8b5cf6', '#f43f5e', '#14b8a6',
  '#6366f1', '#f97316', '#06b6d4', '#ec4899', '#84cc16', '#3b82f6',
];

bool isValidHexColor(String color) {
  if (color.length != 7 || !color.startsWith('#')) return false;
  return color.substring(1).codeUnits.every(
        (c) =>
            (c >= 0x30 && c <= 0x39) ||
            (c >= 0x61 && c <= 0x66) ||
            (c >= 0x41 && c <= 0x46),
      );
}

void validateAccountColor(String? color) {
  if (color == null) return;
  if (!isValidHexColor(color)) {
    throw MailValidationError('Account color must be a hex color like #22c55e');
  }
}

String defaultAccountColor(List<FullAccountRecord> existing, String seed) {
  final used = {
    for (final account in existing)
      if (account.color != null && isValidHexColor(account.color!))
        account.color!.toLowerCase(),
  };
  for (final preset in accountColorPresets) {
    if (!used.contains(preset)) return preset;
  }
  var hash = 0;
  for (final byte in utf8.encode(seed)) {
    hash = (hash * 31 + byte) & 0xffffffff;
  }
  return accountColorPresets[hash % accountColorPresets.length];
}

// ---------------------------------------------------------------------------
// Connection security (account.rs)

bool isLoopbackMailHost(String host) {
  var normalized = host.trim();
  if (normalized.startsWith('[') && normalized.endsWith(']')) {
    normalized = normalized.substring(1, normalized.length - 1);
  }
  normalized = normalized.toLowerCase();
  return normalized == 'localhost' || normalized == '127.0.0.1' || normalized == '::1';
}

void validateConnectionSecurity(
  String label,
  String host,
  String security,
  bool allowPlaintext,
) {
  if (security == 'plain' && !isLoopbackMailHost(host) && !allowPlaintext) {
    throw MailValidationError(
      '$label plaintext connections are disabled by default. Enable "Allow '
      'unencrypted connection" for this account to connect to a server that only '
      'supports plaintext (your password will be sent unencrypted).',
    );
  }
}

String resolveUsername(String username, String email) =>
    username.isEmpty ? email : username;

// ---------------------------------------------------------------------------
// Stored credentials view (account.rs AccountCredentials)

/// Mutable field bag matching StoredMailConfig's JSON shape.
class MailConfigFields {
  MailConfigFields({
    this.host = '',
    this.port = 0,
    this.username = '',
    this.password = '',
    this.security = 'tls',
    this.acceptInvalidCerts = false,
    this.proxy,
  });

  String host;
  int port;
  String username;
  String password;

  /// 'tls' | 'starttls' | 'plain'.
  String security;
  bool acceptInvalidCerts;
  HttpProxyConfig? proxy;

  Map<String, dynamic> toJson() => {
        'host': host,
        'port': port,
        'username': username,
        'password': password,
        'security': security,
        'use_tls': null,
        if (acceptInvalidCerts) 'accept_invalid_certs': true,
        if (proxy != null) 'proxy': proxy!.toJson(),
      };

  static MailConfigFields fromJson(Map<String, dynamic> json) {
    final host = json['host'];
    final port = json['port'];
    final username = json['username'];
    if (host is! String || port is! num || username is! String) {
      throw const FormatException('mail config requires host/port/username');
    }
    final securityRaw = json['security'];
    final String security;
    if (securityRaw is String) {
      if (!['tls', 'starttls', 'plain'].contains(securityRaw)) {
        throw FormatException('unknown security: $securityRaw');
      }
      security = securityRaw;
    } else if (securityRaw == null) {
      security = json['use_tls'] == false ? 'plain' : 'tls';
    } else {
      throw const FormatException('invalid security');
    }
    final password = json['password'];
    return MailConfigFields(
      host: host,
      port: port.toInt(),
      username: username,
      password: password is String ? password : '',
      security: security,
      acceptInvalidCerts: json['accept_invalid_certs'] == true,
      proxy: HttpProxyConfig.fromJson(json['proxy']),
    );
  }
}

class AccountCredentials {
  AccountCredentials({
    this.proxyMode = AccountProxyMode.inherit,
    required this.imap,
    required this.smtp,
    this.allowPlaintext = false,
  });

  AccountProxyMode proxyMode;
  MailConfigFields imap;
  MailConfigFields smtp;
  bool allowPlaintext;

  Map<String, dynamic> toJson() => {
        if (proxyMode != AccountProxyMode.inherit) 'proxy_mode': proxyMode.name,
        'imap': imap.toJson(),
        'smtp': smtp.toJson(),
        if (allowPlaintext) 'allow_plaintext': true,
      };

  static AccountCredentials fromJson(Map<String, dynamic> json) {
    final imap = json['imap'];
    final smtp = json['smtp'];
    if (imap is! Map<String, dynamic> || smtp is! Map<String, dynamic>) {
      throw const FormatException('credentials require imap and smtp objects');
    }
    return AccountCredentials(
      proxyMode: accountProxyModeFromAuthValue(json),
      imap: MailConfigFields.fromJson(imap),
      smtp: MailConfigFields.fromJson(smtp),
      allowPlaintext: json['allow_plaintext'] == true,
    );
  }
}

HttpProxyConfig? accountProxyFromCredentials(AccountCredentials credentials) =>
    credentials.imap.proxy ?? credentials.smtp.proxy;

AccountProxySetting accountProxySettingFromCredentials(
  AccountCredentials credentials,
) =>
    normalizeAccountProxySetting(
      credentials.proxyMode,
      accountProxyFromCredentials(credentials),
    );

void setAccountProxySettingOnCredentials(
  AccountCredentials credentials,
  AccountProxySetting setting,
) {
  credentials.proxyMode = setting.mode;
  credentials.imap.proxy = setting.proxy;
  credentials.smtp.proxy = setting.proxy;
}

/// serialize_updated_credentials: sibling keys the credential
/// editor does not own (e.g. xoauth2 refresh material) survive an
/// edit; the owned keys are replaced wholesale.
Uint8List serializeUpdatedCredentials(
  List<int>? original,
  AccountCredentials credentials,
) {
  final serialized = credentials.toJson();
  if (original == null) return utf8.encode(jsonEncode(serialized));
  final Map<String, dynamic> fields;
  try {
    final decoded = jsonDecode(utf8.decode(original));
    if (decoded is! Map<String, dynamic>) throw const FormatException('not an object');
    fields = decoded;
  } catch (e) {
    throw StateError('Failed to parse config: $e');
  }
  fields.removeWhere(
    (key, _) =>
        key == 'imap' || key == 'smtp' || key == 'proxy_mode' || key == 'allow_plaintext',
  );
  fields.addAll(serialized);
  return utf8.encode(jsonEncode(fields));
}

AccountCredentials deserializeAccountCredentials(List<int> bytes) {
  try {
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic>) throw const FormatException('not an object');
    return AccountCredentials.fromJson(decoded);
  } catch (e) {
    throw StateError('Failed to parse config: $e');
  }
}

// ---------------------------------------------------------------------------
// Requests

class AddAccountRequest {
  const AddAccountRequest({
    this.accountLabel,
    this.expectedRestoredAccountId,
    required this.email,
    required this.displayName,
    required this.provider,
    required this.imapHost,
    required this.imapPort,
    required this.smtpHost,
    required this.smtpPort,
    required this.username,
    required this.password,
    required this.imapSecurity,
    required this.smtpSecurity,
    this.acceptInvalidCerts = false,
    this.allowPlaintext = false,
    this.proxyHost,
    this.proxyPort,
  });

  final String? accountLabel;
  final String? expectedRestoredAccountId;
  final String email;
  final String displayName;
  final String provider;
  final String imapHost;
  final int imapPort;
  final String smtpHost;
  final int smtpPort;
  final String username;
  final String password;

  /// 'tls' | 'starttls' | 'plain'.
  final String imapSecurity;
  final String smtpSecurity;
  final bool acceptInvalidCerts;
  final bool allowPlaintext;
  final String? proxyHost;
  final int? proxyPort;
}

class UpdateAccountRequest {
  const UpdateAccountRequest({
    required this.email,
    required this.displayName,
    this.password,
    this.imapHost,
    this.imapPort,
    this.smtpHost,
    this.smtpPort,
    this.imapSecurity,
    this.smtpSecurity,
    this.acceptInvalidCerts,
    this.proxyHost,
    this.proxyPort,
    this.accountColor,
    this.accountLabel,
  });

  final String email;
  final String displayName;
  final String? password;
  final String? imapHost;
  final int? imapPort;
  final String? smtpHost;
  final int? smtpPort;
  final String? imapSecurity;
  final String? smtpSecurity;
  final bool? acceptInvalidCerts;
  final String? proxyHost;
  final int? proxyPort;
  final String? accountColor;
  final String? accountLabel;
}

enum ManualPasswordSlot { incoming, smtp }

// ---------------------------------------------------------------------------
// Service

class AccountAdminService {
  AccountAdminService(this.store, this.creds, this.crypto);

  final PebbleStoreWriter store;
  final CredentialStore creds;
  final PebbleCrypto crypto;

  Future<Uint8List> _encrypt(String accountId, List<int> plaintext) =>
      crypto.encryptFor('accounts.auth_data', accountId, plaintext);

  Future<FullAccountRecord> addAccount(AddAccountRequest request) async {
    senderMailboxParts(
      EmailAddress(name: request.displayName, address: request.email),
    );
    final provider = switch (request.provider.toLowerCase()) {
      'gmail' => 'gmail',
      'outlook' => 'outlook',
      'pop3' => 'pop3',
      _ => 'imap',
    };
    validateConnectionSecurity(
      provider == 'pop3' ? 'POP3' : 'IMAP',
      request.imapHost,
      request.imapSecurity,
      request.allowPlaintext,
    );
    validateConnectionSecurity(
      'SMTP',
      request.smtpHost,
      request.smtpSecurity,
      request.allowPlaintext,
    );
    final now = PebbleStoreWriter.nowSeconds();
    final placeholder = store.reconnectablePlaceholder(provider, request.email);
    if (request.expectedRestoredAccountId != null &&
        placeholder?.id != request.expectedRestoredAccountId) {
      throw MailValidationError('Restored mailbox changed. Reopen account settings.');
    }
    final account = placeholder ?? FullAccountRecord(
      id: newId(),
      email: request.email,
      displayName: request.displayName,
      color: defaultAccountColor(store.listFullAccounts(), request.email),
      provider: provider,
      createdAt: now,
      updatedAt: now,
      accountLabel: normalizeAccountLabel(request.accountLabel),
      providerDisplayName: null,
    );
    final proxy = proxyConfigFromParts(request.proxyHost, request.proxyPort, 'Account proxy');
    final username = resolveUsername(request.username, request.email);
    final credentials = AccountCredentials(
      proxyMode: proxy != null ? AccountProxyMode.custom : AccountProxyMode.inherit,
      imap: MailConfigFields(
        host: request.imapHost,
        port: request.imapPort,
        username: username,
        password: request.password,
        security: request.imapSecurity,
        acceptInvalidCerts: request.acceptInvalidCerts,
        proxy: proxy,
      ),
      smtp: MailConfigFields(
        host: request.smtpHost,
        port: request.smtpPort,
        username: username,
        password: request.password,
        security: request.smtpSecurity,
        acceptInvalidCerts: request.acceptInvalidCerts,
        proxy: proxy,
      ),
      allowPlaintext: request.allowPlaintext,
    );
    final syncState = jsonEncode({
      'provider': provider,
      if (provider == 'imap') 'selected_imap_folder_remote_ids': <String>[],
    });
    store.insertAccountWithAuthData(
      account,
      await _encrypt(account.id, utf8.encode(jsonEncode(credentials.toJson()))),
      syncState,
      reconnectPlaceholder: placeholder != null,
    );
    return account;
  }

  Future<void> reconnectVerifiedOAuth(FullAccountRecord account, OAuthMailboxIdentity identity, StoredOAuthAuthData credentials) async {
    final encrypted = await _encrypt(account.id, utf8.encode(jsonEncode(credentials.toJson())));
    store.reconnectVerifiedOAuth(account, OAuthIdentityRecord(subject: identity.subject, email: identity.email, displayName: identity.displayName), encrypted);
  }

  /// create_oauth_account: persist an identity the host's OAuth
  /// flow already verified.
  Future<void> createOAuthAccount(
    FullAccountRecord account,
    OAuthMailboxIdentity identity,
    StoredOAuthAuthData credentials, {
    bool reconnectPlaceholder = false,
  }) async {
    senderMailboxParts(
      EmailAddress(name: account.displayName, address: account.email),
    );
    final syncState = jsonEncode({'provider': account.provider});
    store.insertAccountWithAuthData(
      account,
      await _encrypt(account.id, utf8.encode(jsonEncode(credentials.toJson()))),
      syncState,
      reconnectPlaceholder: reconnectPlaceholder,
      identity: OAuthIdentityRecord(
        subject: identity.subject,
        email: identity.email,
        displayName: identity.displayName,
      ),
    );
  }

  Future<void> updateAccount(String accountId, UpdateAccountRequest request) async {
    validateAccountColor(request.accountColor);
    senderMailboxParts(
      EmailAddress(name: request.displayName, address: request.email),
    );
    normalizeAccountLabel(request.accountLabel);
    final credentialsDirty = request.password != null ||
        request.imapHost != null ||
        request.smtpHost != null ||
        request.imapPort != null ||
        request.smtpPort != null ||
        request.imapSecurity != null ||
        request.smtpSecurity != null ||
        request.acceptInvalidCerts != null ||
        request.proxyHost != null ||
        request.proxyPort != null;
    if (!credentialsDirty) {
      store.updateAccountDetails(
        accountId,
        request.email,
        request.displayName,
        request.accountColor,
        request.accountLabel,
      );
      return;
    }
    final account = store.getFullAccount(accountId);
    if (account == null) throw StateError('Account not found: $accountId');
    final original = await creds.loadAccountAuthData(accountId);
    final credentials = original != null
        ? deserializeAccountCredentials(original)
        : AccountCredentials(imap: MailConfigFields(), smtp: MailConfigFields());
    final proxyTouched = request.proxyHost != null || request.proxyPort != null;
    final updatedProxy = proxyTouched
        ? proxyConfigFromParts(request.proxyHost, request.proxyPort, 'Account proxy')
        : null;
    // Incoming side (POP3 reuses the IMAP-shaped credential object).
    if (request.imapHost != null) credentials.imap.host = request.imapHost!;
    if (request.imapPort != null) credentials.imap.port = request.imapPort!;
    if (request.password != null) credentials.imap.password = request.password!;
    if (request.imapSecurity != null) credentials.imap.security = request.imapSecurity!;
    if (request.acceptInvalidCerts != null) {
      credentials.imap.acceptInvalidCerts = request.acceptInvalidCerts!;
    }
    if (proxyTouched) {
      credentials.proxyMode =
          updatedProxy != null ? AccountProxyMode.custom : AccountProxyMode.inherit;
      credentials.imap.proxy = updatedProxy;
    }
    credentials.imap.username = resolveUsername(credentials.imap.username, request.email);
    // SMTP side.
    if (request.smtpHost != null) credentials.smtp.host = request.smtpHost!;
    if (request.smtpPort != null) credentials.smtp.port = request.smtpPort!;
    if (request.password != null) credentials.smtp.password = request.password!;
    if (request.smtpSecurity != null) credentials.smtp.security = request.smtpSecurity!;
    if (request.acceptInvalidCerts != null) {
      credentials.smtp.acceptInvalidCerts = request.acceptInvalidCerts!;
    }
    if (proxyTouched) credentials.smtp.proxy = updatedProxy;
    credentials.smtp.username = resolveUsername(credentials.smtp.username, request.email);
    validateConnectionSecurity(
      account.provider == 'pop3' ? 'POP3' : 'IMAP',
      credentials.imap.host,
      credentials.imap.security,
      credentials.allowPlaintext,
    );
    validateConnectionSecurity(
      'SMTP',
      credentials.smtp.host,
      credentials.smtp.security,
      credentials.allowPlaintext,
    );
    final configBytes = serializeUpdatedCredentials(original, credentials);
    store.updateAccountDetailsWithAuthData(
      accountId,
      request.email,
      request.displayName,
      request.accountColor,
      request.accountLabel,
      await _encrypt(accountId, configBytes),
    );
  }

  /// replace_manual_password: only the password on the selected
  /// verified transport changes; the mailbox is never retargeted.
  Future<void> replaceManualPassword(
    String accountId,
    ManualPasswordSlot slot,
    String password,
  ) async {
    MailValidationError invalid() =>
        MailValidationError('A password-based account with verified TLS is required');
    if (password.isEmpty ||
        password.runes.any((r) => r < 0x20 || r == 0x7f) ||
        looksLikeAccessToken(password)) {
      throw MailValidationError('Invalid replacement password');
    }
    final account = store.getFullAccount(accountId);
    if (account == null ||
        (account.provider != 'imap' && account.provider != 'pop3')) {
      throw invalid();
    }
    final ciphertext = store.getAuthDataCiphertext(accountId);
    if (ciphertext == null) throw invalid();
    final decrypted = await crypto.decryptFor('accounts.auth_data', accountId, ciphertext);
    final plaintext = decrypted.plaintext;
    final Map<String, dynamic> auth;
    try {
      final decoded = jsonDecode(utf8.decode(plaintext));
      if (decoded is! Map<String, dynamic>) throw const FormatException('not an object');
      auth = decoded;
    } catch (_) {
      throw invalid();
    }
    if (auth.containsKey('xoauth2')) throw invalid();
    final String? key = switch (slot) {
      ManualPasswordSlot.incoming => auth.containsKey('imap') ? 'imap' : null,
      ManualPasswordSlot.smtp => 'smtp',
    };
    final Map<String, dynamic> selected;
    if (key == null) {
      selected = auth;
    } else {
      final value = auth[key];
      if (value is! Map<String, dynamic>) throw invalid();
      selected = value;
    }
    final MailConfigFields config;
    try {
      config = MailConfigFields.fromJson(selected);
    } catch (_) {
      throw invalid();
    }
    if (config.security == 'plain' ||
        config.acceptInvalidCerts ||
        config.host.isEmpty ||
        config.host.runes.any((r) =>
            r == 0x20 ||
            r < 0x20 ||
            r == 0x7f ||
            r == 0x40 || // @
            r == 0x2f || // /
            r == 0x5c || // backslash
            r == 0x3f || // ?
            r == 0x23) || // #
        config.port == 0 ||
        config.username.trim().isEmpty ||
        config.username.runes.any((r) => r < 0x20 || r == 0x7f) ||
        looksLikeAccessToken(config.password)) {
      throw invalid();
    }
    selected['password'] = password;
    final replacement = await _encrypt(accountId, utf8.encode(jsonEncode(auth)));
    if (!store.compareAndSwapAuthData(accountId, ciphertext, replacement)) {
      throw MailValidationError('Account credentials changed; retry');
    }
  }

  Future<AccountProxySetting> getAccountProxySetting(String accountId) async {
    final account = store.getFullAccount(accountId);
    if (account == null) throw StateError('Account not found: $accountId');
    if (account.provider != 'imap' && account.provider != 'pop3') {
      throw StateError(
        'Use the OAuth account proxy commands for Gmail and Outlook accounts',
      );
    }
    final decrypted = await creds.loadAccountAuthData(accountId);
    if (decrypted == null) {
      return const AccountProxySetting(mode: AccountProxyMode.inherit, proxy: null);
    }
    return accountProxySettingFromCredentials(
      deserializeAccountCredentials(decrypted),
    );
  }

  Future<void> updateAccountProxySetting(
    String accountId,
    AccountProxyMode mode,
    String? proxyHost,
    int? proxyPort,
  ) async {
    final account = store.getFullAccount(accountId);
    if (account == null) throw StateError('Account not found: $accountId');
    if (account.provider != 'imap' && account.provider != 'pop3') {
      throw StateError(
        'Use the OAuth account proxy commands for Gmail and Outlook accounts',
      );
    }
    final setting = accountProxySettingFromParts(mode, proxyHost, proxyPort, 'Account proxy');
    final decrypted = await creds.loadAccountAuthData(accountId);
    if (decrypted == null) {
      throw StateError('No auth data found for account $accountId');
    }
    final credentials = deserializeAccountCredentials(decrypted);
    setAccountProxySettingOnCredentials(credentials, setting);
    await creds.storeAccountAuthData(
      accountId,
      serializeUpdatedCredentials(decrypted, credentials),
    );
  }

  FullAccountRecord updateAccountColor(
    String accountId,
    String expectedEmail,
    String? expectedColor,
    String color,
  ) {
    validateAccountColor(color);
    if (!store.compareExchangeAccountColor(accountId, expectedEmail, expectedColor, color)) {
      throw MailValidationError('Account changed; refresh the account list and retry');
    }
    final account = store.getFullAccount(accountId);
    if (account == null) {
      throw MailValidationError('Account is no longer available');
    }
    return account;
  }

  /// delete_account: no credentials are decrypted and no provider
  /// connection is needed; hosts stop sync first.
  List<String> deleteAccount(String accountId) =>
      store.deleteAccountWithMessageIds(accountId);

  List<String> deleteAccountExpected(String accountId, String expectedEmail) {
    final account = store.getFullAccount(accountId);
    if (account == null) return const [];
    if (account.email != expectedEmail) {
      throw MailValidationError('Account changed; refresh the account list and retry');
    }
    return store.deleteAccountWithMessageIds(accountId);
  }
}

// ---------------------------------------------------------------------------
// OAuth identity (oauth/identity.rs)

class OAuthIdentityPreview {
  const OAuthIdentityPreview({
    required this.accountId,
    required this.previousEmail,
    required this.identity,
  });

  final String accountId;
  final String previousEmail;
  final OAuthMailboxIdentity identity;
}

typedef OAuthIdentityFetcher = Future<OAuthMailboxIdentity> Function(
  String provider,
  ResolvedOAuthAuth auth,
);

class OAuthIdentityService {
  OAuthIdentityService(
    this.store,
    this.oauth, {
    required this.loadConfig,
    OAuthIdentityFetcher? fetcher,
  }) : fetcher = fetcher ?? fetchMailboxIdentity;

  final PebbleStoreWriter store;
  final OAuthService oauth;
  final OAuthConfig Function(String provider) loadConfig;
  final OAuthIdentityFetcher fetcher;

  Future<OAuthIdentityPreview> previewOAuthIdentity(String accountId) =>
      _inspect(accountId, null);

  Future<FullAccountRecord> applyOAuthIdentity(OAuthIdentityPreview expected) async {
    await _inspect(expected.accountId, expected);
    final account = store.getFullAccount(expected.accountId);
    if (account == null) throw MailValidationError('Account not found');
    return account;
  }

  Future<OAuthIdentityPreview> _inspect(
    String accountId,
    OAuthIdentityPreview? expected,
  ) {
    return _inspectInner(accountId, expected).timeout(
      const Duration(seconds: 45),
      onTimeout: () => throw SendNetworkError('Mailbox verification timed out'),
    );
  }

  Future<OAuthIdentityPreview> _inspectInner(
    String accountId,
    OAuthIdentityPreview? expected,
  ) async {
    final before = _oauthAccount(accountId);
    final provider = before.provider;
    await oauth.ensureAuth(accountId, () => loadConfig(provider));
    final account = _oauthAccount(accountId);
    if (account.provider != before.provider || account.email != before.email) {
      throw MailValidationError('Account changed during mailbox verification');
    }
    final stored = await oauth.readStored(accountId);
    if (stored == null) throw StateError('Account authorization is missing');
    final resolved = ResolvedOAuthAuth(
      tokens: stored.toTokens(),
      proxy: await oauth.effectiveProxy(stored),
    );
    final identity = await fetcher(provider, resolved);
    if (expected != null) {
      if (expected.accountId != accountId ||
          expected.previousEmail != account.email ||
          expected.identity.subject != identity.subject ||
          expected.identity.email != identity.email) {
        throw MailValidationError(
          'Mailbox details changed since the preview. Verify the mailbox again.',
        );
      }
      store.applyVerifiedOAuthIdentity(
        accountId,
        account.email,
        OAuthIdentityRecord(
          subject: identity.subject,
          email: identity.email,
          displayName: identity.displayName,
        ),
        true,
      );
    }
    return OAuthIdentityPreview(
      accountId: accountId,
      previousEmail: account.email,
      identity: identity,
    );
  }

  FullAccountRecord _oauthAccount(String accountId) {
    final account = store.getFullAccount(accountId);
    if (account == null) throw StateError('Account not found: $accountId');
    if (account.provider != 'gmail' && account.provider != 'outlook') {
      throw UnsupportedProviderError(account.provider);
    }
    return account;
  }
}
