/// Stored OAuth credentials and refresh operations; port of
/// crates/pebble-mail/src/oauth.rs and the refresh path of
/// crates/pebble-oauth. The host supplies the per-provider
/// OAuthConfig (client ids and endpoints are app configuration).
/// HTTP runs on package:http, so the account proxy policy is
/// resolved and reported but not applied to the wire (no SOCKS
/// support in the Dart HTTP stack — same gap as the providers).
library;

import 'dart:convert';

import 'mobile_google_oauth.dart';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;

import 'compose.dart';
import 'credential_store.dart';
import 'models.dart';
import 'network_proxy.dart';
import 'pending.dart';
import 'raw_message.dart';

int nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

class OAuthConfig {
  const OAuthConfig({
    required this.clientId,
    this.clientSecret,
    required this.authUrl,
    required this.tokenUrl,
    this.scopes = const [],
    this.authParams = const [],
    this.redirectPort = 0,
    this.redirectUriOverride,
  });

  final String clientId;
  final String? clientSecret;
  final String authUrl;
  final String tokenUrl;
  final List<String> scopes;
  final List<(String, String)> authParams;
  final int redirectPort;
  final String? redirectUriOverride;
}

class OAuthTokens {
  const OAuthTokens({
    required this.accessToken,
    this.refreshToken,
    this.expiresAt,
    this.scopes = const [],
  });

  final String accessToken;
  final String? refreshToken;
  final int? expiresAt;
  final List<String> scopes;
}

class OAuthException implements Exception {
  OAuthException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// OAuthManager (pebble-oauth): refresh-token exchange against
/// the provider token endpoint.
/// Upper bound for a token request. A dead connection during refresh
/// would otherwise stall every sync pass for this account.
const oauthRequestTimeout = Duration(seconds: 30);

class OAuthManager {
  OAuthManager(this.config, {http.Client? client, Duration? requestTimeout})
      : _client = client ?? http.Client(),
        _requestTimeout = requestTimeout ?? oauthRequestTimeout;

  final OAuthConfig config;
  final http.Client _client;
  final Duration _requestTimeout;

