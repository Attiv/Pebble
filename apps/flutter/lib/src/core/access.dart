// Session access control: the profile writer lease and the
// suspendable session wrapper (port of pebble-mail
// session/access.rs + pebble-core profile.rs ProfileWriterGuard).
//
// The lease is a real flock(2) on `<profile>/.pebble-client.lock`
// taken through dart:ffi, so it interoperates with the legacy
// Rust client holding the same lease. The lock file is never
// deleted (unlinking a locked inode would let another client
// in). On Windows there is no flock; the lease falls back to an
// in-process registry (documented gap: no cross-process
// exclusion there yet).
//
// SuspendableMailSession mirrors the Rust state machine: while
// suspended, active() rejects new work, suspend() stops syncs
// and waits for in-flight active handles before closing the
// writable store and releasing the lease, and resume()
// re-acquires the lease, verifies the profile identity did not
// change, reopens the store and resets interrupted pending ops.
// Deviation: the Rust session swaps in a read-only store while
// suspended; the Dart services are typed on the writable store,
// so the Dart store is closed instead — suspended callers are
// rejected at active() either way.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'raw_message.dart';
import 'session.dart';
import 'store_write.dart';

const clientLockFilename = '.pebble-client.lock';
const profileIdFilename = 'profile-id';
const maxProfileIdentityBytes = 4096;

/// profile_identity from access.rs: the raw bytes of
/// `<profile>/profile-id`, or null when the file is absent.
/// Unreadable or oversized identities are validation errors.
Future<Uint8List?> readProfileIdentity(String profileDir) async {
  final file = File('$profileDir/$profileIdFilename');
  final Uint8List bytes;
  try {
    if (!await file.exists()) return null;
    bytes = await file.readAsBytes();
  } catch (_) {
    throw MailValidationError('Profile identity is unavailable');
  }
  if (bytes.length > maxProfileIdentityBytes) {
    throw MailValidationError('Profile identity is unavailable');
  }
  return bytes;
}

bool profileIdentityEquals(Uint8List? a, Uint8List? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// POSIX flock via dart:ffi (libc open/flock/close/malloc/free).
// ---------------------------------------------------------------------------

typedef _OpenNative = ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Int32);
typedef _OpenDart = int Function(ffi.Pointer<ffi.Uint8>, int);
typedef _FlockNative = ffi.Int32 Function(ffi.Int32, ffi.Int32);
typedef _FlockDart = int Function(int, int);
typedef _CloseNative = ffi.Int32 Function(ffi.Int32);
typedef _CloseDart = int Function(int);
typedef _MallocNative = ffi.Pointer<ffi.Uint8> Function(ffi.Size);
typedef _MallocDart = ffi.Pointer<ffi.Uint8> Function(int);
typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Void>);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Void>);

class _Libc {
  _Libc._() {
    final lib = ffi.DynamicLibrary.process();
    open = lib.lookupFunction<_OpenNative, _OpenDart>('open');
    flock = lib.lookupFunction<_FlockNative, _FlockDart>('flock');
    close = lib.lookupFunction<_CloseNative, _CloseDart>('close');
    malloc = lib.lookupFunction<_MallocNative, _MallocDart>('malloc');
    free = lib.lookupFunction<_FreeNative, _FreeDart>('free');
  }

  static _Libc? _instance;
  static _Libc get instance => _instance ??= _Libc._();

  late final _OpenDart open;
  late final _FlockDart flock;
  late final _CloseDart close;
  late final _MallocDart malloc;
  late final _FreeDart free;
}

ffi.Pointer<ffi.Uint8> _utf8CString(String value) {
  final bytes = utf8.encode(value);
  final pointer = _Libc.instance.malloc(bytes.length + 1);
  if (pointer == ffi.nullptr) throw StateError('Out of memory');
  for (var i = 0; i < bytes.length; i++) {
    pointer[i] = bytes[i];
  }
  pointer[bytes.length] = 0;
  return pointer;
}

// flock operations.
const _lockEx = 2;
const _lockNb = 4;
const _lockUn = 8;

/// Holds the profile writer lease. Release it with [release];
/// the lock file itself is kept in place.
class ProfileWriterGuard {
  ProfileWriterGuard._(this.profileDir, this._fd);

  final String profileDir;
  int _fd;
  bool _released = false;

  static final Set<String> _windowsHeld = <String>{};

