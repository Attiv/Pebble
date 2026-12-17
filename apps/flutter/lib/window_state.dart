import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Main-window geometry in physical pixels with a top-left origin, matching
/// the legacy client's `window-state.json` contract: the same file name,
/// fields and display-visibility rule, so a profile keeps its window
/// placement across both clients.
class WindowGeometry {
  const WindowGeometry({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.maximized = false,
  });

  final int x;
  final int y;
  final int width;
  final int height;
  final bool maximized;

  static WindowGeometry? fromMap(Object? value) {
    if (value is! Map) return null;
    int? read(String key) {
      final field = value[key];
      return field is num ? field.toInt() : null;
    }

    final x = read('x');
    final y = read('y');
    final width = read('width');
    final height = read('height');
    if (x == null ||
        y == null ||
        width == null ||
        height == null ||
        width < 200 ||
        height < 120 ||
        width > 16384 ||
        height > 16384) {
      return null;
    }
    return WindowGeometry(
      x: x,
      y: y,
      width: width,
      height: height,
      maximized: value['maximized'] == true,
    );
  }

  Map<String, Object> toMap() => {
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    'maximized': maximized,
  };

  @override
  bool operator ==(Object other) =>
      other is WindowGeometry &&
      other.x == x &&
      other.y == y &&
      other.width == width &&
      other.height == height &&
      other.maximized == maximized;

  @override
  int get hashCode => Object.hash(x, y, width, height, maximized);
}

/// The legacy visibility rule: a saved position is restored only when some
/// attached display still shows a usable part of the window (at least
/// 160x40 physical pixels). Otherwise the platform default placement is
/// safer than a window nobody can reach.
bool windowGeometryVisible(
  WindowGeometry geometry,
  List<WindowGeometry> displays,
) {
  for (final display in displays) {
    final overlapWidth =
        (geometry.x + geometry.width).clamp(
          display.x,
          display.x + display.width,
        ) -
        geometry.x.clamp(display.x, display.x + display.width);
    final overlapHeight =
        (geometry.y + geometry.height).clamp(
          display.y,
          display.y + display.height,
        ) -
        geometry.y.clamp(display.y, display.y + display.height);
    if (overlapWidth >= 160 && overlapHeight >= 40) return true;
  }
  return false;
}

class WindowStateController {
  WindowStateController({
    required this.profileDirectory,
    MethodChannel? channel,
    bool? supported,
    this.settle = const Duration(milliseconds: 500),
    Future<String?> Function(String path)? readFile,
    Future<void> Function(String path, String contents)? writeFile,
  }) : _channel = channel ?? const MethodChannel('com.vitta.pebble/window'),
       supported =
           supported ??
           (defaultTargetPlatform == TargetPlatform.macOS ||
               defaultTargetPlatform == TargetPlatform.windows ||
               defaultTargetPlatform == TargetPlatform.linux),
       _readFile = readFile ?? _readFileDefault,
       _writeFile = writeFile ?? _writeFileDefault {
    if (this.supported) {
      _channel.setMethodCallHandler(_nativeCall);
    }
  }

  final Future<String> Function() profileDirectory;
  VoidCallback? onOpenSettings;
  final bool supported;
  final Duration settle;
  final MethodChannel _channel;
  final Future<String?> Function(String path) _readFile;
  final Future<void> Function(String path, String contents) _writeFile;
  Timer? _settleTimer;
  WindowGeometry? _pending;
  var _restored = false;

  static Future<String?> _readFileDefault(String path) async {
    try {
      return await File(path).readAsString();
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeFileDefault(String path, String contents) async {
    final file = File(path);
    final temporary = File('$path.tmp');
    await temporary.writeAsString(contents, flush: true);
    await temporary.rename(file.path);
  }

  Future<String> _statePath() async =>
      '${await profileDirectory()}${Platform.pathSeparator}window-state.json';

  Future<Object?> _nativeCall(MethodCall call) async {
    if (call.method == 'openSettings') {
      onOpenSettings?.call();
      return null;
    }
    if (call.method != 'windowGeometryChanged') return null;
    final geometry = WindowGeometry.fromMap(call.arguments);
    if (geometry == null) return null;
    _pending = geometry;
    _settleTimer?.cancel();
    _settleTimer = Timer(settle, () => unawaited(_persist()));
    return null;
  }

  Future<void> _persist() async {
    final geometry = _pending;
    if (geometry == null || !supported) return;
    try {
      await _writeFile(await _statePath(), jsonEncode(geometry.toMap()));
    } catch (_) {
      // Window placement is cosmetic; a failed write keeps the last state.
    }
  }

  /// Applies the saved geometry once, before the shell settles. Any failure
  /// (no state, an unreachable position, a missing native side) leaves the
  /// platform default placement untouched.
  Future<void> restore() async {
    if (!supported || _restored) return;
    _restored = true;
    try {
      final raw = await _readFile(await _statePath());
      if (raw == null) return;
      final saved = WindowGeometry.fromMap(jsonDecode(raw));
      if (saved == null) return;
      final rawDisplays = await _channel.invokeMethod<List<Object?>>(
        'getWindowDisplays',
      );
      final displays = <WindowGeometry>[
        for (final display in rawDisplays ?? const [])
          ?WindowGeometry.fromMap(display),
      ];
      if (displays.isEmpty || !windowGeometryVisible(saved, displays)) return;
      await _channel.invokeMethod<bool>('setWindowGeometry', saved.toMap());
    } catch (_) {
      // Placement restore is best-effort by design.
    }
  }
}