  Future<OAuthTokens> refreshToken(String refreshToken) async {
    final body = <String, String>{
      'grant_type': 'refresh_token',
      'refresh_token': refreshToken,
      'client_id': config.clientId,
    };
    final secret = config.clientSecret;
    if (secret != null && secret.isNotEmpty) body['client_secret'] = secret;
    final http.Response response;
    try {
      response = await _client
          .post(Uri.parse(config.tokenUrl), body: body)
          .timeout(_requestTimeout);
    } catch (e) {
      throw SignInIssue.network;
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      Object? payload;
      try { payload = jsonDecode(response.body); } on FormatException { /* Redacted response. */ }
      if (response.statusCode >= 500 || response.statusCode == 429) throw SignInIssue.network;
      if (payload is Map && const {'invalid_client','unauthorized_client'}.contains(payload['error'])) throw SignInIssue.configuration;
      throw SignInIssue.needsReauth;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (e) {
      throw OAuthException('Refresh failed: invalid token response: $e');
    }
    if (decoded is! Map<String, dynamic>) {
      throw OAuthException('Refresh failed: invalid token response');
    }
    final access = decoded['access_token'];
    if (access is! String || access.isEmpty) {
      throw OAuthException('Refresh failed: token response has no access_token');
    }
    final expiresIn = (decoded['expires_in'] as num?)?.toInt();
    final scopeRaw = decoded['scope'];
    return OAuthTokens(
      accessToken: access,
      refreshToken: (decoded['refresh_token'] as String?) ?? refreshToken,
      expiresAt: expiresIn == null ? null : nowSeconds() + expiresIn,
      scopes: scopeRaw is String
          ? scopeRaw.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList()
          : const [],
    );
  }

  /// The redirect URI this manager's config resolves to
  /// (pebble-oauth parse_urls): the override when non-blank,
  /// else the desktop loopback URI for the configured port.
  String get redirectUri {
    final override = config.redirectUriOverride?.trim();
    if (override != null && override.isNotEmpty) return override;
    return 'http://127.0.0.1:${config.redirectPort}/callback';
  }

  /// start_auth (pebble-oauth): build the authorization URL and
  /// the PKCE state to complete the flow with.
  Future<(String, PkceState)> startAuth() async {
    final pkce = await PkceState.generate();
    final params = <String, String>{
      'response_type': 'code',
      'client_id': config.clientId,
      'redirect_uri': redirectUri,
      if (config.scopes.isNotEmpty) 'scope': config.scopes.join(' '),
      'state': pkce.csrfToken,
      'code_challenge': pkce.challenge,
      'code_challenge_method': 'S256',
      for (final (name, value) in config.authParams) name: value,
    };
    final url = Uri.parse(config.authUrl).replace(queryParameters: params);
    return (url.toString(), pkce);
  }

  /// complete_auth (pebble-oauth): exchange the authorization
  /// code for tokens. The client secret travels in the request
  /// body when configured, mirroring refreshToken (oauth2-rs
  /// would use HTTP Basic auth instead; providers accept the
  /// body form).
  Future<OAuthTokens> exchangeCode(
    String code,
    PkceState pkce, {
    String? redirectUriOverride,
  }) async {
    final body = <String, String>{
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': redirectUriOverride ?? redirectUri,
      'client_id': config.clientId,
      'code_verifier': pkce.verifier,
    };
    final secret = config.clientSecret;
    if (secret != null && secret.isNotEmpty) body['client_secret'] = secret;
    final http.Response response;
    try {
      response = await _client
          .post(Uri.parse(config.tokenUrl), body: body)
          .timeout(_requestTimeout);
    } catch (e) {
      throw SignInIssue.network;
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      Object? body;
      try { body = jsonDecode(response.body); } on FormatException { /* Non-JSON proxy response. */ }
      if (response.statusCode >= 500 || response.statusCode == 429) throw SignInIssue.network;
      if (body is Map && const {'invalid_client','unauthorized_client','redirect_uri_mismatch'}.contains(body['error'])) throw SignInIssue.configuration;
      throw SignInIssue.denied;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (e) {
      throw OAuthException('Token exchange failed: invalid token response: $e');
    }
    if (decoded is! Map<String, dynamic>) {
      throw OAuthException('Token exchange failed: invalid token response');
    }
    final access = decoded['access_token'];
    if (access is! String || access.isEmpty) {
      throw OAuthException(
          'Token exchange failed: token response has no access_token');
    }
    final expiresIn = (decoded['expires_in'] as num?)?.toInt();
    final scopeRaw = decoded['scope'];
    return OAuthTokens(
      accessToken: access,
      refreshToken: decoded['refresh_token'] as String?,
      expiresAt: expiresIn == null ? null : nowSeconds() + expiresIn,
      scopes: scopeRaw is String
          ? scopeRaw.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList()
          : const [],
    );
  }
}

/// PKCE verifier + CSRF state (pebble-oauth pkce.rs): both are
/// 32 random bytes, base64url-encoded without padding; the
/// challenge is the base64url SHA-256 of the verifier.
class PkceState {
  const PkceState({
    required this.verifier,
    required this.csrfToken,
    required this.challenge,
  });

  final String verifier;
  final String csrfToken;
  final String challenge;

  static String _randomToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  static Future<PkceState> generate() async {
    final verifier = _randomToken();
    final digest = await Sha256().hash(utf8.encode(verifier));
    return PkceState(
      verifier: verifier,
      csrfToken: _randomToken(),
      challenge: base64Url.encode(digest.bytes).replaceAll('=', ''),
    );
  }
}

/// StoredOAuthAuthData: the OAuth account's encrypted auth blob.
class StoredOAuthAuthData {
  StoredOAuthAuthData({
    this.oauthClientId,
    required this.accessToken,
    this.refreshToken,
    this.expiresAt,
    this.scopes = const [],
    this.proxyMode = AccountProxyMode.inherit,
    this.proxy,
  });

  final String? oauthClientId;
  String accessToken;
  String? refreshToken;
  int? expiresAt;
  List<String> scopes;
  AccountProxyMode proxyMode;
  HttpProxyConfig? proxy;

  OAuthTokens toTokens() => OAuthTokens(
        accessToken: accessToken,
        refreshToken: refreshToken,
        expiresAt: expiresAt,
        scopes: scopes,
      );

  Map<String, dynamic> toJson() => {
        if (oauthClientId != null) 'oauth_client_id': oauthClientId,
        'access_token': accessToken,
        if (refreshToken != null) 'refresh_token': refreshToken,
        if (expiresAt != null) 'expires_at': expiresAt,
        'scopes': scopes,
        if (proxyMode != AccountProxyMode.inherit) 'proxy_mode': proxyMode.name,
        if (proxy != null) 'proxy': proxy!.toJson(),
      };

  static StoredOAuthAuthData fromJson(Map<String, dynamic> json) {
    final access = json['access_token'];
    if (access is! String) {
      throw const FormatException('missing access_token');
    }
    final scopesRaw = json['scopes'];
    return StoredOAuthAuthData(
      oauthClientId: json['oauth_client_id'] as String?,
      accessToken: access,
      refreshToken: json['refresh_token'] as String?,
      expiresAt: (json['expires_at'] as num?)?.toInt(),
      scopes: scopesRaw is List
          ? [for (final s in scopesRaw) if (s is String) s]
          : const [],
      proxyMode: accountProxyModeFromJson(json['proxy_mode']),
      proxy: HttpProxyConfig.fromJson(json['proxy']),
    );
  }
}

class ResolvedOAuthAuth {
  const ResolvedOAuthAuth({required this.tokens, required this.proxy});
  final OAuthTokens tokens;
  final HttpProxyConfig? proxy;
}

class OAuthService {
  OAuthService(this.creds, {http.Client? client, this.iosGoogleClient}) : _client = client;
  final String? Function()? iosGoogleClient;

  final CredentialStore creds;
  final http.Client? _client;

  Future<StoredOAuthAuthData?> readStored(String accountId) async {
    final bytes = await creds.loadAccountAuthData(accountId);
    if (bytes == null) return null;
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map<String, dynamic>) {
        return StoredOAuthAuthData.fromJson(decoded);
      }
      throw const FormatException('not a JSON object');
    } catch (e) {
      throw StateError('Failed to parse OAuth auth data: $e');
    }
  }

