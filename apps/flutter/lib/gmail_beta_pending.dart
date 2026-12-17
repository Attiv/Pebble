import 'dart:io';

import 'package:flutter/services.dart';

/// Retains only the signed device's opaque, short-lived relay reference.
abstract interface class GmailBetaPending {
  Future<String?> load(String directory, String accountLabel);
  Future<bool> save(String directory, String accountLabel, String flow);
  Future<void> clear(String directory, String accountLabel);
}

class NativeGmailBetaPending implements GmailBetaPending {
  const NativeGmailBetaPending();
  static const _channel = MethodChannel('com.vitta.pebble/gmail-invite-beta');

  Map<String, String> _scope(String directory, String label) => {
    'directory': directory,
    'accountLabel': label,
  };

  @override
  Future<String?> load(String directory, String accountLabel) async {
    if (!Platform.isIOS) return null;
    return _channel.invokeMethod<String>(
      'pendingFlow',
      _scope(directory, accountLabel),
    );
  }

  @override
  Future<bool> save(String directory, String accountLabel, String flow) async {
    if (!Platform.isIOS) return false;
    return await _channel.invokeMethod<bool>('savePendingFlow', {
          ..._scope(directory, accountLabel),
          'flow': flow,
        }) ??
        false;
  }

  @override
  Future<void> clear(String directory, String accountLabel) async {
    if (!Platform.isIOS) return;
    await _channel.invokeMethod<void>(
      'clearPendingFlow',
      _scope(directory, accountLabel),
    );
  }
}
