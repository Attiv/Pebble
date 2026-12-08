import 'package:shared_preferences/shared_preferences.dart';

/// 阅读时「AI 摘要」与「翻译」各自的目标语言（2026-12-08）。
///
/// 语言在「设置 › AI 助手设置 / 翻译服务设置」里选，这里只负责存取；
/// 阅读面板点摘要／翻译时直接按设置执行，不再临时选语言。
///
/// 键是全局的（不按资料库区分）：摘要语言是阅读习惯，不是账号配置。
const readerSummaryLanguageKey = 'pebble-reader-summary-language';
const readerTranslateLanguageKey = 'pebble-reader-translate-language';

/// 摘要可选的「原文」：让模型用邮件本身的语言写摘要。
const readerOriginalLanguageCode = 'auto';

/// (代码, 中文名, 英文名)
const readerLanguageOptions = <(String, String, String)>[
  ('zh', '中文', 'Chinese'),
  ('en', 'English', 'English'),
  ('ja', '日本語', 'Japanese'),
  ('ko', '한국어', 'Korean'),
];

/// 摘要能选的：比翻译多一个「原文」。
const readerSummaryLanguageOptions = <(String, String, String)>[
  (readerOriginalLanguageCode, '原文', 'Original'),
  ...readerLanguageOptions,
];

String readerLanguageName(String code, {required bool chinese}) {
  if (code == readerOriginalLanguageCode) return chinese ? '原文' : 'Original';
  for (final option in readerLanguageOptions) {
    if (option.$1 == code) return chinese ? option.$2 : option.$3;
  }
  return code;
}

class ReaderLanguagePreferences {
  ReaderLanguagePreferences({SharedPreferencesAsync? storage})
    : _storage = storage ?? SharedPreferencesAsync();

  final SharedPreferencesAsync _storage;

  String _key({required bool summarize}) =>
      summarize ? readerSummaryLanguageKey : readerTranslateLanguageKey;

  /// 读取设置里的语言；没有存过或读取失败都返回 null，由调用方回退到默认。
  Future<String?> load({required bool summarize}) async {
    try {
      final stored = await _storage.getString(_key(summarize: summarize));
      final trimmed = stored?.trim();
      return trimmed == null || trimmed.isEmpty ? null : trimmed;
    } catch (_) {
      return null;
    }
  }

  /// 记住选择；写失败不算错误，下次仍用默认值。
  Future<void> save({required bool summarize, required String code}) async {
    try {
      await _storage.setString(_key(summarize: summarize), code);
    } catch (_) {
      // 偏好写不进去不影响本次生成。
    }
  }
}