  Future<void> persistStored(String accountId, StoredOAuthAuthData stored) {
    return creds.storeAccountAuthData(
      accountId,
      utf8.encode(jsonEncode(stored.toJson())),
    );
  }

  /// persist_oauth_tokens_raw: refreshed tokens keep the stored
  /// proxy policy.
  Future<void> persistTokens(String accountId, OAuthTokens tokens) async {
    final existing = await readStored(accountId);
    await persistStored(
      accountId,
      StoredOAuthAuthData(
        accessToken: tokens.accessToken,
        refreshToken: tokens.refreshToken,
        expiresAt: tokens.expiresAt,
        scopes: tokens.scopes,
        oauthClientId: existing?.oauthClientId,
        proxyMode: existing?.proxyMode ?? AccountProxyMode.inherit,
        proxy: existing?.proxy,
      ),
    );
  }

  Future<HttpProxyConfig?> effectiveProxy(StoredOAuthAuthData stored) async {
    final global = await getGlobalProxy(creds);
    return resolveEffectiveProxySetting(stored.proxyMode, stored.proxy, global);
  }

  /// decode_oauth_account_tokens.
  Future<({String accessToken, String? refreshToken, int? expiresAt, HttpProxyConfig? proxy})>
      decodeAccountTokens(String accountId) async {
    final stored = await readStored(accountId);
    if (stored == null) {
      throw StateError('No auth data for account $accountId');
    }
    return (
      accessToken: stored.accessToken,
      refreshToken: stored.refreshToken,
      expiresAt: stored.expiresAt,
      proxy: await effectiveProxy(stored),
    );
  }

