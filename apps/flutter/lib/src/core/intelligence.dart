// Intelligence: AI assistant + translation engines and their
// encrypted settings (port of pebble-mail intelligence/,
// pebble-ai and pebble-translate).
//
// Both settings rows keep their secret config field as a hex
// encoded AES-GCM envelope under separate purposes
// (translate_config.config / ai_config.config, record
// 'active'); legacy plaintext JSON rows are migrated to the
// encrypted form in place on first read, exactly like the Rust
// lazy migration, via a compare-and-swap on the stored blob.
//
// The configured global proxy is validated but not applied to
// the wire: package:http has no SOCKS support (the same
// documented gap as the OAuth/provider paths).
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'credential_store.dart';
import 'flags.dart';
import 'network_proxy.dart';
import 'pebble_crypto.dart';
import 'raw_message.dart';
import 'snippet.dart';
import 'store_write.dart';

class AiException implements Exception {
  AiException(this.message);
  final String message;
  @override
  String toString() => message;
}

class TranslateException implements Exception {
  TranslateException(this.message);
  final String message;
  @override
  String toString() => message;
}

const translateConfigPurpose = 'translate_config.config';
const aiConfigPurpose = 'ai_config.config';
const activeConfigId = 'active';
const maxSummaryChars = 12000;
const maxComposeChars = 20000;

// ---------------------------------------------------------------------------
// Hex (intelligence/translate.rs).
// ---------------------------------------------------------------------------

Uint8List hexDecode(String value) {
  if (value.length % 2 != 0) {
    throw StateError('Invalid hex string length');
  }
  int nibble(int unit) {
    if (unit >= 0x30 && unit <= 0x39) return unit - 0x30;
    if (unit >= 0x61 && unit <= 0x66) return unit - 0x61 + 10;
    if (unit >= 0x41 && unit <= 0x46) return unit - 0x41 + 10;
    throw StateError('Invalid hex digit');
  }

  final out = Uint8List(value.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = (nibble(value.codeUnitAt(i * 2)) << 4) |
        nibble(value.codeUnitAt(i * 2 + 1));
  }
  return out;
}

