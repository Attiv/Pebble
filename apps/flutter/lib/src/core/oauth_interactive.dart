// Interactive OAuth authorization (port of pebble-mail
// oauth/interactive.rs and the pebble-oauth crate's config,
// start/complete flow and redirect listener).
//
// An authorization attempt is one-use and cancellable, with a
// five-minute lifetime: begin() binds the loopback redirect
// listener (desktop) or fixes the mobile custom-scheme route,
// builds the PKCE authorization URL, and exchange() waits for
// the browser callback (or validates a mobile callback URL),
// exchanges the code, verifies the mailbox identity, and
// returns a registration the caller saves.
//
// Desktop credentials keep their runtime configuration. iOS Google is a public
// client: only the build's registered identifier and reversed scheme are used;
// desktop .env and client secrets never participate in that flow.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'account_admin.dart';
import 'credential_store.dart';
import 'network_proxy.dart';
import 'mobile_google_oauth.dart';
import 'oauth.dart';
import 'pending.dart';
import 'raw_message.dart';
import 'store_write.dart';
import 'thread.dart';

const mobileOAuthRedirect = 'com.vitta.pebble://oauth/callback';
const authorizationTimeout = Duration(seconds: 300);

bool _hasControl(String value) =>
    value.runes.any((r) => r < 0x20 || (r >= 0x7f && r <= 0x9f));

// ---------------------------------------------------------------------------
// Provider configurations (pebble-oauth config.rs).
// ---------------------------------------------------------------------------

bool isOAuthPlaceholder(String? value) {
  if (value == null) return true;
  final v = value.trim();
  return v.isEmpty ||
      v.toLowerCase() == 'your_client_id' ||
      v.toLowerCase() == 'your_client_secret' ||
      v.endsWith('_PLACEHOLDER');
}

/// dotenv_lookup_from_str: first `KEY=value` line wins, quotes
/// are stripped.
String? dotenvLookup(String contents, String key) {
  for (final rawLine in contents.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final split = line.indexOf('=');
    if (split < 0) continue;
    if (line.substring(0, split).trim() != key) continue;
    var value = line.substring(split + 1).trim();
    if (value.length >= 2) {
      final first = value[0];
      final last = value[value.length - 1];
      if ((first == '"' && last == '"') || (first == "'" && last == "'")) {
        value = value.substring(1, value.length - 1);
      }
    }
    return value;
  }
  return null;
}

String? _dotenvCache;
bool _dotenvLoaded = false;

/// 读取本地 `.env`（2026-12-08）。
///
/// Flutter 端没有 Tauri `build.rs` 的编译期烘焙，OAuth 客户端配置只能来自
/// 进程环境变量或本地 `.env`。此前 `dotenvContents` 从未被传入，从 Finder
/// 启动时 Gmail / Outlook 的 client_id 缺失，token 刷新与同步直接失败。
///
/// 搜索顺序：`PEBBLE_DOTENV` 指定的文件 → [extraDirectories] → `~/.pebble/.env`
/// → macOS 应用支持目录 → 当前目录及其上级 → 可执行文件目录及其上级。
String? loadOAuthDotenv({List<String> extraDirectories = const []}) {
  if (_dotenvLoaded) return _dotenvCache;
  _dotenvLoaded = true;
  final candidates = <String>[];
  final explicit = Platform.environment['PEBBLE_DOTENV']?.trim();
  if (explicit != null && explicit.isNotEmpty) candidates.add(explicit);
  for (final dir in extraDirectories) {
    if (dir.trim().isEmpty) continue;
    candidates.add('$dir${Platform.pathSeparator}.env');
  }
  final home = Platform.environment['HOME'] ?? '';
  if (home.isNotEmpty) {
    candidates.add('$home${Platform.pathSeparator}.pebble${Platform.pathSeparator}.env');
    candidates.add(
      '$home${Platform.pathSeparator}Library${Platform.pathSeparator}'
      'Application Support${Platform.pathSeparator}com.qingj01.pebble'
      '${Platform.pathSeparator}.env',
    );
  }
  for (final start in <String>[
    Directory.current.path,
    File(Platform.resolvedExecutable).parent.path,
  ]) {
    var dir = start;
    for (var depth = 0; depth < 5; depth++) {
      candidates.add('$dir${Platform.pathSeparator}.env');
      final parent = Directory(dir).parent.path;
      if (parent == dir) break;
      dir = parent;
    }
  }
  for (final path in candidates) {
    try {
      final file = File(path);
      if (!file.existsSync()) continue;
      final contents = file.readAsStringSync();
      if (contents.trim().isEmpty) continue;
      _dotenvCache = contents;
      return _dotenvCache;
    } catch (_) {}
  }
  return null;
}

