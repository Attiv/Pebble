import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/flags.dart';
import 'package:pebble/src/core/intelligence.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/raw_message.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

List<String> splitSchema(String sql) {
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in sql.split('\n')) {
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
  late Directory dir;
  late PebbleStoreWriter store;
  late CredentialStore creds;
  late PebbleCrypto crypto;
  final requests = <http.Request>[];

  http.Client mockClient() => MockClient((request) async {
        requests.add(request);
        final url = request.url;
        if (url.host == 'api.deepl.com' || url.host == 'api-free.deepl.com') {
          return http.Response(
            jsonEncode({
              'translations': [
                {'text': '你好'}
              ]
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (url.host == 'deeplx.example.com') {
          return http.Response(jsonEncode({'data': '你好\n世界'}), 200,
              headers: {'content-type': 'application/json'});
        }
        if (url.path.endsWith('/v1/models')) {
          return http.Response(
            jsonEncode({
              'data': [
                {'id': 'b-model'},
                {'id': 'a-model'},
                {'id': 'a-model'}
              ]
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (url.path.endsWith('/chat/completions')) {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final messages = body['messages'] as List;
          final user = (messages.last as Map)['content'] as String;
          if (user == 'EMPTY') {
            return http.Response(
              jsonEncode({
                'choices': [
                  {
                    'finish_reason': 'length',
                    'message': {'content': ''}
                  }
                ]
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': 'AI:$user'}
                }
              ]
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (url.path.endsWith('/generic')) {
          return http.Response(jsonEncode({'data': {'reply': 'generic-answer'}}),
              200,
              headers: {'content-type': 'application/json'});
        }
        return http.Response('not found', 404);
      });

  IntelligenceService service() =>
      IntelligenceService(store, creds, crypto, client: mockClient());

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pebble_intel');
    final dbPath = '${dir.path}/pebble.db';
    final schema = await File('FINAL_SCHEMA.sql').readAsString();
    final db = sqlite3.open(dbPath);
    for (final statement in splitSchema(schema)) {
      db.execute(statement);
    }
    db.execute('PRAGMA user_version = 20');
    db.dispose();
    store = PebbleStoreWriter.open(dbPath);
    crypto = PebbleCrypto.fromKeyHex('07' * 32);
    creds = CredentialStore(store, crypto);
    requests.clear();
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  test('hex decode rejects non-ascii without panicking', () {
    expect(() => hexDecode('aéx'), throwsA(isA<StateError>()));
    expect(hexDecode('00ff10'), [0, 255, 16]);
    expect(hexEncode([0, 255, 16]), '00ff10');
    expect(() => hexDecode('abc'), throwsA(isA<StateError>()));
  });

  test('plaintext translate config is lazily migrated to v1', () async {
    const plaintext = '{"api_key":"secret"}';
    store.saveTranslateConfigRecord(const TranslateConfigRecord(
      id: 'active',
      providerType: 'deepl',
      config: plaintext,
      isEnabled: true,
      createdAt: 1,
      updatedAt: 1,
    ));
    final intel = service();
    expect(await intel.decryptTranslateConfig(plaintext), plaintext);
    final migratedHex = store.getTranslateConfig()!.config;
    final migrated = hexDecode(migratedHex);
    expect(PebbleCrypto.ciphertextNeedsMigration(migrated), isFalse);
    final decrypted = await crypto.decryptFor(
        translateConfigPurpose, activeConfigId, migrated);
    expect(utf8.decode(decrypted.plaintext), plaintext);
  });

  test('legacy envelope translate config is lazily migrated', () async {
    const plaintext = '{"api_key":"secret"}';
    final legacy = await crypto.encrypt(utf8.encode(plaintext));
    final stored = hexEncode(legacy);
    store.saveTranslateConfigRecord(TranslateConfigRecord(
      id: 'active',
      providerType: 'deepl',
      config: stored,
      isEnabled: true,
      createdAt: 1,
      updatedAt: 1,
    ));
    final intel = service();
    expect(await intel.decryptTranslateConfig(stored), plaintext);
    final migrated = hexDecode(store.getTranslateConfig()!.config);
    expect(PebbleCrypto.ciphertextNeedsMigration(migrated), isFalse);
  });

  test('ai ciphertext is not readable under the translate purpose', () async {
    final intel = service();
    final encrypted = await intel.encryptAiConfig('{"api_key":"secret"}');
    final bytes = hexDecode(encrypted);
    await expectLater(
      crypto.decryptFor(translateConfigPurpose, activeConfigId, bytes),
      throwsA(anything),
    );
    // Decrypting an AI config does not touch the translate row.
    store.saveTranslateConfigRecord(const TranslateConfigRecord(
      id: 'active',
      providerType: 'deepl',
      config: 'translate-blob',
      isEnabled: true,
      createdAt: 1,
      updatedAt: 1,
    ));
    await intel.decryptAiConfig('{"result_path":"x"}');
    expect(store.getTranslateConfig()!.config, 'translate-blob');
  });

  test('outbound url policy', () {
    expect(() => validateOutboundUrl('http://api.example.com'),
        throwsA(isA<MailValidationError>()));
    validateOutboundUrl('https://api.example.com');
    validateOutboundUrl('http://localhost:11434');
    validateOutboundUrl('http://127.0.0.1:8080');
    expect(() => validateOutboundUrl('https://user:pw@example.com'),
        throwsA(isA<MailValidationError>()));
    expect(() => validateOutboundUrl('not a url'),
        throwsA(isA<MailValidationError>()));
  });

  test('deepl omits source_lang for auto and uppercases target', () async {
    final intel = service();
    await intel.saveTranslateConfig(
      'deepl',
      jsonEncode({'type': 'deepl', 'api_key': 'key', 'use_free_api': false}),
      true,
    );
    final result = await intel.translateText('hello', 'auto', 'zh');
    expect(result.translated, '你好');
    final request = requests.single;
    expect(request.headers['Authorization'], 'DeepL-Auth-Key key');
    final form = Uri.splitQueryString(request.body);
    expect(form.containsKey('source_lang'), isFalse);
    expect(form['target_lang'], 'ZH');
    expect(form['text'], 'hello');
  });

  test('deeplx body and segments', () async {
    final intel = service();
    await intel.saveTranslateConfig(
      'deeplx',
      jsonEncode({'type': 'deeplx', 'endpoint': 'https://deeplx.example.com/translate'}),
      true,
    );
    final result = await intel.translateText('Hello\nWorld', 'en', 'zh');
    expect(result.translated, '你好\n世界');
    expect(result.segments, hasLength(2));
    expect(result.segments.first.source, 'Hello');
    final body = jsonDecode(requests.single.body) as Map<String, dynamic>;
    expect(body['source_lang'], 'EN');
    expect(body['target_lang'], 'ZH');
  });

  test('llm translate builds the chat url and rejects empty completions',
      () async {
    final intel = service();
    await intel.saveTranslateConfig(
      'llm',
      jsonEncode({
        'type': 'llm',
        'endpoint': 'https://llm.example.com',
        'api_key': 'k',
        'model': 'm',
        'mode': 'completions',
      }),
      true,
    );
    final result = await intel.translateText('hello', 'en', 'zh');
    expect(result.translated, 'AI:hello');
    expect(requests.single.url.path, '/v1/chat/completions');
    await expectLater(
      intel.translateText('EMPTY', 'en', 'zh'),
      throwsA(predicate((e) =>
          e is TranslateException && e.message.contains('carried no text'))),
    );
    expect(chatUrl('https://api.openai.com/v1', LlmMode.completions),
        'https://api.openai.com/v1/chat/completions');
    expect(chatUrl('https://api.example.com/', LlmMode.responses),
        'https://api.example.com/v1/responses');
  });

  test('model listing: shapes, sorting, and the llm-only rule', () async {
    final intel = service();
    final ids = await intel.listTranslateModels(jsonEncode({
      'type': 'llm',
      'endpoint': 'https://llm.example.com',
      'api_key': 'k',
      'model': 'm',
      'mode': 'completions',
    }));
    expect(ids, ['a-model', 'b-model']);
    await expectLater(
      intel.listTranslateModels(jsonEncode(
          {'type': 'deepl', 'api_key': 'k', 'use_free_api': true})),
      throwsA(predicate((e) =>
          e is TranslateException &&
          e.message.contains('Only the LLM provider'))),
    );
    await expectLater(
      intel.listAiModels(jsonEncode({
        'type': 'generic',
        'endpoint': 'https://ai.example.com/generic',
        'prompt_param': 'prompt',
        'result_path': 'data.reply',
      })),
      throwsA(predicate((e) =>
          e is AiException && e.message.contains('no standard model list'))),
    );
  });

  test('ai polish via openai-compatible and generic providers', () async {
    final intel = service();
    await intel.saveAiConfig(
      'openai_compatible',
      jsonEncode({
        'type': 'openai_compatible',
        'endpoint': 'https://ai.example.com',
        'api_key': 'k',
        'model': 'm',
        'mode': 'completions',
      }),
      true,
    );
    final polished = await intel.polish('hello', AiTone.formal);
    expect(polished.text, 'AI:hello');
    expect(polished.engine, 'ai');
    final body = jsonDecode(requests.single.body) as Map<String, dynamic>;
    final system =
        ((body['messages'] as List).first as Map)['content'] as String;
    expect(system, contains('formal and professional'));
    expect(system, contains('Do not wrap it in code fences'));

    requests.clear();
    await intel.saveAiConfig(
      'generic',
      jsonEncode({
        'type': 'generic',
        'endpoint': 'https://ai.example.com/generic',
        'prompt_param': 'prompt',
        'result_path': 'data.reply',
      }),
      true,
    );
    final proofread = await intel.proofread('teh text');
    expect(proofread.text, 'generic-answer');
    final genericBody =
        jsonDecode(requests.single.body) as Map<String, dynamic>;
    expect(genericBody['prompt'], contains('teh text'));
  });

  test('compose translate falls back to the translate engine', () async {
    final intel = service();
    await intel.saveTranslateConfig(
      'deeplx',
      jsonEncode({'type': 'deeplx', 'endpoint': 'https://deeplx.example.com/translate'}),
      true,
    );
    final fallback = await intel.translateCompose('Hello\nWorld', 'en', 'zh');
    expect(fallback.engine, 'translate');
    expect(fallback.text, '你好\n世界');

    await intel.saveAiConfig(
      'openai_compatible',
      jsonEncode({
        'type': 'openai_compatible',
        'endpoint': 'https://ai.example.com',
        'api_key': 'k',
        'model': 'm',
        'mode': 'completions',
      }),
      true,
    );
    final ai = await intel.translateCompose('hello', 'en', 'zh');
    expect(ai.engine, 'ai');
    expect(ai.text, 'AI:hello');
  });

  test('summarize and reader intelligence over a stored message', () async {
    store.insertFullAccount(FullAccountRecord(
      id: 'acc',
      email: 'user@example.com',
      displayName: 'User',
      color: '#0ea5e9',
      provider: 'imap',
      createdAt: 1,
      updatedAt: 1,
      accountLabel: null,
      providerDisplayName: null,
    ));
    store.insertFolder(FolderRecord(
        id: 'f1', accountId: 'acc', remoteId: 'INBOX', name: 'Inbox', role: 'inbox'));
    store.insertMessage(
      MailMessage(
        id: 'msg1',
        accountId: 'acc',
        remoteId: 'r1',
        subject: 'Hi',
        snippet: '',
        fromAddress: 'a@example.com',
        fromName: 'A',
        bodyText: 'The meeting moved to Friday at 3pm.',
        bodyHtmlRaw: '',
        hasAttachments: false,
        isRead: true,
        isStarred: false,
        isDraft: false,
        date: 1700000000,
        isDeleted: false,
        createdAt: 1700000000,
        updatedAt: 1700000000,
      ),
      ['f1'],
    );
    final intel = service();
    // No AI configured yet.
    await expectLater(intel.summarizeMessage('msg1', 'en'),
        throwsA(isA<AiException>()));
    await intel.saveAiConfig(
      'openai_compatible',
      jsonEncode({
        'type': 'openai_compatible',
        'endpoint': 'https://ai.example.com',
        'api_key': 'k',
        'model': 'm',
        'mode': 'completions',
      }),
      true,
    );
    final summary = await intel.summarizeMessage('msg1', 'zh');
    expect(summary.text, contains('The meeting moved'));
    expect(summary.engine, 'ai');

    final assisted = await intel.readerIntelligence(
      const MessageWriteScope(accountId: 'acc', messageId: 'msg1'),
      summarize: true,
      targetLang: 'en',
    );
    expect(assisted.engine, 'ai');

    await intel.saveTranslateConfig(
      'deeplx',
      jsonEncode({'type': 'deeplx', 'endpoint': 'https://deeplx.example.com/translate'}),
      true,
    );
    final translated = await intel.readerIntelligence(
      const MessageWriteScope(accountId: 'acc', messageId: 'msg1'),
      summarize: false,
      targetLang: 'zh',
    );
    expect(translated.engine, 'translate');
    expect(translated.text, '你好\n世界');
  });

  test('settings face: size guard and decrypted round trip', () async {
    final intel = service();
    await expectLater(
      intel.saveSettings(
          ai: false, provider: 'deeplx', config: 'x' * 65537, enabled: true),
      throwsA(isA<MailValidationError>()),
    );
    final configJson = jsonEncode(
        {'type': 'deeplx', 'endpoint': 'https://deeplx.example.com/translate'});
    await intel.saveSettings(
        ai: false, provider: 'deeplx', config: configJson, enabled: true);
    final settings = await intel.settings();
    expect(settings.translate!.config, configJson);
    // The stored row is encrypted hex, not the plaintext JSON.
    expect(store.getTranslateConfig()!.config, isNot(configJson));
    intel.deleteSettings(ai: false);
    expect(store.getTranslateConfig(), isNull);
    expect(truncateChars('一二三四五', 3), '一二三…');
    expect(aiLanguageName('en-US'), 'English');
    expect(aiLanguageName('auto'), 'the same language as the input');
  });
}
