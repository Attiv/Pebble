/// Account/global proxy policy and encrypted proxy storage; port
/// of crates/pebble-mail/src/network.rs. The mail-layer proxy is
/// an HTTP proxy config; protocol configs convert at their edges.
library;

import 'dart:convert';

import 'credential_store.dart';

enum AccountProxyMode { inherit, disabled, custom }

AccountProxyMode accountProxyModeFromJson(Object? value) {
  for (final mode in AccountProxyMode.values) {
    if (mode.name == value) return mode;
  }
  return AccountProxyMode.inherit;
}

/// account_proxy_mode_from_auth_value: the auth blob's proxy_mode,
/// defaulting to inherit on anything unrecognized.
AccountProxyMode accountProxyModeFromAuthValue(Map<String, dynamic> value) =>
    accountProxyModeFromJson(value['proxy_mode']);

class HttpProxyConfig {
  const HttpProxyConfig({required this.host, required this.port});

  final String host;
  final int port;

  Map<String, dynamic> toJson() => {'host': host, 'port': port};

  static HttpProxyConfig? fromJson(Object? value) {
    if (value is Map) {
      final host = value['host'];
      final port = value['port'];
      if (host is String && port is num) {
        return HttpProxyConfig(host: host, port: port.toInt());
      }
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      other is HttpProxyConfig && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(host, port);

  @override
  String toString() => 'HttpProxyConfig($host:$port)';
}

/// HttpProxyConfig::validate failures, as plain messages (the
/// Rust callers wrap them in Network errors).
String? validateProxyConfig(HttpProxyConfig proxy) {
  if (proxy.host.trim().isEmpty) return 'Proxy host is required';
  if (proxy.port == 0) return 'Proxy port must be between 1 and 65535';
  return null;
}

/// proxy_config_from_parts: host and port are both-or-neither; a
/// blank host with no port clears the proxy. Failures throw
/// StateError carrying the Rust Network error text.
HttpProxyConfig? proxyConfigFromParts(String? host, int? port, String label) {
  if (host == null && port == null) return null;
  if (host != null && port == null) {
    if (host.trim().isEmpty) return null;
    throw StateError('$label port is required when proxy host is set');
  }
  if (host == null && port != null) {
    throw StateError('$label host is required when proxy port is set');
  }
  final proxy = HttpProxyConfig(host: host!.trim(), port: port!);
  final error = validateProxyConfig(proxy);
  if (error != null) throw StateError(error);
  return proxy;
}

/// account_proxy_setting_from_parts: custom mode requires a
/// complete proxy; inherit/disabled carry none.
AccountProxySetting accountProxySettingFromParts(
  AccountProxyMode mode,
  String? host,
  int? port,
  String label,
) {
  final proxy = proxyConfigFromParts(host, port, label);
  if (mode == AccountProxyMode.custom) {
    if (proxy == null) {
      throw StateError('$label host and port are required when custom proxy is selected');
    }
    return AccountProxySetting(mode: mode, proxy: proxy);
  }
  return AccountProxySetting(mode: mode, proxy: null);
}

class AccountProxySetting {
  const AccountProxySetting({required this.mode, required this.proxy});
  final AccountProxyMode mode;
  final HttpProxyConfig? proxy;
}

/// resolve_effective_proxy_setting.
HttpProxyConfig? resolveEffectiveProxySetting(
  AccountProxyMode mode,
  HttpProxyConfig? accountProxy,
  HttpProxyConfig? globalProxy,
) {
  return switch (mode) {
    AccountProxyMode.inherit => accountProxy ?? globalProxy,
    AccountProxyMode.disabled => null,
    AccountProxyMode.custom => accountProxy,
  };
}

/// normalize_account_proxy_setting: inherit with a proxy becomes
/// custom; a proxy survives only in custom mode.
AccountProxySetting normalizeAccountProxySetting(
  AccountProxyMode mode,
  HttpProxyConfig? proxy,
) {
  var effectiveMode = mode;
  if (effectiveMode == AccountProxyMode.inherit && proxy != null) {
    effectiveMode = AccountProxyMode.custom;
  }
  return AccountProxySetting(
    mode: effectiveMode,
    proxy: effectiveMode == AccountProxyMode.custom ? proxy : null,
  );
}

const String globalProxyKey = 'global_network_proxy';

/// get_global_proxy_raw.
Future<HttpProxyConfig?> getGlobalProxy(CredentialStore creds) async {
  final bytes = await creds.loadSecureUserData(globalProxyKey);
  if (bytes == null) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(bytes));
  } catch (e) {
    throw StateError('Invalid secure user data for $globalProxyKey: $e');
  }
  final proxy = HttpProxyConfig.fromJson(decoded);
  if (proxy == null) {
    throw StateError('Invalid secure user data for $globalProxyKey: not a proxy');
  }
  return proxy;
}

/// set_global_proxy_raw.
Future<void> setGlobalProxy(CredentialStore creds, HttpProxyConfig? proxy) async {
  if (proxy == null) {
    creds.deleteSecureUserData(globalProxyKey);
    return;
  }
  await creds.storeSecureUserData(
    globalProxyKey,
    utf8.encode(jsonEncode(proxy.toJson())),
  );
}

/// resolve_mail_proxy_from_mode: the effective proxy for a mail
/// protocol config under the account's proxy policy.
Future<HttpProxyConfig?> resolveMailProxyFromMode(
  CredentialStore creds,
  AccountProxyMode mode,
  HttpProxyConfig? accountProxy,
) async {
  final globalProxy = await getGlobalProxy(creds);
  return resolveEffectiveProxySetting(mode, accountProxy, globalProxy);
}
