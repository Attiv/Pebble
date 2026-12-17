import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../core/ios_read_guard.dart';

const _channel = MethodChannel('com.vitta.pebble/profile');

// Serialize foreground UI reads: a refresh may request accounts, folders,
// labels, counts and messages together. Never queue a ticket or connection.
Future<void> _previous = Future.value();
Future<T> runProfileRead<T>(
  String directory,
  FutureOr<T> Function() read, {
  bool retryOnReturn = true,
}) {
  if (!Platform.isIOS || IosSqliteReadPermit.current != null)
    return Future.sync(read);
  Future<T> attempt() => admitIosProfileRead(directory, read);
  final result = _previous.then((_) async {
    try {
      return await attempt();
    } on _InterruptedRead {
      if (!retryOnReturn) rethrow;
      // Keep the original screen's Future alive. Returning from Safari should
      // display refreshed mail, not an error saved while the UI was suspended.
      await _ResumeWaiter.wait();
      return attempt();
    }
  });
  _previous = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
  return result;
}

Future<T> admitIosProfileRead<T>(
  String directory,
  FutureOr<T> Function() read, {
  MethodChannel channel = _channel,
  Future<T> Function(IosSqliteReadPermit, FutureOr<T> Function())? worker,
}) async {
  final ticket = await channel.invokeMapMethod<String, dynamic>(
    'beginProfileRead',
    {'profileDirectory': directory},
  );
  if (ticket == null) throw const _InterruptedRead();
  final id = ticket['id'] as String;
  late T value;
  Object? failure;
  StackTrace? trace;
  try {
    final permit = IosSqliteReadPermit(
      ticket['progress'] as int,
      ticket['context'] as int,
    );
    value = await (worker ?? _onWorker<T>)(permit, read);
  } catch (e, st) {
    failure = e;
    trace = st;
  }
  final cancelled = await channel.invokeMethod<bool>('endProfileRead', id);
  if (cancelled == true) throw const _InterruptedRead();
  if (failure != null) Error.throwWithStackTrace(failure, trace!);
  return value;
}

// A separate helper prevents argument capture of channels, UI state or SQLite
// handles. Only serializable query arguments and DTOs cross this boundary.
Future<T> _onWorker<T>(
  IosSqliteReadPermit permit,
  FutureOr<T> Function() read,
) => Isolate.run(
  () => permit.scope(() {
    permit.check();
    return read();
  }),
  debugName: 'Pebble profile reader',
);

class _InterruptedRead implements Exception {
  const _InterruptedRead();
  @override
  String toString() => 'Foreground profile read interrupted';
}

class _ResumeWaiter with WidgetsBindingObserver {
  final done = Completer<void>();
  static Future<void> wait() async {
    final binding = WidgetsBinding.instance;
    // UIKit can resign first; let the matching Flutter lifecycle message arrive.
    await Future<void>.delayed(const Duration(milliseconds: 70));
    if (binding.lifecycleState == AppLifecycleState.resumed) return;
    final wait = _ResumeWaiter();
    binding.addObserver(wait);
    try {
      await wait.done.future;
    } finally {
      binding.removeObserver(wait);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !done.isCompleted)
      done.complete();
  }
}