String _oauthConfigValue(String key, String? dotenvContents, String placeholder) {
  final env = Platform.environment[key];
  if (!isOAuthPlaceholder(env)) return env!;
  if (dotenvContents != null) {
    final fromDotenv = dotenvLookup(dotenvContents, key);
    if (!isOAuthPlaceholder(fromDotenv)) return fromDotenv!;
  }
  return placeholder;
}

String? _oauthOptionalValue(String key, String? dotenvContents) {
  final value = _oauthConfigValue(key, dotenvContents, '');
  return isOAuthPlaceholder(value) ? null : value;
}

String? _mobileRedirectUri(String envKey) {
  if (Platform.isIOS || Platform.isAndroid) {
    final value = Platform.environment[envKey]?.trim();
    if (value != null && value.isNotEmpty) return value;
    return mobileOAuthRedirect;
  }
  return null;
}

/// config_for_provider: the built-in Gmail/Outlook OAuth app
/// configurations, validated.
OAuthConfig oauthConfigForProvider(String provider, {String? dotenvContents, bool? isiOS, String iosPrefix = iosGoogleClientPrefix}) {
  final nativeGoogle = provider.toLowerCase() == 'gmail' && (isiOS ?? Platform.isIOS);
  final nativeId = nativeGoogle ? iosGoogleClientId(iosPrefix) : null;
  if (nativeGoogle && nativeId == null) throw SignInIssue.configuration;
  final OAuthConfig config;
  switch (provider.toLowerCase()) {
    case 'gmail':
      config = OAuthConfig(
        clientId: nativeId ?? _oauthConfigValue(
            'GOOGLE_CLIENT_ID', dotenvContents, 'GOOGLE_CLIENT_ID_PLACEHOLDER'),
        clientSecret: nativeGoogle ? null : _oauthOptionalValue('GOOGLE_CLIENT_SECRET', dotenvContents),
        authUrl: 'https://accounts.google.com/o/oauth2/v2/auth',
        tokenUrl: 'https://oauth2.googleapis.com/token',
        scopes: const [
          'https://mail.google.com/',
          'https://www.googleapis.com/auth/userinfo.email',
          'https://www.googleapis.com/auth/userinfo.profile',
        ],
        authParams: const [('access_type', 'offline'), ('prompt', 'consent')],
        redirectPort: 0,
        redirectUriOverride: nativeGoogle ? googleIosRedirectFor(nativeId) : _mobileRedirectUri('GOOGLE_MOBILE_REDIRECT_URI'),
      );
    case 'outlook':
      config = OAuthConfig(
        clientId: _oauthConfigValue('MICROSOFT_CLIENT_ID', dotenvContents,
            'MICROSOFT_CLIENT_ID_PLACEHOLDER'),
        clientSecret:
            _oauthOptionalValue('MICROSOFT_CLIENT_SECRET', dotenvContents),
        authUrl: 'https://login.microsoftonline.com/common/oauth2/v2.0/authorize',
        tokenUrl: 'https://login.microsoftonline.com/common/oauth2/v2.0/token',
        scopes: const [
          'https://graph.microsoft.com/Mail.ReadWrite',
          'https://graph.microsoft.com/Mail.Send',
          'https://graph.microsoft.com/User.Read',
          'offline_access',
        ],
        authParams: const [],
        redirectPort: 0,
        redirectUriOverride:
            _mobileRedirectUri('MICROSOFT_MOBILE_REDIRECT_URI'),
      );
    default:
      throw UnsupportedProviderError('Unknown OAuth provider: $provider');
  }
  if (isOAuthPlaceholder(config.clientId)) {
    throw StateError(
        "OAuth client_id for '$provider' is not configured. Set the appropriate environment variable before starting the OAuth flow.");
  }
  final secret = config.clientSecret;
  if (secret != null && isOAuthPlaceholder(secret)) {
    throw StateError(
        "OAuth client_secret for '$provider' is not configured. Set the appropriate environment variable before starting the OAuth flow.");
  }
  return config;
}