  /// ensure_account_oauth_auth: refresh only when a refresh token
  /// exists and the access token expires within five minutes;
  /// the config is loaded lazily, only for an actual refresh.
  Future<ResolvedOAuthAuth> ensureAuth(
    String accountId,
    OAuthConfig Function() loadConfig,
  ) async {
    final stored = await readStored(accountId);
    if (stored == null) {
      if (iosGoogleClient != null && creds.store.getFullAccount(accountId)?.provider == 'gmail') throw SignInIssue.needsReauth;
      throw StateError('No auth data found for account $accountId');
    }
    if (iosGoogleClient != null && creds.store.getFullAccount(accountId)?.provider == 'gmail') {
      final local = iosGoogleClient!();
      if (local == null) throw SignInIssue.configuration;
      if (stored.oauthClientId != local || ((stored.refreshToken?.isEmpty ?? true) && stored.expiresAt != null && stored.expiresAt! <= nowSeconds())) throw SignInIssue.needsReauth;
    }
    final proxy = await effectiveProxy(stored);
    var tokens = stored.toTokens();
    final needsRefresh = tokens.refreshToken != null &&
        tokens.expiresAt != null &&
        tokens.expiresAt! - nowSeconds() < 300;
    if (needsRefresh) {
      final manager = OAuthManager(loadConfig(), client: _client);
      final OAuthTokens pair;
      try {
        pair = await manager.refreshToken(tokens.refreshToken!);
      } on OAuthException catch (e) {
        throw OAuthException('Token refresh failed: ${e.message}');
      }
      tokens = OAuthTokens(
        accessToken: pair.accessToken,
        refreshToken: pair.refreshToken ?? tokens.refreshToken,
        expiresAt: pair.expiresAt,
        scopes: pair.scopes,
      );
      await persistTokens(accountId, tokens);
    }
    return ResolvedOAuthAuth(tokens: tokens, proxy: proxy);
  }

