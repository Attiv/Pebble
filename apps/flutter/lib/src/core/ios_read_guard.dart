// A ticket is issued only by Runner, kept alive until all reader handles close.
// The cancellation callback never touches Dart or UIKit: the SQLite worker can
// observe native scene resignation even while executing synchronous sqlite3_step.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

typedef _Stop = Int32 Function(Pointer<Void>);
typedef _Set = Void Function(
  Pointer<Void>,
  Int32,
  Pointer<NativeFunction<_Stop>>,
  Pointer<Void>,
);
typedef _DartSet = void Function(
  Pointer<Void>,
  int,
  Pointer<NativeFunction<_Stop>>,
  Pointer<Void>,
);

class IosSqliteReadPermit {
  const IosSqliteReadPermit(this.progress, this.context);
  final int progress;
  final int context;
  static IosSqliteReadPermit? get current =>
      Zone.current[IosSqliteReadPermit] as IosSqliteReadPermit?;
  T scope<T>(T Function() run) =>
      runZoned(run, zoneValues: {IosSqliteReadPermit: this});
  static final _set =
      (Platform.isIOS || Platform.isMacOS
              ? DynamicLibrary.open('/usr/lib/libsqlite3.dylib')
              : DynamicLibrary.open('libsqlite3.so.0'))
          .lookupFunction<_Set, _DartSet>('sqlite3_progress_handler');
  void check() {
    final stop = Pointer<NativeFunction<_Stop>>.fromAddress(progress)
        .asFunction<int Function(Pointer<Void>)>();
    if (stop(Pointer.fromAddress(context)) != 0)
      throw StateError('Profile read paused');
  }

  void install(Database db) {
    check();
    _set(
      db.handle.cast<Void>(),
      2048,
      Pointer.fromAddress(progress),
      Pointer.fromAddress(context),
    );
  }
}