// ---------------------------------------------------------------------------
// Redirect listener (pebble-oauth redirect.rs).
// ---------------------------------------------------------------------------

const oauthSuccessHtml = '<!DOCTYPE html>\n'
    '<html><head><title>Pebble</title></head>\n'
    '<body style="font-family:sans-serif;text-align:center;padding:3rem">\n'
    '<h2>Authentication successful</h2>\n'
    '<p>You can close this tab and return to Pebble.</p>\n'
    '</body></html>';

class OAuthRedirect {
  const OAuthRedirect({required this.code, required this.state});
  final String code;
  final String state;
}

/// A bound loopback listener ready to accept the OAuth redirect.
class BoundRedirectListener {
  BoundRedirectListener._(this._server);

  final HttpServer _server;
  bool _closed = false;

  int get port => _server.port;

  static Future<BoundRedirectListener> bind(int port) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    return BoundRedirectListener._(server);
  }

  /// Waits for the OAuth redirect callback (five-minute timeout)
  /// and answers it with the success page.
  Future<OAuthRedirect> wait() async {
    try {
      final request = await _server.first.timeout(
        authorizationTimeout,
        onTimeout: () => throw OAuthException(
            'OAuth redirect timed out after 5 minutes. Please try again.'),
      );
      final params = request.uri.queryParameters;
      final code = params['code'];
      if (code == null) {
        request.response.statusCode = HttpStatus.badRequest;
        await request.response.close();
        throw OAuthException(
            'Authorization denied or missing code: ${params['error'] ?? 'unknown'}');
      }
      final state = params['state'];
      if (state == null) {
        request.response.statusCode = HttpStatus.badRequest;
        await request.response.close();
        throw OAuthException('Authorization callback missing state');
      }
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.html
        ..headers.set('Connection', 'close')
        ..add(utf8.encode(oauthSuccessHtml));
      await request.response.close();
      return OAuthRedirect(code: code, state: state);
    } finally {
      await close();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      // Graceful first: a force close can destroy a response
      // that was just written before the browser reads it.
      await _server.close().timeout(const Duration(seconds: 2));
    } catch (_) {
      try {
        await _server.close(force: true);
      } catch (_) {}
    }
  }
}

// ---------------------------------------------------------------------------
// Callback validation (interactive.rs).
// ---------------------------------------------------------------------------

bool constantTimeEq(String left, String right) {
  if (left.length != right.length) return false;
  var diff = 0;
  for (var i = 0; i < left.length; i++) {
    diff |= left.codeUnitAt(i) ^ right.codeUnitAt(i);
  }
  return diff == 0;
}

