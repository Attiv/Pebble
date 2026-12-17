import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

import 'src/core/access.dart';
import 'src/core/gmail_provider.dart';
import 'src/core/gmail_sync.dart';
import 'src/core/store_write.dart';

const _bridge = MethodChannel('com.vitta.pebble/profile');

class GmailReceiveFailure implements Exception {
  const GmailReceiveFailure(this.reason);
  final String reason;
}

class _ReceiveLifecycle with WidgetsBindingObserver {
  _ReceiveLifecycle(this.stop);
  final void Function() stop;
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) stop();
  }
}

class IosGmailReceive {
  final _inFlight = <(String, String), Future<void>>{};
  final _generation = <(String, String), int>{};
  Future<void> _tail = Future<void>.value();
  Map<String, Object> _args(String dir, String id) => {
    'directory': dir,
    'accountId': id,
  };
  Future<void> lockProfile(String dir) async {
    for (final scope in _inFlight.keys.where((s) => s.$1 == dir).toList()) {
      _generation.update(scope, (n) => n + 1, ifAbsent: () => 1);
    }
    await _bridge.invokeMethod<void>('gmailReceiveLock', _args(dir, ''));
  }

  Future<bool> enabled(String dir, String id) async =>
      await _bridge.invokeMethod<bool>('gmailReceiveMode', _args(dir, id)) ??
      false;
  Future<String> choose(String dir, String id, String mode) async {
    if (mode == 'off')
      _generation.update((dir, id), (n) => n + 1, ifAbsent: () => 1);
    return await _bridge.invokeMethod<String>('gmailReceiveChoose', {
          ..._args(dir, id),
          'mode': mode,
        }) ??
        '';
  }

  Future<void> finish(String dir, String id, String ticket) async {
    if (ticket.isNotEmpty)
      await _bridge.invokeMethod<void>('gmailReceiveFinish', {
        ..._args(dir, id),
        'ticket': ticket,
      });
  }

  /// Serialize accounts with the profile's normal writer lease; never open a
  /// WritableMailProfile, process outgoing operations, or request its master key.
  Future<void> receive(
    String dir,
    String id, {
    String ticket = '',
    required bool Function() active,
  }) {
    final scope = (dir, id);
    final existing = _inFlight[scope];
    if (existing != null) return existing;
    final generation = _generation[scope];
    bool current() => active() && _generation[scope] == generation;
    Future<void> work() async {
      if (!current() || (ticket.isEmpty && !await enabled(dir, id)))
        throw StateError('Receive not enabled');
      final assertion = await _bridge.invokeMethod<String>(
        'beginForegroundReceive',
        {'profileDirectory': dir},
      );
      if (assertion == null) throw StateError('Receive stopped');
      var cancelled = false;
      ProfileWriterGuard? guard;
      PebbleStoreWriter? opened;
      void relinquish() {
        cancelled = true;
        try {
          opened?.close();
        } finally {
          opened = null;
          final g = guard;
          guard = null;
          if (g != null) unawaited(g.release());
        }
      }

      final observer = _ReceiveLifecycle(relinquish);
      WidgetsBinding.instance.addObserver(observer);
      try {
        if (!current() ||
            WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed)
          throw StateError('Receive stopped');
        guard = await ProfileWriterGuard.tryAcquire(dir);
        if (guard == null || cancelled || !current())
          throw StateError('Profile in use or inactive');
        final store = opened = PebbleStoreWriter.open('$dir/db/pebble.db');
        final client = _GmailReadClient((url) async {
          if (cancelled || !current()) throw StateError('Receive stopped');
          final response = await _bridge.invokeMapMethod<String, dynamic>(
            'gmailReceiveGet',
            {..._args(dir, id), 'ticket': ticket, 'url': url.toString()},
          );
          if (cancelled || !current() || response == null)
            throw StateError('Receive stopped');
          return (response['status'] as int, response['body'] as Uint8List);
        });
        final worker = GmailSyncWorker(
          accountId: id,
          provider: GmailProvider('', client: client),
          store: store,
          attachmentsDir: '$dir/attachments',
        );
        try {
          try {
            await worker.pollChanges();
          } catch (_) {
            if (client.reason != null)
              throw GmailReceiveFailure(client.reason!);
            rethrow;
          }
          if (client.reason != null) throw GmailReceiveFailure(client.reason!);
          if (client.failed || !current())
            throw StateError('Receive incomplete');
        } finally {
          worker.stop();
          client.close();
        }
      } finally {
        WidgetsBinding.instance.removeObserver(observer);
        relinquish();
        await _bridge.invokeMethod<bool>('endProfileRead', assertion);
      }
    }

    final run = _tail.then((_) => work());
    _tail = run.then<void>((_) {}, onError: (Object e, StackTrace st) {});
    late final Future<void> outcome;
    outcome = run.whenComplete(() {
      if (identical(_inFlight[scope], outcome)) _inFlight.remove(scope);
    });
    _inFlight[scope] = outcome;
    return outcome;
  }
}

class _GmailReadClient extends http.BaseClient {
  _GmailReadClient(this.fetch);
  final Future<(int, Uint8List)> Function(Uri) fetch;
  bool failed = false;
  String? reason;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method != 'GET') throw UnsupportedError('Receive only');
    try {
      final (status, body) = await fetch(request.url);
      if (status >= 400 &&
          !(status == 404 && request.url.path.endsWith('/history')))
        failed = true;
      return http.StreamedResponse(
        Stream.value(body),
        status,
        headers: {'content-type': 'application/json;charset=utf-8'},
      );
    } on PlatformException catch (e) {
      failed = true;
      reason = e.code;
      rethrow;
    } catch (_) {
      failed = true;
      rethrow;
    }
  }
}

final iosGmailReceive = IosGmailReceive();
