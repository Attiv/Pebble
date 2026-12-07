import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

class MemoryThemeStorage implements SharedPreferencesAsync {
  final values = <String, Object?>{};
  final reads = <String>[];
  final writes = <(String, String)>[];
  final errors = <String, Object>{};
  final gates = <String, Completer<void>>{};

  @override
  Future<String?> getString(String key) async {
    reads.add(key);
    await gates['read']?.future;
    if (errors['read'] case final error?) throw error;
    return values[key] as String?;
  }

  @override
  Future<void> setString(String key, String value) async {
    writes.add((key, value));
    await gates['write']?.future;
    if (errors['write'] case final error?) throw error;
    values[key] = value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