/// validate_mobile_callback: the callback must hit the exact
/// registered route, carry no fragment, and hold exactly one
/// code and one state (and no error parameter).
String validateMobileCallback(
    String callback, String expected, String expectedState) {
  OAuthException invalid() =>
      OAuthException('The authorization callback is invalid');
  if (callback.length > 16 * 1024 || _hasControl(callback)) throw invalid();
  final Uri url;
  try {
    url = Uri.parse(callback);
  } catch (_) {
    throw invalid();
  }
  final route = Uri.parse(expected);
  if (url.hasFragment ||
      url.scheme != route.scheme ||
      url.authority != route.authority || url.hasAuthority != route.hasAuthority ||
      url.host != route.host ||
      url.path != route.path) {
    throw invalid();
  }
  final params = url.queryParametersAll;
  if (params.containsKey('error')) {
    final states = params['state'] ?? const [];
    if (states.length != 1 || !constantTimeEq(states.single, expectedState) || params.containsKey('code') || params['error']!.length != 1) throw invalid();
    throw SignInIssue.denied;
  }
  final codes = params['code'] ?? const [];
  final states = params['state'] ?? const [];
  if (codes.length != 1 || states.length != 1) throw invalid();
  final code = codes.single;
  if (code.isEmpty || _hasControl(code)) throw invalid();
  if (!constantTimeEq(states.single, expectedState)) throw invalid();
  return code;
}

// ---------------------------------------------------------------------------
// The authorization attempt (interactive.rs).
// ---------------------------------------------------------------------------

class _PendingAuthorization {
  _PendingAuthorization({
    required this.manager,
    required this.pkce,
    required this.listener,
    required this.provider,
    required this.displayName,
    required this.accountLabel,
    required this.proxySetting,
    required this.networkProxy,
    required this.redirectUri,
  });

  final OAuthManager manager;
  final PkceState pkce;
  final BoundRedirectListener? listener;
  final String provider;
  final String displayName;
  final String? accountLabel;
  final AccountProxySetting proxySetting;
  final HttpProxyConfig? networkProxy;
  final String redirectUri;
}

/// A verified registration, ready to be saved as an account.
class VerifiedOAuthRegistration {
  const VerifiedOAuthRegistration({
    required this.provider,
    required this.displayName,
    required this.accountLabel,
    required this.identity,
    required this.credentials,
  });

  final String provider;
  final String displayName;
  final String? accountLabel;
  final OAuthMailboxIdentity identity;
  final StoredOAuthAuthData credentials;

  Future<FullAccountRecord> save(AccountAdminService admin, PebbleStoreWriter store, {String? reconnectAccountId}) async {
    if (reconnectAccountId == null) return registerVerifiedOAuthAccount(
          admin, store, provider, displayName, accountLabel, identity, credentials);
    final selected = store.getFullAccount(reconnectAccountId);
    if (selected == null || selected.provider != provider || selected.email.toLowerCase() != identity.email.toLowerCase()) throw SignInIssue.identity;
    try {
      await admin.reconnectVerifiedOAuth(selected, identity, credentials);
    } on MailValidationError { throw SignInIssue.identity; }
    return store.getFullAccount(selected.id)!;
  }
}

/// register_verified_oauth_account: Gmail prefers the trimmed
/// sender name the user typed; other providers prefer the
/// verified provider name.
Future<FullAccountRecord> registerVerifiedOAuthAccount(
  AccountAdminService admin,
  PebbleStoreWriter store,
  String provider,
  String displayName,
  String? accountLabel,
  OAuthMailboxIdentity identity,
  StoredOAuthAuthData credentials,
) async {
  final slug = provider.toLowerCase();
  if (slug != 'gmail' && slug != 'outlook') {
    throw MailValidationError('Unsupported OAuth provider');
  }
  final String name;
  if (slug == 'gmail' && displayName.trim().isNotEmpty) {
    name = displayName.trim();
  } else {
    final identityName = identity.displayName;
    name = (identityName != null && identityName.isNotEmpty)
        ? identityName
        : displayName;
  }
  final now = PebbleStoreWriter.nowSeconds();
  final placeholder = store.reconnectablePlaceholder(slug, identity.email);
  final record = placeholder ?? FullAccountRecord(
    id: newId(),
    email: identity.email,
    displayName: name,
    color: defaultAccountColor(store.listFullAccounts(), identity.email),
    provider: slug,
    createdAt: now,
    updatedAt: now,
    accountLabel: normalizeAccountLabel(accountLabel),
    providerDisplayName: identity.displayName,
  );
  await admin.createOAuthAccount(record, identity, credentials,
      reconnectPlaceholder: placeholder != null);
  return store.getFullAccount(record.id)!;
}

