import 'dart:io';

import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'rust_api.dart';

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
      if (launch.redirectUri != 'com.vitta.pebble://oauth/callback') {
        throw StateError('The callback route is unavailable');
      }
      return await channel
          .invokeMethod<String>('authorize', {
            'requestId': requestId,
            'authorizationUrl': launch.authorizationUrl,
            'redirectUri': launch.redirectUri,
          })
          .timeout(const Duration(minutes: 5));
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