String hexEncode(List<int> bytes) =>
    [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

// ---------------------------------------------------------------------------
// Outbound URL policy (shared by AI and translate settings).
// ---------------------------------------------------------------------------

void validateOutboundUrl(String value) {
  final Uri url;
  try {
    url = Uri.parse(value);
  } catch (_) {
    throw MailValidationError('Invalid service URL');
  }
  if (url.userInfo.isNotEmpty || url.hasFragment || url.host.isEmpty) {
    throw MailValidationError(
        'Service URLs must not contain credentials or fragments');
  }
  if (url.scheme == 'https') return;
  if (url.scheme == 'http' &&
      (url.host == 'localhost' ||
          url.host == '127.0.0.1' ||
          url.host == '::1')) {
    return;
  }
  throw MailValidationError(
      'Use HTTPS for remote services, or HTTP on localhost');
}

// ---------------------------------------------------------------------------
// Shared OpenAI-compatible plumbing (pebble-translate llm.rs /
// models.rs).
// ---------------------------------------------------------------------------

enum LlmMode { completions, responses }

LlmMode llmModeFromJson(Object? value) =>
    value == 'responses' ? LlmMode.responses : LlmMode.completions;

String llmModeJson(LlmMode mode) =>
    mode == LlmMode.responses ? 'responses' : 'completions';

/// chat_url: appends the mode path without doubling a trailing
/// /v1 segment.
String chatUrl(String endpoint, LlmMode mode) {
  var base = endpoint.trim();
  while (base.endsWith('/')) {
    base = base.substring(0, base.length - 1);
  }
  final path = mode == LlmMode.completions ? 'chat/completions' : 'responses';
  if (base.endsWith('/v1')) return '$base/$path';
  return '$base/v1/$path';
}

/// models_url (models.rs).
String modelsUrl(String endpoint) {
  var base = endpoint.trim();
  while (base.endsWith('/')) {
    base = base.substring(0, base.length - 1);
  }
  if (base.endsWith('/models')) return base;
  if (base.endsWith('/v1')) return '$base/models';
  return '$base/v1/models';
}

String _llmLanguageName(String code) {
  final normalized = code.trim().toLowerCase();
  return switch (normalized) {
    'zh' || 'zh-cn' || 'zh-hans' || 'zh-hans-cn' || 'cn' =>
      'Chinese (Simplified)',
    'zh-tw' || 'zh-hant' || 'zh-hk' => 'Chinese (Traditional)',
    'en' || 'en-us' || 'en-gb' => 'English',
    'ja' || 'jp' => 'Japanese',
    'ko' || 'kr' => 'Korean',
    'fr' => 'French',
    'de' => 'German',
    'es' => 'Spanish',
    'pt' => 'Portuguese',
    'it' => 'Italian',
    'ru' => 'Russian',
    'ar' => 'Arabic',
    _ => normalized,
  };
}

bool _isAutoLanguage(String code) {
  final normalized = code.trim().toLowerCase();
  return normalized.isEmpty || normalized == 'auto';
}

const llmSeparator = '⸻';

/// The translate system prompt (llm.rs system_prompt).
String llmTranslateSystemPrompt(String from, String to) {
  final source = _isAutoLanguage(from)
      ? 'Detect the source language automatically.'
      : 'The source language is ${_llmLanguageName(from)}.';
  return 'You are a professional translator. $source Translate the '
      'following text to ${_llmLanguageName(to)}. Output ONLY the '
      'translation, nothing else. Preserve the original line breaks, '
      'and leave any line that consists only of $llmSeparator exactly '
      'as it is.';
}

String? _llmTextOf(Object? value) {
  final String text;
  if (value is String) {
    text = value;
  } else if (value is List) {
    text = [
      for (final part in value)
        if (part is Map && part['text'] is String) part['text'] as String,
    ].join();
  } else {
    return null;
  }
  return text.trim().isEmpty ? null : text;
}

/// extract_content (llm.rs).
String? extractLlmContent(LlmMode mode, Object? json) {
  if (json is! Map) return null;
  switch (mode) {
    case LlmMode.completions:
      final choices = json['choices'];
      if (choices is! List || choices.isEmpty) return null;
      final choice = choices.first;
      if (choice is! Map) return null;
      final message = choice['message'];
      if (message is Map) {
        final content = _llmTextOf(message['content']);
        if (content != null) return content;
      }
      return _llmTextOf(choice['text']);
    case LlmMode.responses:
      final output = json['output'];
      if (output is! List) return null;
      final joined = [
        for (final item in output)
          if (item is Map) _llmTextOf(item['content']) ?? '',
      ].join();
      if (joined.isEmpty) return _llmTextOf(json['output_text']);
      return joined;
  }
}

String _sortedKeys(Object? value) {
  if (value is! Map) return '';
  final keys = [for (final key in value.keys) '$key']..sort();
  return '[${keys.join(', ')}]';
}

String _describeShape(Object? json) {
  final parts = <String>['top-level: ${_sortedKeys(json)}'];
  if (json is Map) {
    final choices = json['choices'];
    if (choices is List && choices.isNotEmpty && choices.first is Map) {
      final choice = choices.first as Map;
      parts.add('choices[0]: ${_sortedKeys(choice)}');
      final reason = choice['finish_reason'];
      if (reason is String) parts.add('finish_reason: $reason');
      if (choice['message'] is Map) {
        parts.add('message: ${_sortedKeys(choice['message'])}');
      }
    }
    final output = json['output'];
    if (output is List) {
      final types = [
        for (final item in output)
          item is Map && item['type'] is String ? item['type'] as String : '-',
      ];
      parts.add('output items: [${types.join(', ')}]');
    }
  }
  return parts.join('; ');
}

class LlmNoContentError implements Exception {
  LlmNoContentError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// extract_content_or_error: names the response shape instead of
/// failing quietly.
String extractLlmContentOrError(LlmMode mode, Object? json) {
  final text = extractLlmContent(mode, json);
  if (text != null && text.trim().isNotEmpty) return text;
  final modeName = mode == LlmMode.completions ? 'completions' : 'responses';
  throw LlmNoContentError('the $modeName response carried no text '
      '(${_describeShape(json)}); check that the configured mode '
      'matches the endpoint');
}

/// fetch_model_ids (models.rs): sorted, de-duplicated ids.
List<String> extractModelIds(Object? json) {
  List<Object?>? findList(Object? value) {
    if (value is List) return value;
    if (value is Map) {
      for (final key in const ['data', 'models', 'model', 'result']) {
        final inner = value[key];
        if (inner is List) return inner;
        if (inner is Map) {
          final nested = findList(inner);
          if (nested != null) return nested;
        }
      }
    }
    return null;
  }

  String? idOf(Object? item) {
    if (item is String) {
      final text = item.trim();
      return text.isEmpty ? null : text;
    }
    if (item is Map) {
      for (final key in const ['id', 'name', 'model', 'slug']) {
        final value = item[key];
        if (value is String && value.trim().isNotEmpty) return value.trim();
      }
    }
    return null;
  }

  final items = findList(json);
  if (items == null) return const [];
  final ids = [for (final item in items) idOf(item)]
      .whereType<String>()
      .toSet()
      .toList()
    ..sort();
  return ids;
}

String _statusText(http.Response response) {
  final reason = response.reasonPhrase;
  return reason == null || reason.isEmpty
      ? '${response.statusCode}'
      : '${response.statusCode} $reason';
}

// ---------------------------------------------------------------------------
// Translate providers (pebble-translate).
// ---------------------------------------------------------------------------

sealed class TranslateProviderConfig {
  static TranslateProviderConfig fromJson(Map<String, dynamic> json) {
    String requireString(String key) {
      final value = json[key];
      if (value is! String) throw FormatException('missing $key');
      return value;
    }

    switch (json['type']) {
      case 'deeplx':
        return DeepLxTranslateConfig(endpoint: requireString('endpoint'));
      case 'deepl':
        final free = json['use_free_api'];
        if (free is! bool) throw const FormatException('missing use_free_api');
        return DeepLTranslateConfig(
            apiKey: requireString('api_key'), useFreeApi: free);
      case 'generic_api':
        return GenericTranslateConfig(
          endpoint: requireString('endpoint'),
          apiKey: json['api_key'] as String?,
          sourceLangParam: requireString('source_lang_param'),
          targetLangParam: requireString('target_lang_param'),
          textParam: requireString('text_param'),
          resultPath: requireString('result_path'),
        );
      case 'llm':
        return LlmTranslateConfig(
          endpoint: requireString('endpoint'),
          apiKey: requireString('api_key'),
          model: requireString('model'),
          mode: llmModeFromJson(json['mode']),
        );
      default:
        throw FormatException('unknown provider type: ${json['type']}');
    }
  }
}

class DeepLxTranslateConfig extends TranslateProviderConfig {
  DeepLxTranslateConfig({required this.endpoint});
  final String endpoint;
}

class DeepLTranslateConfig extends TranslateProviderConfig {
  DeepLTranslateConfig({required this.apiKey, required this.useFreeApi});
  final String apiKey;
  final bool useFreeApi;
}

class GenericTranslateConfig extends TranslateProviderConfig {
  GenericTranslateConfig({
    required this.endpoint,
    required this.apiKey,
    required this.sourceLangParam,
    required this.targetLangParam,
    required this.textParam,
    required this.resultPath,
  });
  final String endpoint;
  final String? apiKey;
  final String sourceLangParam;
  final String targetLangParam;
  final String textParam;
  final String resultPath;
}

class LlmTranslateConfig extends TranslateProviderConfig {
  LlmTranslateConfig({
    required this.endpoint,
    required this.apiKey,
    required this.model,
    required this.mode,
  });
  final String endpoint;
  final String apiKey;
  final String model;
  final LlmMode mode;
}

void validateTranslateProviderConfig(TranslateProviderConfig config) {
  switch (config) {
    case DeepLxTranslateConfig(:final endpoint):
      validateOutboundUrl(endpoint);
    case GenericTranslateConfig(:final endpoint):
      validateOutboundUrl(endpoint);
    case LlmTranslateConfig(:final endpoint):
      validateOutboundUrl(endpoint);
    case DeepLTranslateConfig():
      break;
  }
}

class BilingualSegment {
  const BilingualSegment({required this.source, required this.target});
  final String source;
  final String target;
}

class TranslateResult {
  const TranslateResult({required this.translated, required this.segments});
  final String translated;
  final List<BilingualSegment> segments;
}

/// build_segments (deeplx.rs): line-wise pairing, blank source
/// lines dropped.
List<BilingualSegment> buildSegments(String source, String target) {
  final sourceLines = source.split('\n');
  final targetLines = target.split('\n');
  final segments = <BilingualSegment>[];
  final count = sourceLines.length < targetLines.length
      ? sourceLines.length
      : targetLines.length;
  for (var i = 0; i < count; i++) {
    if (sourceLines[i].trim().isEmpty) continue;
    segments.add(BilingualSegment(source: sourceLines[i], target: targetLines[i]));
  }
  return segments;
}

/// resolve_json_path (generic.rs): dotted path, numeric parts
/// index into lists.
Object? resolveJsonPath(Object? value, String path) {
  var current = value;
  for (final part in path.split('.')) {
    final index = int.tryParse(part);
    if (index != null) {
      if (current is List && index >= 0 && index < current.length) {
        current = current[index];
      } else {
        return null;
      }
    } else if (current is Map) {
      current = current[part];
    } else {
      return null;
    }
  }
  return current;
}

class TranslateService {
  TranslateService(this._client);

  final http.Client _client;

  Future<TranslateResult> translate(
    TranslateProviderConfig config,
    String text,
    String from,
    String to,
  ) async {
    switch (config) {
      case DeepLxTranslateConfig(:final endpoint):
        return _deepLx(endpoint, text, from, to);
      case DeepLTranslateConfig(:final apiKey, :final useFreeApi):
        return _deepL(apiKey, useFreeApi, text, from, to);
      case GenericTranslateConfig config:
        return _generic(config, text, from, to);
      case LlmTranslateConfig config:
        return _llm(config, text, from, to);
    }
  }

  Future<http.Response> _post(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    required String failurePrefix,
  }) async {
    try {
      return await _client.post(url, headers: headers, body: body);
    } catch (e) {
      throw TranslateException('$failurePrefix: $e');
    }
  }

  Future<TranslateResult> _deepLx(
      String endpoint, String text, String from, String to) async {
    final fromTrimmed = from.trim();
    final omitSource =
        fromTrimmed.isEmpty || fromTrimmed.toLowerCase() == 'auto';
    final body = <String, dynamic>{
      'text': text,
      if (!omitSource) 'source_lang': fromTrimmed.toUpperCase(),
      'target_lang': to.trim().toUpperCase(),
    };
    final response = await _post(
      Uri.parse(endpoint),
      headers: {'content-type': 'application/json'},
      body: jsonEncode(body),
      failurePrefix: 'DeepLX request failed',
    );
    final Object? json;
    try {
      json = jsonDecode(response.body);
    } catch (e) {
      throw TranslateException('DeepLX response parse failed: $e');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw TranslateException(
          'DeepLX error ${_statusText(response)}: ${jsonEncode(json)}');
    }
    final translated =
        (json is Map && json['data'] is String) ? json['data'] as String : '';
    return TranslateResult(
        translated: translated, segments: buildSegments(text, translated));
  }

  Future<TranslateResult> _deepL(
      String apiKey, bool useFreeApi, String text, String from, String to) async {
    final base = useFreeApi
        ? 'https://api-free.deepl.com/v2/translate'
        : 'https://api.deepl.com/v2/translate';
    final fromTrimmed = from.trim();
    final omitSource =
        fromTrimmed.isEmpty || fromTrimmed.toLowerCase() == 'auto';
    final form = <String, String>{
      'text': text,
      'target_lang': to.trim().toUpperCase(),
      if (!omitSource) 'source_lang': fromTrimmed.toUpperCase(),
    };
    final response = await _post(
      Uri.parse(base),
      headers: {'Authorization': 'DeepL-Auth-Key $apiKey'},
      body: form,
      failurePrefix: 'DeepL request failed',
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw TranslateException(
          'DeepL error ${_statusText(response)}: ${response.body}');
    }
    final Object? json;
    try {
      json = jsonDecode(response.body);
    } catch (e) {
      throw TranslateException('DeepL parse failed: $e');
    }
    var translated = '';
    if (json is Map && json['translations'] is List) {
      final list = json['translations'] as List;
      if (list.isNotEmpty && list.first is Map) {
        final value = (list.first as Map)['text'];
        if (value is String) translated = value;
      }
    }
    return TranslateResult(
        translated: translated, segments: buildSegments(text, translated));
  }

  Future<TranslateResult> _generic(
      GenericTranslateConfig config, String text, String from, String to) async {
    final body = <String, dynamic>{
      config.textParam: text,
      config.sourceLangParam: from,
      config.targetLangParam: to,
    };
    final response = await _post(
      Uri.parse(config.endpoint),
      headers: {
        'content-type': 'application/json',
        if (config.apiKey != null)
          'Authorization': 'Bearer ${config.apiKey}',
      },
      body: jsonEncode(body),
      failurePrefix: 'Translate API request failed',
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw TranslateException(
          'Translate API error ${_statusText(response)}: ${response.body}');
    }
    final Object? json;
    try {
      json = jsonDecode(response.body);
    } catch (e) {
      throw TranslateException('Translate API parse failed: $e');
    }
    final value = resolveJsonPath(json, config.resultPath);
    final translated = value is String ? value : '';
    return TranslateResult(
        translated: translated, segments: buildSegments(text, translated));
  }

  Future<TranslateResult> _llm(
      LlmTranslateConfig config, String text, String from, String to) async {
    final prompt = llmTranslateSystemPrompt(from, to);
    final body = config.mode == LlmMode.completions
        ? {
            'model': config.model,
            'messages': [
              {'role': 'system', 'content': prompt},
              {'role': 'user', 'content': text},
            ],
            'temperature': 0.3,
          }
        : {
            'model': config.model,
            'input': '$prompt\n\n$text',
          };
    final response = await _post(
      Uri.parse(chatUrl(config.endpoint, config.mode)),
      headers: {
        'content-type': 'application/json',
        'Authorization': 'Bearer ${config.apiKey}',
      },
      body: jsonEncode(body),
      failurePrefix: 'LLM request failed',
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw TranslateException(
          'LLM error ${_statusText(response)}: ${response.body}');
    }
    final Object? json;
    try {
      json = jsonDecode(response.body);
    } catch (e) {
      throw TranslateException('LLM parse failed: $e');
    }
    final String translated;
    try {
      translated = extractLlmContentOrError(config.mode, json);
    } on LlmNoContentError catch (e) {
      throw TranslateException(e.message);
    }
    return TranslateResult(
        translated: translated, segments: buildSegments(text, translated));
  }

  /// fetch_model_ids against an OpenAI-compatible endpoint.
  Future<List<String>> fetchModelIds(
      String endpoint, String? apiKey) async {
    final headers = <String, String>{};
    final key = apiKey?.trim();
    if (key != null && key.isNotEmpty) {
      headers['Authorization'] = 'Bearer $key';
    }
    final http.Response response;
    try {
      response = await _client.get(Uri.parse(modelsUrl(endpoint)), headers: headers);
    } catch (e) {
      throw TranslateException('Model list request failed: $e');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final body = response.body.trim();
      final clipped =
          body.length > 300 ? body.substring(0, 300) : body;
      throw TranslateException(
          'Model list error ${_statusText(response)}: $clipped');
    }
    final Object? json;
    try {
      json = jsonDecode(response.body);
    } catch (e) {
      throw TranslateException('Model list parse failed: $e');
    }
    return extractModelIds(json);
  }
}

// ---------------------------------------------------------------------------
// AI providers (pebble-ai).
// ---------------------------------------------------------------------------

sealed class AiProviderConfig {
  String get endpoint;

  static AiProviderConfig fromJson(Map<String, dynamic> json) {
    String requireString(String key) {
      final value = json[key];
      if (value is! String) throw FormatException('missing $key');
      return value;
    }

    switch (json['type']) {
      case 'openai_compatible':
        return OpenAiCompatibleConfig(
          endpoint: requireString('endpoint'),
          apiKey: requireString('api_key'),
          model: requireString('model'),
          mode: llmModeFromJson(json['mode']),
        );
      case 'generic':
        return GenericAiConfig(
          endpoint: requireString('endpoint'),
          apiKey: json['api_key'] as String?,
          model: json['model'] as String?,
          promptParam: requireString('prompt_param'),
          resultPath: requireString('result_path'),
        );
      default:
        throw FormatException('unknown provider type: ${json['type']}');
    }
  }
}

class OpenAiCompatibleConfig extends AiProviderConfig {
  OpenAiCompatibleConfig({
    required this.endpoint,
    required this.apiKey,
    required this.model,
    required this.mode,
  });
  @override
  final String endpoint;
  final String apiKey;
  final String model;
  final LlmMode mode;
}

class GenericAiConfig extends AiProviderConfig {
  GenericAiConfig({
    required this.endpoint,
    required this.apiKey,
    required this.model,
    required this.promptParam,
    required this.resultPath,
  });
  @override
  final String endpoint;
  final String? apiKey;
  final String? model;
  final String promptParam;
  final String resultPath;
}

void validateAiProviderConfig(AiProviderConfig config) {
  validateOutboundUrl(config.endpoint);
  if (config is GenericAiConfig) {
    if (config.promptParam.trim().isEmpty) {
      throw MailValidationError('The prompt field name must not be empty');
    }
    if (config.resultPath.trim().isEmpty) {
      throw MailValidationError('The result path must not be empty');
    }
  }
}

enum AiTone { neutral, formal, friendly, concise }

enum AiLength { short, medium, long }

enum AiAction { summarize, polish, proofread, translate, helpWrite }

String aiToneDescribe(AiTone tone) => switch (tone) {
      AiTone.neutral => 'natural and neutral',
      AiTone.formal => 'formal and professional',
      AiTone.friendly => 'warm and friendly',
      AiTone.concise => 'concise and to the point',
    };

String aiLengthDescribe(AiLength length) => switch (length) {
      AiLength.short => '2 to 3 short sentences',
      AiLength.medium => 'one or two short paragraphs',
      AiLength.long => 'three to four paragraphs',
    };

String aiActionName(AiAction action) => switch (action) {
      AiAction.summarize => 'Summarize',
      AiAction.polish => 'Polish',
      AiAction.proofread => 'Proofread',
      AiAction.translate => 'Translate',
      AiAction.helpWrite => 'HelpWrite',
    };

/// prompt.rs language_name: base-code mapping (different from
/// the translate prompt's table).
String aiLanguageName(String code) {
  final normalized = code.trim().toLowerCase();
  final base = normalized.split(RegExp('[-_]')).first;
  return switch (base) {
    'zh' => 'Simplified Chinese',
    'en' => 'English',
    'ja' => 'Japanese',
    'ko' => 'Korean',
    'fr' => 'French',
    'de' => 'German',
    'es' => 'Spanish',
    'pt' => 'Portuguese',
    'ru' => 'Russian',
    'it' => 'Italian',
    'nl' => 'Dutch',
    'ar' => 'Arabic',
    'hi' => 'Hindi',
    'th' => 'Thai',
    'vi' => 'Vietnamese',
    'auto' || '' => 'the same language as the input',
    _ => code.trim(),
  };
}

const _outputContract = 'Return ONLY the resulting text. Do not '
    'wrap it in code fences or quotes, do not add explanations, '
    'and keep every line break that belongs to the result.';

(String, String) aiSummarizePrompt(String content, String targetLang) {
  final system = 'You are an email assistant that summarises '
      'received mail for a busy reader. Write the summary in '
      '${aiLanguageName(targetLang)}. Start with one sentence '
      'stating what the email is about, then list the key points '
      'as at most five short bullet points prefixed with "- ". '
      'Preserve names, dates, amounts and action items exactly. '
      'Never invent details that are not in the email. $_outputContract';
  return (system, content);
}

(String, String) aiPolishPrompt(String text, AiTone tone) {
  final system = 'You are an editor who rewrites email drafts. '
      'Rewrite the text so it reads ${aiToneDescribe(tone)} while '
      'keeping the original language, meaning, facts and line '
      'breaks. Do not add new information and do not answer the '
      'email. $_outputContract';
  return (system, text);
}

(String, String) aiProofreadPrompt(String text) {
  const system = 'You are a proofreader. Fix grammar, spelling, '
      'punctuation and typos in the text. Keep the original '
      'language, wording, tone and line breaks — change only what '
      'is actually wrong. Do not rewrite sentences that are '
      'already correct and do not add new content. $_outputContract';
  return (system, text);
}

(String, String) aiTranslatePrompt(String text, String from, String to) {
  final system = 'You are a professional translator. Translate '
      'the text from ${aiLanguageName(from)} to ${aiLanguageName(to)}. '
      'Keep the tone and formatting of the original. $_outputContract';
  return (system, text);
}

(String, String) aiHelpWritePrompt(
  String intent,
  AiTone tone,
  AiLength length,
  String targetLang,
  String? context,
) {
  var system = 'You are an assistant that drafts email bodies '
      'from a short instruction. Write the body in '
      '${aiLanguageName(targetLang)} in a ${aiToneDescribe(tone)} '
      'tone, about ${aiLengthDescribe(length)} long. Include a '
      'greeting and a sign-off only when the instruction calls '
      'for one. Do not write a subject line and do not add '
      'placeholder text such as [your name] unless the instruction '
      'asks for it. $_outputContract';
  final trimmed = context?.trim();
  final String user;
  if (trimmed != null && trimmed.isNotEmpty) {
    system += ' The instruction may refer to the quoted message '
        'below; stay consistent with it.';
    user = 'Quoted message:\n$trimmed\n\nInstruction: $intent';
  } else {
    user = 'Instruction: $intent';
  }
  return (system, user);
}

class AiResult {
  const AiResult({required this.text, required this.engine});
  final String text;
  final String engine;
}

class AiService {
  AiService(this._client);

  final http.Client _client;

  Future<Object?> _postJson(String url, String? apiKey, Object body) async {
    final http.Response response;
    try {
      response = await _client.post(
        Uri.parse(url),
        headers: {
          'content-type': 'application/json',
          if (apiKey != null && apiKey.trim().isNotEmpty)
            'Authorization': 'Bearer $apiKey',
        },
        body: jsonEncode(body),
      );
    } catch (e) {
      throw AiException('AI request failed: $e');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AiException(
          'AI service error ${_statusText(response)}: ${response.body}');
    }
    try {
      return jsonDecode(response.body);
    } catch (e) {
      throw AiException('AI response parse failed: $e');
    }
  }

  /// complete (pebble-ai): one system/user round trip.
  Future<String> complete(
      AiProviderConfig config, String system, String user) async {
    switch (config) {
      case OpenAiCompatibleConfig config:
        if (config.mode == LlmMode.completions) {
          return _completeChat(config, system, user);
        }
        final json = await _postJson(
          chatUrl(config.endpoint, config.mode),
          config.apiKey,
          {
            'model': config.model,
            'instructions': system,
            'input': user,
          },
        );
        final String text;
        try {
          text = extractLlmContentOrError(config.mode, json);
        } on LlmNoContentError catch (e) {
          throw AiException(e.message);
        }
        // Some OpenAI-compatible gateways accept /responses but ignore
        // `input`, so the model only sees the instructions and answers
        // "no email was provided". Retry once over chat/completions,
        // which every compatible gateway understands.
        if (!looksLikeMissingInput(text)) return text;
        return _completeChat(config, system, user);
      case GenericAiConfig config:
        final body = <String, dynamic>{
          config.promptParam: '$system\n\n$user',
          if (config.model != null && config.model!.trim().isNotEmpty)
            'model': config.model,
        };
        final json = await _postJson(config.endpoint, config.apiKey, body);
        final value = resolveJsonPath(json, config.resultPath);
        return value is String ? value : '';
    }
  }

  Future<String> _completeChat(
    OpenAiCompatibleConfig config,
    String system,
    String user,
  ) async {
    final json = await _postJson(
      chatUrl(config.endpoint, LlmMode.completions),
      config.apiKey,
      {
        'model': config.model,
        'messages': [
          {'role': 'system', 'content': system},
          {'role': 'user', 'content': user},
        ],
      },
    );
    try {
      return extractLlmContentOrError(LlmMode.completions, json);
    } on LlmNoContentError catch (e) {
      throw AiException(e.message);
    }
  }

  Future<String> summarize(
      AiProviderConfig config, String content, String targetLang) {
    final (system, user) = aiSummarizePrompt(content, targetLang);
    return complete(config, system, user);
  }

  Future<String> polish(AiProviderConfig config, String text, AiTone tone) {
    final (system, user) = aiPolishPrompt(text, tone);
    return complete(config, system, user);
  }

  Future<String> proofread(AiProviderConfig config, String text) {
    final (system, user) = aiProofreadPrompt(text);
    return complete(config, system, user);
  }

  Future<String> translate(
      AiProviderConfig config, String text, String from, String to) {
    final (system, user) = aiTranslatePrompt(text, from, to);
    return complete(config, system, user);
  }

  Future<String> helpWrite(
    AiProviderConfig config,
    String intent,
    AiTone tone,
    AiLength length,
    String targetLang,
    String? context,
  ) {
    final (system, user) =
        aiHelpWritePrompt(intent, tone, length, targetLang, context);
    return complete(config, system, user);
  }
}

// ---------------------------------------------------------------------------
// Encrypted settings + session face (pebble-mail intelligence/).
// ---------------------------------------------------------------------------

/// True when a reply shows the model never received the text we sent.
bool looksLikeMissingInput(String text) {
  final lower = text.toLowerCase();
  if (lower.contains('no email was provided') ||
      lower.contains('no content was provided') ||
      lower.contains('no text was provided') ||
      lower.contains('nothing to summarize') ||
      lower.contains('nothing to summarise')) {
    return true;
  }
  return lower.contains('please paste') &&
      (lower.contains('summar') || lower.contains('translat'));
}

String truncateChars(String text, int limit) {
  if (text.runes.length <= limit) return text;
  return '${String.fromCharCodes(text.runes.take(limit))}…';
}

class AssistantResult {
  const AssistantResult({
    required this.text,
    required this.engine,
    this.segments = const [],
  });
  final String text;
  final String engine;
  final List<BilingualSegment> segments;
}

enum AssistantAction { polish, proofread, translate, helpWrite }

void validateLanguage(String value) {
  if (value.isEmpty ||
      utf8.encode(value).length > 128 ||
      value.runes.any((r) => r < 0x20 || (r >= 0x7f && r <= 0x9f))) {
    throw MailValidationError('Enter a target language');
  }
}

class IntelligenceService {
  IntelligenceService(this.store, this.creds, this.crypto, {http.Client? client})
      : translateService = TranslateService(client ?? http.Client()),
        aiService = AiService(client ?? http.Client());

  final PebbleStoreWriter store;
  final CredentialStore creds;
  final PebbleCrypto crypto;
  final TranslateService translateService;
  final AiService aiService;

  /// The global proxy is validated before any request (the Rust
  /// client builder rejects an invalid proxy the same way).
  Future<void> _checkProxy() async {
    final proxy = await getGlobalProxy(creds);
    if (proxy != null) {
      final error = validateProxyConfig(proxy);
      if (error != null) throw StateError(error);
    }
  }

  // --- Config codecs -------------------------------------------------

  Future<String> _decryptConfig(
    String stored, {
    required String purpose,
    required bool Function(String, String) compareExchange,
    required Object Function(String) utf8Error,
  }) async {
    var isJson = false;
    try {
      jsonDecode(stored);
      isJson = true;
    } catch (_) {}
    if (isJson) {
      // Legacy plaintext config — migrate to encrypted form.
      final encrypted = await _encryptConfig(stored, purpose);
      compareExchange(stored, encrypted);
      return stored;
    }
    final bytes = hexDecode(stored);
    final decrypted = await crypto.decryptFor(purpose, activeConfigId, bytes);
    final String plaintext;
    try {
      plaintext = utf8.decode(decrypted.plaintext);
    } catch (e) {
      throw utf8Error('$e');
    }
    if (decrypted.needsMigration) {
      final encrypted = await _encryptConfig(plaintext, purpose);
      compareExchange(stored, encrypted);
    }
    return plaintext;
  }

  Future<String> _encryptConfig(String plaintext, String purpose) async {
    final encrypted =
        await crypto.encryptFor(purpose, activeConfigId, utf8.encode(plaintext));
    return hexEncode(encrypted);
  }

  Future<String> decryptTranslateConfig(String stored) => _decryptConfig(
        stored,
        purpose: translateConfigPurpose,
        compareExchange: store.compareExchangeTranslateConfigBlob,
        utf8Error: (e) =>
            StateError('Invalid UTF-8 in decrypted config: $e'),
      );

  Future<String> encryptTranslateConfig(String plaintext) =>
      _encryptConfig(plaintext, translateConfigPurpose);

  Future<String> decryptAiConfig(String stored) => _decryptConfig(
        stored,
        purpose: aiConfigPurpose,
        compareExchange: store.compareExchangeAiConfigBlob,
        utf8Error: (e) => AiException('Invalid UTF-8 in decrypted AI config: $e'),
      );

  Future<String> encryptAiConfig(String plaintext) =>
      _encryptConfig(plaintext, aiConfigPurpose);

  // --- Translate side --------------------------------------------------

  Future<TranslateProviderConfig> _parseTranslateConfig(String config) async {
    try {
      final decoded = jsonDecode(config);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('not a JSON object');
      }
      return TranslateProviderConfig.fromJson(decoded);
    } catch (e) {
      throw TranslateException('Invalid config: $e');
    }
  }

  Future<TranslateResult> translateText(
      String text, String fromLang, String toLang) async {
    final stored = store.getTranslateConfig();
    if (stored == null) {
      throw TranslateException('No translate engine configured');
    }
    if (!stored.isEnabled) {
      throw TranslateException('Translation is disabled');
    }
    final decrypted = await decryptTranslateConfig(stored.config);
    final config = await _parseTranslateConfig(decrypted);
    validateTranslateProviderConfig(config);
    await _checkProxy();
    return translateService.translate(config, text, fromLang, toLang);
  }

  Future<TranslateConfigRecord?> getTranslateConfigDecrypted() async {
    final stored = store.getTranslateConfig();
    if (stored == null) return null;
    final decrypted = await decryptTranslateConfig(stored.config);
    return TranslateConfigRecord(
      id: stored.id,
      providerType: stored.providerType,
      config: decrypted,
      isEnabled: stored.isEnabled,
      createdAt: stored.createdAt,
      updatedAt: stored.updatedAt,
    );
  }

  Future<void> saveTranslateConfig(
      String providerType, String config, bool isEnabled) async {
    final parsed = await _parseTranslateConfig(config);
    validateTranslateProviderConfig(parsed);
    final encrypted = await encryptTranslateConfig(config);
    final now = PebbleStoreWriter.nowSeconds();
    store.saveTranslateConfigRecord(TranslateConfigRecord(
      id: activeConfigId,
      providerType: providerType,
      config: encrypted,
      isEnabled: isEnabled,
      createdAt: now,
      updatedAt: now,
    ));
  }

  Future<String> testTranslateConnection(String config) async {
    final parsed = await _parseTranslateConfig(config);
    validateTranslateProviderConfig(parsed);
    await _checkProxy();
    final result = await translateService.translate(parsed, 'Hello', 'en', 'zh');
    return result.translated;
  }

  Future<List<String>> listTranslateModels(String config) async {
    final parsed = await _parseTranslateConfig(config);
    final LlmTranslateConfig llm;
    if (parsed is LlmTranslateConfig) {
      llm = parsed;
    } else {
      throw TranslateException('Only the LLM provider can list models; '
          'the other engines have a fixed model set.');
    }
    validateOutboundUrl(llm.endpoint);
    await _checkProxy();
    return translateService.fetchModelIds(llm.endpoint, llm.apiKey);
  }

  // --- AI side ---------------------------------------------------------

  Future<AiProviderConfig> _parseAiConfig(
      String config, String errorPrefix) async {
    try {
      final decoded = jsonDecode(config);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('not a JSON object');
      }
      return AiProviderConfig.fromJson(decoded);
    } catch (e) {
      throw AiException('$errorPrefix: $e');
    }
  }

  Future<AiProviderConfig?> _loadEnabledAiProvider() async {
    final stored = store.getAiConfig();
    if (stored == null || !stored.isEnabled) return null;
    final decrypted = await decryptAiConfig(stored.config);
    return _parseAiConfig(decrypted, 'Invalid AI config');
  }

  Future<AiProviderConfig> _requireAiProvider() async {
    final provider = await _loadEnabledAiProvider();
    if (provider == null) {
      throw AiException(
          'No AI service configured. Set one up in Settings › AI.');
    }
    return provider;
  }

  Future<AiConfigRecord?> getAiConfigDecrypted() async {
    final stored = store.getAiConfig();
    if (stored == null) return null;
    final decrypted = await decryptAiConfig(stored.config);
    return stored.copyWith(config: decrypted);
  }

  Future<void> saveAiConfig(
      String providerType, String config, bool isEnabled) async {
    final parsed = await _parseAiConfig(config, 'Invalid config');
    validateAiProviderConfig(parsed);
    final encrypted = await encryptAiConfig(config);
    final now = PebbleStoreWriter.nowSeconds();
    store.saveAiConfigRecord(AiConfigRecord(
      id: activeConfigId,
      providerType: providerType,
      config: encrypted,
      isEnabled: isEnabled,
      createdAt: now,
      updatedAt: now,
    ));
  }

  Future<String> testAiConnection(String config) async {
    final parsed = await _parseAiConfig(config, 'Invalid config');
    validateAiProviderConfig(parsed);
    await _checkProxy();
    final reply = await aiService.complete(
      parsed,
      'You are a connectivity probe. Reply with the single word: ok',
      'ok?',
    );
    return reply.trim();
  }

  Future<List<String>> listAiModels(String config) async {
    final parsed = await _parseAiConfig(config, 'Invalid config');
    final OpenAiCompatibleConfig target;
    if (parsed is OpenAiCompatibleConfig) {
      target = parsed;
    } else {
      throw AiException('This provider has no standard model list '
          'endpoint. Type the model name instead.');
    }
    validateOutboundUrl(target.endpoint);
    await _checkProxy();
    try {
      return await translateService.fetchModelIds(target.endpoint, target.apiKey);
    } on TranslateException catch (e) {
      throw AiException(e.message);
    }
  }

  String _requireText(String text, AiAction action) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw AiException('Nothing to send to the AI service for '
          '${aiActionName(action)}: the input is empty');
    }
    return truncateChars(trimmed, maxComposeChars);
  }

  Future<AiResult> summarizeMessage(String messageId, String targetLang) async {
    final provider = await _requireAiProvider();
    final message = store.getMessage(messageId);
    if (message == null) {
      throw AiException('Message $messageId was not found');
    }
    var content = message.bodyText.trim();
    if (content.isEmpty) {
      content = stripHtmlForSnippet(message.bodyHtmlRaw).trim();
    }
    if (content.isEmpty) {
      throw AiException('This message has no text content to summarise');
    }
    content = truncateChars(content, maxSummaryChars);
    await _checkProxy();
    final summary = await aiService.summarize(provider, content, targetLang);
    return AiResult(text: summary, engine: 'ai');
  }

  Future<AiResult> polish(String text, AiTone tone) async {
    final provider = await _requireAiProvider();
    final bounded = _requireText(text, AiAction.polish);
    await _checkProxy();
    return AiResult(
        text: await aiService.polish(provider, bounded, tone), engine: 'ai');
  }

  Future<AiResult> proofread(String text) async {
    final provider = await _requireAiProvider();
    final bounded = _requireText(text, AiAction.proofread);
    await _checkProxy();
    return AiResult(
        text: await aiService.proofread(provider, bounded), engine: 'ai');
  }

  /// ai_translate: AI first; the translate engine answers only
  /// when AI is unset or switched off. A failing AI call is
  /// reported, never silently downgraded.
  Future<AiResult> translateCompose(
      String text, String fromLang, String toLang) async {
    final bounded = _requireText(text, AiAction.translate);
    await _checkProxy();
    final provider = await _loadEnabledAiProvider();
    if (provider != null) {
      final translated =
          await aiService.translate(provider, bounded, fromLang, toLang);
      return AiResult(text: translated, engine: 'ai');
    }
    final stored = store.getTranslateConfig();
    if (stored == null || !stored.isEnabled) {
      throw AiException('No AI service is configured and no '
          'translation engine is enabled. Set either up in Settings.');
    }
    final decrypted = await decryptTranslateConfig(stored.config);
    final config = await _parseTranslateConfig(decrypted);
    validateTranslateProviderConfig(config);
    final result =
        await translateService.translate(config, bounded, fromLang, toLang);
    return AiResult(text: result.translated, engine: 'translate');
  }

  Future<AiResult> helpWrite(
    String intent,
    AiTone tone,
    AiLength length,
    String targetLang,
    String? context,
  ) async {
    final provider = await _requireAiProvider();
    final bounded = _requireText(intent, AiAction.helpWrite);
    final trimmedContext = context?.trim();
    final boundedContext = trimmedContext == null || trimmedContext.isEmpty
        ? null
        : truncateChars(trimmedContext, maxComposeChars);
    await _checkProxy();
    final draft = await aiService.helpWrite(
        provider, bounded, tone, length, targetLang, boundedContext);
    return AiResult(text: draft, engine: 'ai');
  }

  // --- Session face (session/intelligence.rs) --------------------------

  Future<({AiConfigRecord? ai, TranslateConfigRecord? translate})>
      settings() async {
    return (
      ai: await getAiConfigDecrypted(),
      translate: await getTranslateConfigDecrypted(),
    );
  }

  Future<void> saveSettings({
    required bool ai,
    required String provider,
    required String config,
    required bool enabled,
  }) async {
    if (utf8.encode(config).length > 65536 ||
        utf8.encode(provider).length > 128) {
      throw MailValidationError('Service configuration is too large');
    }
    if (ai) {
      await saveAiConfig(provider, config, enabled);
    } else {
      await saveTranslateConfig(provider, config, enabled);
    }
  }

  void deleteSettings({required bool ai}) {
    if (ai) {
      store.deleteAiConfig();
    } else {
      store.deleteTranslateConfig();
    }
  }

  Future<void> testSettings({required bool ai, required String config}) async {
    if (utf8.encode(config).length > 65536) {
      throw MailValidationError('Service configuration is too large');
    }
    if (ai) {
      await testAiConnection(config);
    } else {
      await testTranslateConnection(config);
    }
  }

  Future<List<String>> models(
      {required bool ai, required String config}) async {
    if (utf8.encode(config).length > 65536) {
      throw MailValidationError('Service configuration is too large');
    }
    return ai ? listAiModels(config) : listTranslateModels(config);
  }

  Future<AssistantResult> readerIntelligence(
    MessageWriteScope scope, {
    required bool summarize,
    required String targetLang,
  }) async {
    final (message, _, _) = resolveMessageWriteScope(store, scope);
    validateLanguage(targetLang);
    if (summarize) {
      final result = await summarizeMessage(message.id, targetLang);
      return AssistantResult(text: result.text, engine: result.engine);
    }
    final raw = message.bodyText.trim().isEmpty
        ? stripHtmlForSnippet(message.bodyHtmlRaw)
        : message.bodyText;
    final text = String.fromCharCodes(raw.runes.take(20000));
    final result = await translateText(text, 'auto', targetLang);
    return AssistantResult(
      text: result.translated,
      engine: 'translate',
      segments: result.segments,
    );
  }

  Future<AssistantResult> assistCompose(
    String accountId,
    AssistantAction action,
    String text,
    String fromLang,
    String toLang,
    AiTone tone,
    AiLength length,
    String? context,
  ) async {
    if (store.getFullAccount(accountId) == null ||
        text.runes.length > 20000 ||
        (context != null && context.runes.length > 20000)) {
      throw MailValidationError(
          'The account or assistant input is unavailable');
    }
    validateLanguage(fromLang);
    validateLanguage(toLang);
    final AiResult result;
    switch (action) {
      case AssistantAction.polish:
        result = await polish(text, tone);
      case AssistantAction.proofread:
        result = await proofread(text);
      case AssistantAction.translate:
        result = await translateCompose(text, fromLang, toLang);
      case AssistantAction.helpWrite:
        result = await helpWrite(text, tone, length, toLang, context);
    }
    return AssistantResult(text: result.text, engine: result.engine);
  }
}
