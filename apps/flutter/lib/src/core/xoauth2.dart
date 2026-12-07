/// XOAUTH2 refresh for IMAP accounts whose password is an access
/// token; port of crates/pebble-mail/src/xoauth2.rs. SMTP
/// credentials and sibling auth fields are preserved verbatim.
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import 'credential_store.dart';
import 'credentials.dart';
import 'imap_provider.dart';
import 'oauth.dart';
import 'raw_message.dart';

/// Refresh a token this many seconds before it actually expires.
const int refreshSkewSeconds = 300;

/// StoredXOAuth2: refresh material under the auth blob's
/// `xoauth2` key.
class StoredXOAuth2 {
  StoredXOAuth2({
    required this.tenant,
    required this.clientId,
    this.clientSecret,
    required this.refreshToken,
    this.expiresAt = 0,
  });

  String tenant;
  String clientId;
  String? clientSecret;
  String refreshToken;
  int expiresAt;

  String tokenUrl() =>
      'https://login.microsoftonline.com/$tenant/oauth2/v2.0/token';

  bool needsRefresh(int now) => expiresAt - now < refreshSkewSeconds;

  Map<String, dynamic> toJson() => {
        'tenant': tenant,
        'client_id': clientId,
        if (clientSecret != null) 'client_secret': clientSecret,
        'refresh_token': refreshToken,
        'expires_at': expiresAt,
      };

  static StoredXOAuth2 fromJson(Map<String, dynamic> json) {
    final tenant = json['tenant'];
    final clientId = json['client_id'];
    final refreshToken = json['refresh_token'];
    if (tenant is! String || clientId is! String || refreshToken is! String) {
      throw const FormatException('xoauth2 block is missing required fields');
    }
    return StoredXOAuth2(
      tenant: tenant,
      clientId: clientId,
      clientSecret: json['client_secret'] as String?,
      refreshToken: refreshToken,
      expiresAt: (json['expires_at'] as num?)?.toInt() ?? 0,
    );
  }
}

/// rejection_hint: map the actionable AADSTS codes onto the form
/// field that causes them.
String? xoauth2RejectionHint(String body) {
  bool code(String c) => body.contains(c);
  if (code('AADSTS50194')) {
    return 'The app registration is single-tenant, so "common" cannot be used. '
        'Set Tenant ID to the directory (tenant) ID of the organisation that owns the mailbox.';
  }
  if (code('AADSTS700016')) {
    return 'That app registration does not exist in the tenant named by Tenant ID. '
        'Check the Tenant ID and the Application (client) ID.';
  }
  if (code('AADSTS7000215') || code('AADSTS7000218')) {
    return 'The token endpoint rejected the client credentials. Check the client '
        'secret, or leave it blank if the app is registered as a public client.';
  }
  if (code('AADSTS70008') || code('AADSTS700082') || code('AADSTS700084')) {
    return 'The refresh token has expired or been revoked. Sign in again to get a new one.';
  }
  return null;
}

class XOAuth2AuthError implements Exception {
  XOAuth2AuthError(this.message);
  final String message;
  @override
  String toString() => message;
}

class XOAuth2Status {
  const XOAuth2Status({
    required this.imapUsesToken,
    required this.smtpUsesToken,
    required this.hasRefreshToken,
    required this.expiresAt,
    required this.expiresInSeconds,
    required this.tenant,
    required this.clientId,
    required this.hasClientSecret,
  });
  final bool imapUsesToken;
  final bool smtpUsesToken;
  final bool hasRefreshToken;
  final int? expiresAt;
  final int? expiresInSeconds;
  final String? tenant;
  final String? clientId;
  final bool hasClientSecret;
}

String _pick(String supplied, String? stored, String field) {
  final trimmed = supplied.trim();
  if (trimmed.isNotEmpty) return trimmed;
  if (stored != null) return stored;
  throw MailValidationError('$field is required');
}

class XOAuth2Service {
  XOAuth2Service(this.creds, {http.Client? client}) : _client = client;

  final CredentialStore creds;
  final http.Client? _client;

  StoredXOAuth2 _parseBlock(Object? raw) {
    if (raw is Map<String, dynamic>) {
      try {
        return StoredXOAuth2.fromJson(raw);
      } catch (e) {
        throw StateError('Failed to parse xoauth2 block: $e');
      }
    }
    throw StateError('Failed to parse xoauth2 block: invalid type');
  }

