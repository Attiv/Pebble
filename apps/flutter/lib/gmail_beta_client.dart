import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

/// A compiled, independent destination. Never takes an origin from the ordinary
/// push configuration or uses a bearer from that service.
final gmailBetaOrigin = Uri.https('pebble-gmail-beta.vitta.eu.org');
const _path = '/v1/gmail/beta/device';

enum GmailBetaIssue { unavailable, temporary, denied, invalid, browser }

class GmailBetaFailure implements Exception {
  const GmailBetaFailure(this.issue);
  final GmailBetaIssue issue;
}

abstract interface class GmailBetaIdentity {
  Future<String> publicKey();
  Future<String> sign(String message);
  Future<String> apnsToken();
}

class NativeGmailBetaIdentity implements GmailBetaIdentity {
  const NativeGmailBetaIdentity();
  static const _channel = MethodChannel('com.vitta.pebble/gmail-invite-beta');

  Future<String> _request(String method, [String? message]) async =>
      await _channel.invokeMethod<String>(method, message) ??
      (throw const GmailBetaFailure(GmailBetaIssue.unavailable));

  @override
  Future<String> publicKey() => _request('devicePublicKey');

  @override
  Future<String> sign(String message) => _request('signRequest', message);

  @override
  Future<String> apnsToken() => _request('requestBetaApnsToken');
}

String _b64(List<int> bytes) => base64UrlEncode(bytes).replaceAll('=', '');

Future<String> _hexHash(List<int> bytes) async =>
    (await Sha256().hash(bytes)).bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();

Uri verifyBetaGoogleUrl(String url, Uri relay) {
  final uri = Uri.tryParse(url);
  final params = uri?.queryParametersAll;
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host != 'accounts.google.com' ||
      uri.hasPort ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      uri.path != '/o/oauth2/v2/auth' ||
      params == null ||
      params['response_type']?.singleOrNull != 'code' ||
      params['redirect_uri']?.singleOrNull !=
          relay.resolve('/v1/gmail/oauth/callback').toString() ||
      params['scope']?.singleOrNull !=
          'https://www.googleapis.com/auth/gmail.metadata' ||
      params['code_challenge_method']?.singleOrNull != 'S256' ||
      !(params['state']?.singleOrNull?.isNotEmpty ?? false) ||
      !(params['code_challenge']?.singleOrNull?.isNotEmpty ?? false)) {
    throw const GmailBetaFailure(GmailBetaIssue.browser);
  }
  return uri;
}

class GmailBetaClient {
  GmailBetaClient({
    GmailBetaIdentity? identity,
    http.Client? httpClient,
    DateTime Function()? now,
    List<int> Function()? nonce,
  }) : _identity = identity ?? const NativeGmailBetaIdentity(),
       _client = httpClient ?? http.Client(),
       _now = now ?? DateTime.now,
       _nonce = nonce ?? _randomNonce;

  final GmailBetaIdentity _identity;
  final http.Client _client;
  final DateTime Function() _now;
  final List<int> Function() _nonce;

  static List<int> _randomNonce() {
    final random = Random.secure();
    return List<int>.generate(16, (_) => random.nextInt(256));
  }

  Future<String> accountLabel(String account) =>
      _hexHash(utf8.encode('pebble-gmail-beta-account-v1\u0000$account'));

  Future<String> publicPairId(String account) async {
    final key = await _identity.publicKey();
    final decoded = base64Url.decode(base64Url.normalize(key));
    if (decoded.length != 32 || _b64(decoded) != key) {
      throw const GmailBetaFailure(GmailBetaIssue.unavailable);
    }
    final device = await _hexHash(decoded);
    return 'pb1.$device.${await accountLabel(account)}';
  }

  Future<Map<String, dynamic>> send({
    required String operation,
    required String account,
    required String email,
    String? invite,
    String? flow,
    String? code,
  }) async {
    final payload = <String, dynamic>{
      'op': operation,
      'account': await accountLabel(account),
      'email': email.trim().toLowerCase(),
      if (invite != null && invite.isNotEmpty) 'invite': invite,
      'flow': ?flow,
      'code': ?code,
      if (operation == 'start') 'apns': await _identity.apnsToken(),
    };
    final bytes = utf8.encode(jsonEncode(payload));
    final timestamp = _now().millisecondsSinceEpoch ~/ 1000;
    final nonce = _b64(_nonce());
    final hash = await _hexHash(bytes);
    final proof =
        'pebble-gmail-beta-v1\nPOST\n$_path\n$timestamp\n$nonce\n$hash';
    final request = http.Request('POST', gmailBetaOrigin.resolve(_path))
      ..followRedirects = false
      ..headers.addAll({
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'x-pebble-beta-key': await _identity.publicKey(),
        'x-pebble-beta-timestamp': timestamp.toString(),
        'x-pebble-beta-nonce': nonce,
        'x-pebble-beta-signature': await _identity.sign(proof),
      })
      ..bodyBytes = bytes;

    return _send(request).timeout(const Duration(seconds: 14));
  }

  Future<Map<String, dynamic>> _send(http.Request request) async {
    final response = await _client.send(request);
    final chunks = <int>[];
    await for (final part in response.stream) {
      if (chunks.length + part.length > 8192) {
        throw const GmailBetaFailure(GmailBetaIssue.invalid);
      }
      chunks.addAll(part);
    }
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw const GmailBetaFailure(GmailBetaIssue.denied);
    }
    if (response.statusCode == 404) {
      throw const GmailBetaFailure(GmailBetaIssue.unavailable);
    }
    // The invite route can be online while Google's downstream watch request
    // fails. A 503 is not evidence that the relay has not launched.
    if (response.statusCode == 503) {
      throw const GmailBetaFailure(GmailBetaIssue.temporary);
    }
    if (response.statusCode != 200) {
      throw const GmailBetaFailure(GmailBetaIssue.invalid);
    }
    final data = jsonDecode(utf8.decode(chunks));
    if (data is! Map<String, dynamic>) {
      throw const GmailBetaFailure(GmailBetaIssue.invalid);
    }
    return data;
  }

  void close() => _client.close();
}