  /// build_oauth_token_refresher (gmail_sync TokenRefresher
  /// shape): every call re-reads the stored refresh token because
  /// providers rotate it; without one, the fallback access token
  /// is returned as-is.
  Future<(String, int?)> Function() buildTokenRefresher(
    String accountId,
    OAuthConfig config,
    String fallbackAccessToken,
    String? initialRefreshToken,
  ) {
    if (initialRefreshToken == null) {
      return () async => (fallbackAccessToken, null);
    }
    final initial = initialRefreshToken;
    return () async {
      var refreshToken = initial;
      final stored = await readStored(accountId);
      if (stored != null && stored.refreshToken != null) {
        refreshToken = stored.refreshToken!;
      }
      final manager = OAuthManager(config, client: _client);
      final OAuthTokens pair;
      try {
        pair = await manager.refreshToken(refreshToken);
      } on OAuthException catch (e) {
        throw OAuthException('Token refresh failed: ${e.message}');
      }
      final tokens = OAuthTokens(
        accessToken: pair.accessToken,
        refreshToken: pair.refreshToken ?? refreshToken,
        expiresAt: pair.expiresAt,
        scopes: pair.scopes,
      );
      await persistTokens(accountId, tokens);
      return (pair.accessToken, pair.expiresAt);
    };
  }
}

String userinfoUrl(String provider) {
  return switch (provider.toLowerCase()) {
    'gmail' => 'https://www.googleapis.com/oauth2/v2/userinfo',
    'outlook' =>
      'https://graph.microsoft.com/v1.0/me?\$select=mail,userPrincipalName,displayName',
    _ => throw UnsupportedProviderError(provider),
  };
}

String? _nonEmptyJsonString(Map<String, dynamic> value, String field) {
  final raw = value[field];
  if (raw is String) {
    final trimmed = raw.trim();
    if (trimmed.isNotEmpty) return trimmed;
  }
  return null;
}

/// parse_userinfo → (email, display name).
(String, String) parseUserinfo(String provider, Map<String, dynamic> response) {
  final normalized = provider.toLowerCase();
  final String? email;
  switch (normalized) {
    case 'gmail':
      email = _nonEmptyJsonString(response, 'email');
    case 'outlook':
      email = _nonEmptyJsonString(response, 'mail') ??
          _nonEmptyJsonString(response, 'userPrincipalName');
    default:
      throw UnsupportedProviderError(normalized);
  }
  if (email == null) {
    throw OAuthException(
      '$normalized user profile did not include a mailbox address',
    );
  }
  final name = normalized == 'outlook'
      ? (_nonEmptyJsonString(response, 'displayName') ??
          _nonEmptyJsonString(response, 'name') ??
          '')
      : (_nonEmptyJsonString(response, 'name') ??
          _nonEmptyJsonString(response, 'displayName') ??
          '');
  return (email, name);
}

class OAuthMailboxIdentity {
  const OAuthMailboxIdentity({
    required this.subject,
    required this.email,
    this.displayName,
  });
  final String subject;
  final String email;
  final String? displayName;
}

/// parse_mailbox_identity: a UPN alone is not sufficient for
/// Outlook — the actual `mail` address is required.
OAuthMailboxIdentity parseMailboxIdentity(
  String provider,
  Map<String, dynamic> profile,
) {
  final subject = _nonEmptyJsonString(profile, 'id');
  if (subject == null) {
    throw MailValidationError(
      'The provider did not return a stable mailbox identity',
    );
  }
  final String emailField;
  switch (provider) {
    case 'outlook':
      emailField = 'mail';
    case 'gmail':
      emailField = 'email';
    default:
      throw UnsupportedProviderError(provider);
  }
  final email = _nonEmptyJsonString(profile, emailField);
  if (email == null) {
    throw MailValidationError(
      'The provider could not confirm the actual mailbox address. The saved account was not changed.',
    );
  }
  if (provider == 'gmail' && profile['verified_email'] != true) {
    throw MailValidationError('The mailbox address is not verified');
  }
  final (_, parsedName) = parseUserinfo(provider, profile);
  final identity = OAuthMailboxIdentity(
    subject: '$provider:$subject',
    email: email,
    displayName: parsedName.isEmpty ? null : parsedName,
  );
  senderMailboxParts(
    EmailAddress(name: identity.displayName, address: identity.email),
  );
  return identity;
}

/// fetch_mailbox_identity.
Future<OAuthMailboxIdentity> fetchMailboxIdentity(
  String provider,
  ResolvedOAuthAuth auth, {
  http.Client? client,
}) async {
  final url = provider == 'outlook'
      ? 'https://graph.microsoft.com/v1.0/me?\$select=id,mail,userPrincipalName,displayName'
      : userinfoUrl(provider);
  final httpClient = client ?? http.Client();
  final http.Response response;
  try {
    response = await httpClient.get(
      Uri.parse(url),
      headers: {'Authorization': 'Bearer ${auth.tokens.accessToken}'},
    );
  } catch (e) {
    throw SignInIssue.network;
  }
  if (response.statusCode < 200 || response.statusCode >= 300) {
    throw response.statusCode >= 500 || response.statusCode == 429 ? SignInIssue.network : SignInIssue.denied;
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(response.body);
  } catch (e) {
    throw SendNetworkError('Mailbox profile was invalid: $e');
  }
  if (decoded is! Map<String, dynamic>) {
    throw SendNetworkError('Mailbox profile was invalid: not an object');
  }
  return parseMailboxIdentity(provider, decoded);
}
