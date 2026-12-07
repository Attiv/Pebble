/// Decrypt stored mail connection settings without a UI runtime;
/// port of crates/pebble-mail/src/credentials.rs plus the SMTP
/// loader from compose.rs. Encrypted auth data wins; only IMAP
/// falls back to the legacy sync-state copy, and a present-but-
/// invalid encrypted blob is an error, never a fallback trigger.
library;

import 'dart:convert';

import 'credential_store.dart';
import 'imap_provider.dart';
import 'network_proxy.dart';
import 'pop3_provider.dart';
import 'smtp.dart';

/// The account's decrypted auth blob as JSON (null when absent).
Future<Map<String, dynamic>?> loadAuthJson(
  CredentialStore creds,
  String accountId,
) async {
  final decrypted = await creds.loadAccountAuthData(accountId);
  if (decrypted == null) return null;
  return parseAuthJson(decrypted);
}

Future<void> storeAuthJson(
  CredentialStore creds,
  String accountId,
  Map<String, dynamic> value,
) {
  return creds.storeAccountAuthData(accountId, utf8.encode(jsonEncode(value)));
}

Map<String, dynamic> parseAuthJson(List<int> bytes) {
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(bytes));
  } catch (e) {
    throw StateError('Failed to parse config: $e');
  }
  if (decoded is Map<String, dynamic>) return decoded;
  throw StateError('Failed to parse config: not a JSON object');
}

/// The imap-shaped section of an auth blob: the `imap` key when
/// present (even when null, which then fails to deserialize),
/// otherwise the whole blob.
Object? _imapSection(Map<String, dynamic> value) =>
    value.containsKey('imap') ? value['imap'] : value;

ImapConfig _imapConfigFromSection(Object? section, String errorLabel) {
  if (section is Map<String, dynamic>) {
    try {
      return ImapConfig.fromJson(section);
    } catch (e) {
      throw StateError('Failed to deserialize $errorLabel config: $e');
    }
  }
  throw StateError('Failed to deserialize $errorLabel config: invalid type');
}

HttpProxyConfig? _configProxy(String? host, int? port) =>
    (host != null && port != null) ? HttpProxyConfig(host: host, port: port) : null;

ImapConfig _imapWithProxy(ImapConfig config, HttpProxyConfig? proxy) {
  return ImapConfig(
    host: config.host,
    port: config.port,
    username: config.username,
    password: config.password,
    security: config.security,
    acceptInvalidCerts: config.acceptInvalidCerts,
    proxyHost: proxy?.host,
    proxyPort: proxy?.port,
  );
}

/// load_imap_config: decrypt the auth blob's imap section,
/// preserving the legacy sync-state fallback.
Future<ImapConfig> loadImapConfig(CredentialStore creds, String accountId) async {
  final decrypted = await creds.loadAccountAuthData(accountId);
  if (decrypted != null) {
    final value = parseAuthJson(decrypted);
    final mode = accountProxyModeFromAuthValue(value);
    final config = _imapConfigFromSection(_imapSection(value), 'IMAP');
    final proxy = await resolveMailProxyFromMode(
      creds,
      mode,
      _configProxy(config.proxyHost, config.proxyPort),
    );
    return _imapWithProxy(config, proxy);
  }
  // Legacy path: IMAP config used to live inline in sync_state.
  final syncState = creds.store.getSyncStateRaw(accountId);
  if (syncState == null) {
    throw StateError('No config for account $accountId');
  }
  final imapValue = syncState['imap'];
  if (imapValue == null) {
    throw StateError('No IMAP config for account $accountId');
  }
  final config = _imapConfigFromSection(imapValue, 'IMAP');
  final proxy = await resolveMailProxyFromMode(
    creds,
    AccountProxyMode.inherit,
    _configProxy(config.proxyHost, config.proxyPort),
  );
  return _imapWithProxy(config, proxy);
}

/// load_pop3_config: same blob, no sync-state fallback.
Future<Pop3Config> loadPop3Config(CredentialStore creds, String accountId) async {
  final decrypted = await creds.loadAccountAuthData(accountId);
  if (decrypted == null) {
    throw StateError('No POP3 config for account $accountId');
  }
  final value = parseAuthJson(decrypted);
  final mode = accountProxyModeFromAuthValue(value);
  final imap = _imapConfigFromSection(_imapSection(value), 'POP3');
  final proxy = await resolveMailProxyFromMode(
    creds,
    mode,
    _configProxy(imap.proxyHost, imap.proxyPort),
  );
  return Pop3Config(
    host: imap.host,
    port: imap.port,
    username: imap.username,
    password: imap.password,
    security: switch (imap.security) {
      ImapSecurity.tls => Pop3Security.tls,
      ImapSecurity.startTls => Pop3Security.startTls,
      ImapSecurity.plain => Pop3Security.plain,
    },
    acceptInvalidCerts: imap.acceptInvalidCerts,
    proxyHost: proxy?.host,
    proxyPort: proxy?.port,
  );
}

/// load_smtp_config (compose.rs): the auth blob's smtp section.
Future<SmtpConfig> loadSmtpConfig(CredentialStore creds, String accountId) async {
  final decrypted = await creds.loadAccountAuthData(accountId);
  if (decrypted == null) {
    throw StateError('No SMTP config for account $accountId');
  }
  final value = parseAuthJson(decrypted);
  final mode = accountProxyModeFromAuthValue(value);
  final section = value['smtp'];
  if (section is! Map<String, dynamic>) {
    throw StateError('No SMTP config for account $accountId');
  }
  final SmtpConfig config;
  try {
    config = SmtpConfig.fromJson(section);
  } catch (e) {
    throw StateError('Failed to deserialize SMTP config: $e');
  }
  final proxy = await resolveMailProxyFromMode(
    creds,
    mode,
    _configProxy(config.proxyHost, config.proxyPort),
  );
  return SmtpConfig(
    host: config.host,
    port: config.port,
    username: config.username,
    password: config.password,
    security: config.security,
    acceptInvalidCerts: config.acceptInvalidCerts,
    proxyHost: proxy?.host,
    proxyPort: proxy?.port,
  );
}
