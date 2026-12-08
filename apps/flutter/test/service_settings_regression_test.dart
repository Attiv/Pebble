import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:pebble/rust_api.dart';
import 'package:pebble/src/facade/writable_profile.dart';

const dekHex =
    '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f';

List<String> splitSchema(String sql) {
  final newline = String.fromCharCode(10);
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in sql.split(newline)) {
    if (line.trim().startsWith('--')) continue;
    buffer.writeln(line);
    if (line.contains('CREATE TRIGGER')) inTrigger = true;
    if (inTrigger) {
      if (line.trim() == 'END;') {
        statements.add(buffer.toString());
        buffer.clear();
        inTrigger = false;
      }
    } else if (line.trim().endsWith(';')) {
      statements.add(buffer.toString());
      buffer.clear();
    }
  }
  final rest = buffer.toString().trim();
  if (rest.isNotEmpty) statements.add(rest);
  return statements;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.vitta.pebble/profile');
  late Directory profile;

  setUp(() async {
    profile = await Directory.systemTemp.createTemp('pebble_service_settings');
    Directory('${profile.path}/db').createSync();
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open('${profile.path}/db/pebble.db');
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getMasterDekHex') return dekHex;
          return null;
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await profile.delete(recursive: true);
  });

  test('intelligence settings round-trip through the facade', () async {
    final writable = await openDartWritableMailProfile(profile.path);
    try {
      await writable.saveIntelligenceSettings(
        ai: true,
        config: ServiceConfiguration(
          provider: 'openai_compatible',
          config: '{"type":"openai_compatible","endpoint":"https://api.example.com/v1","api_key":"test-key","model":"test-model","mode":"completions"}',
          enabled: true,
        ),
      );
      await writable.saveIntelligenceSettings(
        ai: false,
        config: ServiceConfiguration(
          provider: 'llm',
          config: '{"type":"llm","endpoint":"https://api.example.com/v1","api_key":"test-key","model":"test-model","mode":"completions"}',
          enabled: false,
        ),
      );
      final settings = await writable.intelligenceSettings();
      expect(settings.ai, isNotNull);
      expect(settings.ai!.provider, 'openai_compatible');
      expect(settings.ai!.enabled, isTrue);
      expect(settings.ai!.config, contains('test-model'));
      expect(settings.translate, isNotNull);
      expect(settings.translate!.provider, 'llm');
      expect(settings.translate!.enabled, isFalse);
      expect(settings.translate!.config, contains('test-model'));
    } finally {
      writable.dispose();
    }
  });
}
