import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/window_theme.dart';

void main() {
  test('maps platform brightness to the fixed native titlebar themes', () {
    expect(titlebarThemeForBrightness(Brightness.light), 'light');
    expect(titlebarThemeForBrightness(Brightness.dark), 'dark');
  });
}