  /// Acquires the lease, or returns null when another client
  /// holds it. Throws ArgumentError when [profileDir] is not an
  /// existing absolute directory (matching the Rust guard).
  static Future<ProfileWriterGuard?> tryAcquire(String profileDir) async {
    final dir = Directory(profileDir);
    if (!dir.isAbsolute || !await dir.exists()) {
      throw ArgumentError(
          'An existing absolute profile directory is required');
    }
    if (Platform.isWindows) {
      if (!_windowsHeld.add(profileDir)) return null;
      // Create the marker file like the Rust client does.
      final file = File('$profileDir/$clientLockFilename');
      if (!await file.exists()) await file.create();
      return ProfileWriterGuard._(profileDir, -1);
    }
    final libc = _Libc.instance;
    // Create the lock file through dart:io first: the POSIX
    // open() call below then needs no O_CREAT, whose variadic
    // mode argument cannot be passed reliably through FFI on
    // Darwin ARM64 (variadic arguments live on the stack
    // there). The file is never truncated or deleted.
    final lockFile = File('$profileDir/$clientLockFilename');
    if (!await lockFile.exists()) {
      await lockFile.create();
    }
    final path = _utf8CString('$profileDir/$clientLockFilename');
    try {
      final fd = libc.open(path, 0x0002 /* O_RDWR */);
      if (fd < 0) {
        throw StateError('Could not open the profile lock file');
      }
      if (libc.flock(fd, _lockEx | _lockNb) != 0) {
        libc.close(fd);
        return null;
      }
      return ProfileWriterGuard._(profileDir, fd);
    } finally {
      libc.free(path.cast<ffi.Void>());
    }
  }

  Future<void> release() async {
    if (_released) return;
    _released = true;
    if (Platform.isWindows) {
      _windowsHeld.remove(profileDir);
      return;
    }
    if (_fd >= 0) {
      final libc = _Libc.instance;
      libc.flock(_fd, _lockUn);
      libc.close(_fd);
      _fd = -1;
    }
  }
}

/// An active borrow of a [SuspendableMailSession]; call [close]
/// when done so a pending suspend() can proceed.
class ActiveMailSession {
  ActiveMailSession._(this._owner);

  final SuspendableMailSession _owner;
  bool _closed = false;

  MailSession get session => _owner.session;

  void close() {
    if (_closed) return;
    _closed = true;
    _owner._releaseActive();
  }
}

/// Wraps a [MailSession] with the writer lease and the
/// suspend/resume handoff used when another Pebble client needs
/// the profile (port of SuspendableMailSession in access.rs).
class SuspendableMailSession {
  SuspendableMailSession({
    required MailSession session,
    required this.profileDir,
    required Uint8List? profileIdentity,
    required ProfileWriterGuard? guard,
    required Future<PebbleStoreWriter> Function() reopenStore,
    required Future<void> Function() stopAllSyncs,
  })  : _session = session,
        _identity = profileIdentity,
        _guard = guard,
        _reopenStore = reopenStore,
        _stopAllSyncs = stopAllSyncs;

  MailSession _session;
  final String profileDir;
  final Uint8List? _identity;
  ProfileWriterGuard? _guard;
  final Future<PebbleStoreWriter> Function() _reopenStore;
  final Future<void> Function() _stopAllSyncs;

  bool _suspended = false;
  int _activeCount = 0;
  Completer<void>? _drained;
  Future<void> _transition = Future<void>.value();

  MailSession get session => _session;
  bool get isSuspended => _suspended;
  bool get holdsWriterLease => _guard != null;

  void _requireActive() {
    if (_suspended) {
      throw MailValidationError(
          'Resume profile editing before making changes');
    }
  }

  /// Borrows the session for one unit of work. Throws while
  /// suspended. The returned handle must be closed.
  ActiveMailSession active() {
    _requireActive();
    _activeCount++;
    // The body has no awaits, so the second check mirrors the
    // Rust double-check atomically.
    if (_suspended) {
      _releaseActive();
      _requireActive();
    }
    return ActiveMailSession._(this);
  }

  void _releaseActive() {
    _activeCount--;
    if (_activeCount == 0 && _drained != null && !_drained!.isCompleted) {
      _drained!.complete();
    }
  }

  Future<void> _waitForDrain() async {
    if (_activeCount == 0) return;
    _drained = Completer<void>();
    await _drained!.future;
    _drained = null;
  }

  Future<void> _runTransition(Future<void> Function() body) {
    final run = _transition.then((_) => body());
    _transition = run.catchError((_) {});
    return run;
  }

  /// Lends the writer lease to another client: stops syncs,
  /// waits for active handles, closes the writable store and
  /// releases the lease. Compose uploads and credentials stay
  /// on disk untouched.
  Future<void> suspend() => _runTransition(() async {
        _suspended = true;
        // Signal workers before waiting for exclusive access.
        await _stopAllSyncs();
        await _waitForDrain();
        if (_guard == null) return;
        await _stopAllSyncs();
        _session.store.close();
        await _guard!.release();
        _guard = null;
      });

  /// Takes the writer lease back. Fails while another client
  /// holds it, or when the profile identity changed while the
  /// lease was lent out.
  Future<void> resume() => _runTransition(() async {
        if (!_suspended) return;
        if (_guard == null) {
          final guard = await ProfileWriterGuard.tryAcquire(profileDir);
          if (guard == null) {
            throw MailValidationError(
                'The profile is busy in another Pebble client; retry after it finishes');
          }
          try {
            final identity = await readProfileIdentity(profileDir);
            if (!profileIdentityEquals(identity, _identity)) {
              throw MailValidationError(
                  'Profile identity changed; authorize it again');
            }
            final store = await _reopenStore();
            store.resetInProgressPendingMailOps();
            _session.store = store;
          } catch (_) {
            await guard.release();
            rethrow;
          }
          _guard = guard;
        }
        _suspended = false;
      });
}
