import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'desktop_background_mode.dart';

const _windowChannel = MethodChannel('com.vitta.pebble/window');

String titlebarThemeForBrightness(Brightness brightness) =>
    brightness == Brightness.dark ? 'dark' : 'light';

class WindowThemeSync extends StatefulWidget {
  const WindowThemeSync({super.key, required this.child});

  final Widget child;

  @override
  State<WindowThemeSync> createState() => _WindowThemeSyncState();
}

class _WindowThemeSyncState extends State<WindowThemeSync> {
  Brightness? _lastBrightness;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = MediaQuery.platformBrightnessOf(context);
    if (!(Platform.isMacOS || Platform.isWindows || Platform.isLinux)) return;
    if (brightness != _lastBrightness) {
      _lastBrightness = brightness;
      _sync(titlebarThemeForBrightness(brightness));
    }
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    desktopBackgroundMode.setTrayMenuLabels(
      show: chinese ? '显示窗口' : 'Show Window',
      hide: chinese ? '隐藏窗口' : 'Hide Window',
      quit: chinese ? '退出 Pebble' : 'Quit Pebble',
    );
  }

  Future<void> _sync(String theme) async {
    try {
      await _windowChannel.invokeMethod<void>('syncTitlebarTheme', theme);
    } catch (_) {
      // Titlebar color is cosmetic; it must not affect mail behavior.
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
