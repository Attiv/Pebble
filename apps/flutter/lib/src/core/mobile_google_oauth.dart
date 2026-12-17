/// Public build configuration, never a mailbox credential or a client secret.
const iosGoogleClientPrefix = String.fromEnvironment('PEBBLE_GOOGLE_IOS_CLIENT_PREFIX');
final _prefix = RegExp(r'^[0-9]+-[a-z0-9]+$');
String? iosGoogleClientId([String prefix = iosGoogleClientPrefix]) =>
    _prefix.hasMatch(prefix) ? '$prefix.apps.googleusercontent.com' : null;
String? googleIosRedirectFor(String? clientId) {
  const suffix = '.apps.googleusercontent.com';
  if (clientId == null || !clientId.endsWith(suffix)) return null;
  final prefix = clientId.substring(0, clientId.length - suffix.length);
  return _prefix.hasMatch(prefix) ? 'com.googleusercontent.apps.$prefix:/oauthredirect' : null;
}

enum SignInIssue implements Exception { configuration, cancelled, denied, network, identity, callback, needsReauth }
