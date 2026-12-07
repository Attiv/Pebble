import 'package:shared_preferences/shared_preferences.dart';

class MemoryBackgroundImageStorage implements SharedPreferencesAsync {
  final values = <String, String>{};
  final writes = <(String, String)>[];
  final removals = <String>[];

  @override
  Future<String?> getString(String key) async => values[key];

  @override
  Future<void> setString(String key, String value) async {
    writes.add((key, value));
    values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    removals.add(key);
    values.remove(key);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
