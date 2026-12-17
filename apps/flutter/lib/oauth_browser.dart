import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'rust_api.dart';
import 'src/core/mobile_google_oauth.dart';

class OAuthBrowser {
  const OAuthBrowser({
    this.channel = const MethodChannel('com.vitta.pebble/oauth'),
    this.mobile,
  });

  final MethodChannel channel;
  final bool? mobile;
  bool get _mobile => mobile ?? (Platform.isIOS || Platform.isAndroid);

  Future<String?> authorize(OAuthSignInLaunch launch, String requestId) async {
    final url = Uri.parse(launch.authorizationUrl);
    if (url.scheme != 'https' ||
        url.userInfo.isNotEmpty ||
        url.hasFragment ||
        (url.host != 'accounts.google.com' &&
            url.host != 'login.microsoftonline.com')) {
      throw StateError('The authorization URL is unavailable');
    }
    if (_mobile) {
      final googleIOS = Platform.isIOS && url.host == 'accounts.google.com';
      final expected = googleIOS ? googleIosRedirectFor(iosGoogleClientId()) : 'com.vitta.pebble://oauth/callback';
      if (launch.redirectUri != expected || (googleIOS && (url.queryParameters['client_id'] != iosGoogleClientId() || url.queryParameters['redirect_uri'] != expected))) {
        throw StateError('The callback route is unavailable');
      }
      try { return await channel
          .invokeMethod<String>('authorize', {
            'requestId': requestId,
            'authorizationUrl': launch.authorizationUrl,
            'redirectUri': launch.redirectUri,
          })
          .timeout(const Duration(minutes: 5));
      } on TimeoutException { throw SignInIssue.cancelled;
      } on PlatformException catch (e) {
        throw e.code == 'oauth_cancelled' ? SignInIssue.cancelled : SignInIssue.callback;
      }
    }
    if (!await launchUrl(
      url,
      mode: LaunchMode.externalApplication,
    ).timeout(const Duration(seconds: 30))) {
      throw StateError('The browser could not be opened');
    }
    return null;
  }

  Future<void> cancel(String requestId) async {
    if (_mobile) {
      await channel.invokeMethod<void>('cancel', {'requestId': requestId});
    }
  }
}