class OAuthAuthorization {
  OAuthAuthorization._({
    required this.authorizationUrl,
    required this.redirectUri,
    required _PendingAuthorization pending,
  })  : _started = DateTime.now(),
        _pending = pending;

  final String authorizationUrl;
  final String redirectUri;
  final DateTime _started;
  _PendingAuthorization? _pending;
  BoundRedirectListener? _activeListener;
  bool _cancelled = false;
  final Completer<void> _cancelSignal = Completer<void>();

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    final pending = _pending;
    _pending = null;
    pending?.listener?.close();
    _activeListener?.close();
    if (!_cancelSignal.isCompleted) _cancelSignal.complete();
  }

  void ensureActive() {
    if (_cancelled ||
        DateTime.now().difference(_started) >= authorizationTimeout) {
      throw OAuthException('Authorization was cancelled or expired');
    }
  }

  /// Consumes the attempt: waits for the callback, exchanges
  /// the code and verifies the mailbox identity. Races the
  /// cancellation signal and the remaining lifetime.
  Future<VerifiedOAuthRegistration> exchange({
    String? callbackUrl,
    Future<OAuthMailboxIdentity> Function(
            String provider, ResolvedOAuthAuth auth)?
        fetchIdentity,
  }) async {
    ensureActive();
    final pending = _pending;
    if (pending == null) {
      throw OAuthException('Authorization has already been consumed');
    }
    _pending = null;
    _activeListener = pending.listener;
    final race = Completer<VerifiedOAuthRegistration>();
    _runExchange(pending, callbackUrl, fetchIdentity).then((value) {
      if (!race.isCompleted) race.complete(value);
    }, onError: (Object e, StackTrace s) {
      if (!race.isCompleted) race.completeError(e, s);
    });
    _cancelSignal.future.then((_) {
      if (!race.isCompleted) {
        race.completeError(OAuthException('Authorization was cancelled'));
      }
    });
    final remaining =
        authorizationTimeout - DateTime.now().difference(_started);
    return race.future.timeout(
      remaining.isNegative ? Duration.zero : remaining,
      onTimeout: () => throw OAuthException('Authorization timed out'),
    );
  }

  Future<VerifiedOAuthRegistration> _runExchange(
    _PendingAuthorization pending,
    String? callbackUrl,
    Future<OAuthMailboxIdentity> Function(
            String provider, ResolvedOAuthAuth auth)?
        fetchIdentity,
  ) async {
    final String code;
    final listener = pending.listener;
    if (listener != null) {
      if (callbackUrl != null) {
        throw OAuthException('Unexpected browser callback');
      }
      final OAuthRedirect redirect;
      try {
        redirect = await listener.wait();
      } catch (_) {
        throw OAuthException('The browser callback did not finish');
      }
      if (!constantTimeEq(redirect.state, pending.pkce.csrfToken)) {
        throw OAuthException('Authorization state mismatch');
      }
      code = redirect.code;
    } else {
      try { code = validateMobileCallback(callbackUrl ?? '', redirectUri, pending.pkce.csrfToken); }
      on OAuthException { throw SignInIssue.callback; }
    }
    final OAuthTokens tokens;
    try {
      tokens = await pending.manager.exchangeCode(
        code,
        pending.pkce,
        redirectUriOverride: pending.redirectUri,
      );
    } on SignInIssue { rethrow;
    } catch (_) {
      throw SignInIssue.denied;
    }
    ensureActive();
    final fetcher = fetchIdentity ?? fetchMailboxIdentity;
    final identity = await fetcher(
      pending.provider,
      ResolvedOAuthAuth(tokens: tokens, proxy: pending.networkProxy),
    );
    ensureActive();
    return VerifiedOAuthRegistration(
      provider: pending.provider,
      displayName: pending.displayName,
      accountLabel: pending.accountLabel,
      identity: identity,
      credentials: StoredOAuthAuthData(
        oauthClientId: pending.manager.config.clientId,
        accessToken: tokens.accessToken,
        refreshToken: tokens.refreshToken,
        expiresAt: tokens.expiresAt,
        scopes: tokens.scopes,
        proxyMode: pending.proxySetting.mode,
        proxy: pending.proxySetting.proxy,
      ),
    );
  }
}

