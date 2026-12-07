import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class PendingPushOpen {
  const PendingPushOpen({required this.accountId, this.messageId});

  final String accountId;
  final String? messageId;
}

class PushOpenIntake extends ChangeNotifier {
  PushOpenIntake({this.channel = const MethodChannel('com.vitta.pebble/push')});

  final MethodChannel channel;
  PendingPushOpen? _pending;
  var _started = false;
  var _fetching = false;
  var _refreshAgain = false;
  var _generation = 0;

  PendingPushOpen? get pending => _pending;

  Future<void> start() async {
    if (_started) return;
    _started = true;
    channel.setMethodCallHandler((call) async {
      if (call.method != 'pendingPushOpen') throw MissingPluginException();
      await refresh();
    });
    await refresh();
  }

  Future<void> refresh() async {
    if (!_started) return;
    if (_fetching) {
      _refreshAgain = true;
      return;
    }
    final generation = _generation;
    bool current() => _started && generation == _generation;
    _fetching = true;
    try {
      do {
        _refreshAgain = false;
        try {
          final values = await channel.invokeMapMethod<String, Object?>(
            'takePendingPushOpen',
          );
          if (!current()) return;
          final accountId = values?['accountId'];
          final messageId = values?['messageId'];
          if (_validId(accountId) &&
              (values?.containsKey('messageId') != true ||
                  _validId(messageId))) {
            _pending = PendingPushOpen(
              accountId: accountId as String,
              messageId: messageId as String?,
            );
            notifyListeners();
          }
        } on MissingPluginException {
          if (!current()) return;
        } on PlatformException {
          if (!current()) return;
        } catch (_) {
          if (!current()) return;
        }
      } while (_refreshAgain && current());
    } finally {
      if (current()) _fetching = false;
    }
  }

  bool _validId(Object? value) =>
      value is String &&
      value.trim().isNotEmpty &&
      value.length <= 512 &&
      value.runes.every(
        (character) =>
            character >= 0x20 && (character < 0x7f || character > 0x9f),
      );

  void consume(PendingPushOpen request) {
    if (!identical(_pending, request)) return;
    _pending = null;
    notifyListeners();
  }

  void clear() {
    _generation++;
    _fetching = false;
    _refreshAgain = false;
    _pending = null;
    notifyListeners();
  }

  void stop() {
    if (!_started) return;
    _started = false;
    channel.setMethodCallHandler(null);
    clear();
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }
}