  /// ensure_fresh_xoauth2: refresh when close to expiry (or when
  /// forced) and write the new access token into the imap
  /// password. A no-op for accounts without an xoauth2 block.
  Future<void> ensureFresh(
    String accountId, {
    bool force = false,
    String Function(StoredXOAuth2 creds)? tokenUrlOverride,
  }) async {
    final auth = await loadAuthJson(creds, accountId);
    if (auth == null) return;
    final raw = auth['xoauth2'];
    if (raw == null) return;
    final stored = _parseBlock(raw);
    if (!force && !stored.needsRefresh(nowSeconds())) return;
    final url = tokenUrlOverride?.call(stored) ?? stored.tokenUrl();
    final form = <String, String>{
      'grant_type': 'refresh_token',
      'client_id': stored.clientId,
      'refresh_token': stored.refreshToken,
    };
    final secret = stored.clientSecret;
    if (secret != null && secret.isNotEmpty) form['client_secret'] = secret;
    final client = _client ?? http.Client();
    final http.Response response;
    try {
      response = await client.post(Uri.parse(url), body: form);
    } catch (e) {
      throw OAuthException('XOAUTH2 refresh request failed: $e');
    }
    final body = response.body;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      var message = 'XOAUTH2 refresh rejected (${response.statusCode}): $body';
      final hint = xoauth2RejectionHint(body);
      if (hint != null) message = '$message\n\n$hint';
      throw XOAuth2AuthError(message);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } catch (e) {
      throw OAuthException('Malformed token response: $e');
    }
    if (decoded is! Map<String, dynamic>) {
      throw OAuthException('Malformed token response: not an object');
    }
    final access = decoded['access_token'];
    if (access is! String || access.isEmpty) {
      throw OAuthException('Malformed token response: no access_token');
    }
    final expiresIn = (decoded['expires_in'] as num?)?.toInt() ?? 3600;
    stored.expiresAt = nowSeconds() + expiresIn;
    final rotated = decoded['refresh_token'];
    if (rotated is String) stored.refreshToken = rotated;
    final imap = auth['imap'];
    if (imap is! Map<String, dynamic>) {
      throw StateError('Account has no imap section to hold the access token');
    }
    imap['password'] = access;
    auth['xoauth2'] = stored.toJson();
    await storeAuthJson(creds, accountId, auth);
  }

  /// get_xoauth2_status.
  Future<XOAuth2Status> status(String accountId) async {
    final auth = await loadAuthJson(creds, accountId);
    if (auth == null) {
      throw MailValidationError('No auth data for account $accountId');
    }
    bool isToken(String section) {
      final sectionValue = auth[section];
      if (sectionValue is Map) {
        final password = sectionValue['password'];
        if (password is String) return looksLikeAccessToken(password);
      }
      return false;
    }

    final xoauth2 = auth['xoauth2'];
    int? expiresAt;
    String? stored(String key) {
      if (xoauth2 is Map) {
        final value = xoauth2[key];
        if (value is String) return value;
      }
      return null;
    }

    if (xoauth2 is Map) {
      final raw = xoauth2['expires_at'];
      if (raw is num) expiresAt = raw.toInt();
    }
    return XOAuth2Status(
      imapUsesToken: isToken('imap'),
      smtpUsesToken: isToken('smtp'),
      hasRefreshToken: stored('refresh_token') != null,
      expiresAt: expiresAt,
      expiresInSeconds:
          expiresAt == null ? null : expiresAt - nowSeconds(),
      tenant: stored('tenant'),
      clientId: stored('client_id'),
      hasClientSecret: stored('client_secret') != null,
    );
  }

  /// set_xoauth2_refresh: attach refresh material (blank fields
  /// keep stored values), then immediately fetch an access token
  /// into the imap password.
  Future<void> setRefresh(
    String accountId, {
    String? tenant,
    required String clientId,
    String? clientSecret,
    String? refreshToken,
  }) async {
    final auth = await loadAuthJson(creds, accountId);
    if (auth == null) {
      throw MailValidationError('No auth data for account $accountId');
    }
    final raw = auth['xoauth2'];
    final old = raw == null ? null : _parseBlock(raw);
    final credentials = StoredXOAuth2(
      tenant: _pick(tenant ?? '', old?.tenant, 'Tenant ID'),
      clientId: _pick(clientId, old?.clientId, 'Application (client) ID'),
      clientSecret:
          (clientSecret != null && clientSecret.trim().isNotEmpty)
              ? clientSecret
              : old?.clientSecret,
      refreshToken: _pick(refreshToken ?? '', old?.refreshToken, 'Refresh token'),
      expiresAt: 0,
    );
    auth['xoauth2'] = credentials.toJson();
    await storeAuthJson(creds, accountId, auth);
    await ensureFresh(accountId);
  }
}