/// begin_oauth_authorization.
class OAuthInteractiveService {
  OAuthInteractiveService(this.store, this.creds,
      {OAuthConfig Function(String provider)? configFor, http.Client? client, bool? ios})
      : _configFor = configFor ?? ((provider) => oauthConfigForProvider(provider)),
        _ios = ios ?? Platform.isIOS,
        _client = client;

  final bool _ios;
  final PebbleStoreWriter store;
  final CredentialStore creds;
  final OAuthConfig Function(String provider) _configFor;
  final http.Client? _client;

  Future<OAuthAuthorization> begin(
    String provider, {
    required String displayName,
    String? accountLabel,
    required AccountProxySetting proxy,
  }) async {
    if (utf8.encode(displayName).length > 1024 || _hasControl(displayName)) {
      throw MailValidationError('Invalid sender name');
    }
    final label = normalizeAccountLabel(accountLabel);
    final slug = provider.toLowerCase();
    var config = _configFor(slug);
    final proxySetting = accountProxySettingFromParts(
      proxy.mode,
      proxy.proxy?.host,
      proxy.proxy?.port,
      'OAuth proxy',
    );
    final global = await getGlobalProxy(creds);
    final networkProxy = resolveEffectiveProxySetting(
        proxySetting.mode, proxySetting.proxy, global);

    BoundRedirectListener? listener;
    final String redirectUri;
    if (_ios || Platform.isAndroid) {
      final redirect = config.redirectUriOverride ?? mobileOAuthRedirect;
      final allowed = _ios && slug == 'gmail' ? googleIosRedirectFor(config.clientId) : mobileOAuthRedirect;
      if (redirect != allowed) {
        throw MailValidationError(
            'The mobile OAuth redirect is not registered');
      }
      redirectUri = redirect;
    } else {
      try {
        listener = await BoundRedirectListener.bind(config.redirectPort);
      } catch (_) {
        throw OAuthException('The local callback listener is unavailable');
      }
      config = OAuthConfig(
        clientId: config.clientId,
        clientSecret: config.clientSecret,
        authUrl: config.authUrl,
        tokenUrl: config.tokenUrl,
        scopes: config.scopes,
        authParams: config.authParams,
        redirectPort: listener.port,
        redirectUriOverride: null,
      );
      redirectUri = 'http://127.0.0.1:${listener.port}/callback';
    }

    final manager = OAuthManager(config, client: _client);
    final String authorizationUrl;
    final PkceState pkce;
    try {
      final started = await manager.startAuth();
      authorizationUrl = started.$1;
      pkce = started.$2;
    } catch (_) {
      await listener?.close();
      throw OAuthException('Authorization could not be started');
    }
    return OAuthAuthorization._(
      authorizationUrl: authorizationUrl,
      redirectUri: redirectUri,
      pending: _PendingAuthorization(
        manager: manager,
        pkce: pkce,
        listener: listener,
        provider: slug,
        displayName: displayName,
        accountLabel: label,
        proxySetting: proxySetting,
        networkProxy: networkProxy,
        redirectUri: redirectUri,
      ),
    );
  }
}
