import 'dart:io';

import 'package:flutter/services.dart';

enum LoginItemStatus {
  unsupported,
  notRegistered,
  enabled,
  registered,
  requiresApproval,
  notFound,
  unknown;

  bool get requested =>
      this == LoginItemStatus.enabled ||
      this == LoginItemStatus.registered ||
      this == LoginItemStatus.requiresApproval;
  bool get canChange => this == LoginItemStatus.notRegistered || requested;
}

class LoginItems {
  const LoginItems({
    this.channel = const MethodChannel('com.vitta.pebble/login-items'),
    this._supported,
  });

  final MethodChannel channel;
  final bool? _supported;
  bool get supported =>
      _supported ??
      (Platform.isMacOS || Platform.isWindows || Platform.isLinux);
  bool get supportsSystemSettings => Platform.isMacOS || Platform.isWindows;

  Future<LoginItemStatus> read() => _status('getLoginItemStatus');

  Future<LoginItemStatus> setEnabled(bool enabled) =>
      _status('setLoginItemEnabled', enabled);

  Future<LoginItemStatus> _status(String method, [bool? enabled]) async {
    if (!supported) return LoginItemStatus.unsupported;
    try {
      final value = await channel.invokeMethod<String>(method, enabled);
      return switch (value) {
        'unsupported' => LoginItemStatus.unsupported,
        'notRegistered' => LoginItemStatus.notRegistered,
        'enabled' => LoginItemStatus.enabled,
        'registered' => LoginItemStatus.registered,
        'requiresApproval' => LoginItemStatus.requiresApproval,
        'notFound' => LoginItemStatus.notFound,
        _ => LoginItemStatus.unknown,
      };
    } on MissingPluginException {
      return LoginItemStatus.unsupported;
    } catch (_) {
      throw StateError(
        'Login item settings are unavailable. Refresh and retry.',
      );
    }
  }

  Future<void> openSettings() async {
    if (!supported) throw StateError('Login item settings are unavailable');
    try {
      await channel.invokeMethod<void>('openLoginItemsSettings');
    } catch (_) {
      throw StateError('Login item settings could not be opened');
    }
  }
}
