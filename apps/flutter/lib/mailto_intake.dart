import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'mailto.dart';
import 'rust_api.dart';

class PendingMailto {
  const PendingMailto(this._url, this.draft);

  final String _url;
  final ComposeDraft draft;
}

/// Session-only intake; opening a link never replaces an existing composer.
class MailtoIntake extends ChangeNotifier {
  MailtoIntake({
    this.channel = const MethodChannel('com.vitta.pebble/mailto'),
    Iterable<String> initialUrls = const [],
  }) {
    _add(initialUrls);
  }

  final MethodChannel channel;
  final _pending = <PendingMailto>[];
  bool _started = false;
  bool _fetching = false;
  bool _refreshAgain = false;
  int _generation = 0;
  bool _failed = false;

  int get pendingCount => _pending.length;
  PendingMailto? get first => _pending.firstOrNull;
  bool get failed => _failed;
  bool contains(PendingMailto request) => _pending.contains(request);

  void _add(Iterable<Object?> values) {
    for (final value in values.take(16)) {
      if (_pending.length >= 16) break;
      if (value is! String || _pending.any((item) => item._url == value)) {
        continue;
      }
      final draft = parseMailtoDraft(value);
      if (draft != null) _pending.add(PendingMailto(value, draft));
    }
  }

  void start() {
    if (_started) return;
    _started = true;
    channel.setMethodCallHandler((call) async {
      if (call.method != 'pendingMailto') throw MissingPluginException();
      await refresh();
    });
    unawaited(refresh());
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
          final values = await channel.invokeListMethod<Object?>(
            'takePendingMailtoUrls',
          );
          if (!current()) return;
          _add(values ?? const []);
          _failed = false;
        } on MissingPluginException {
          if (!current()) return;
          // Platforms without a native mailto channel (for example a
          // runner built before warm delivery) still contribute their
          // startup arguments through the entrypoint.
          _failed = false;
        } catch (_) {
          if (!current()) return;
          _failed = true;
        }
        notifyListeners();
      } while (_refreshAgain && current());
    } finally {
      if (current()) _fetching = false;
    }
  }

  void dismiss(PendingMailto request) {
    if (_pending.remove(request)) notifyListeners();
  }

  void clear() {
    _generation++;
    _fetching = false;
    _refreshAgain = false;
    _pending.clear();
    _failed = false;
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
