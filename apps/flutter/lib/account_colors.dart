import 'package:cupertino_ui/cupertino_ui.dart';

const accountColorPresets = [
  '#0ea5e9',
  '#22c55e',
  '#f59e0b',
  '#8b5cf6',
  '#f43f5e',
  '#14b8a6',
  '#6366f1',
  '#f97316',
  '#06b6d4',
  '#ec4899',
  '#84cc16',
  '#3b82f6',
];

Color? savedAccountColor(String? value) {
  if (value == null ||
      value.length != 7 ||
      !RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(value)) {
    return null;
  }
  return Color(0xff000000 | int.parse(value.substring(1), radix: 16));
}
