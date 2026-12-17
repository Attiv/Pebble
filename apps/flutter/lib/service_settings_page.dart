import 'dart:async';
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_secondary.dart';
import 'deep_settings_layout.dart';
import 'mail_actions.dart';
import 'pebble_form.dart';
import 'pebble_tokens.dart';
import 'profile_editing_consent.dart';
import 'reader_language_preferences.dart';
import 'rust_api.dart';

/// AI 助手 / 翻译服务的设置页。
///
/// 2026-12-08 重做：此前是「导航栏文字『保存』+ 页面最底部一行状态文字」，
/// 点保存后既看不到进行中、也看不到结果（状态在长表单最底下，多半在视口外），
/// 看起来就是「保存没反应」。现在：
/// - 保存按钮与结果提示都放在**常驻底栏**，任何滚动位置都能看到；
/// - 表单改用 `PebbleForm*` 套件，与其它设置页同一套卡片、输入框、按钮；
/// - 服务类型、语言、模型都改成可点选的胶囊，不再弹 ActionSheet。
class ServiceSettingsPage extends StatefulWidget {
  const ServiceSettingsPage({
    super.key,
    required this.actions,
    required this.ai,
  });
  final ProfileMailActions actions;
  final bool ai;
  @override
  State<ServiceSettingsPage> createState() => _ServiceSettingsPageState();
}

/// 一条结果提示：成功用绿色，失败用红色。
class _Notice {
  const _Notice(this.text, {this.error = false});
  final String text;
  final bool error;
}

class _ServiceSettingsPageState extends State<ServiceSettingsPage> {
  final _endpoint = TextEditingController();
  final _key = TextEditingController();
  final _model = TextEditingController();
  final _prompt = TextEditingController(text: 'prompt');
  final _resultPath = TextEditingController(text: 'data');
  final _sourceParam = TextEditingController(text: 'source_lang');
  final _targetParam = TextEditingController(text: 'target_lang');
  final _textParam = TextEditingController(text: 'text');
  final _languages = ReaderLanguagePreferences();
  late String _provider = widget.ai ? 'openai_compatible' : 'deepl';
  var _mode = 'completions';
  var _free = true;
  var _enabled = false;
  var _busy = true;
  var _saving = false;
  var _authorized = false;
  var _invalid = false;
  var _allowPop = false;
  var _justSaved = false;
  String? _directory;
  String? _saved;
  String? _language;
  _Notice? _notice;
  List<String> _models = [];
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current =>
      mounted &&
      !_invalid &&
      !_allowPop &&
      (!_authorized || widget.actions.authorized);
  bool get _ready => _current && _authorized && !_busy;
  bool get _isLlm => _provider == 'openai_compatible' || _provider == 'llm';
  bool get _canListModels => _isLlm;
  bool get _loaded => _saved != null && !_invalid;
  List<TextEditingController> get _controllers => [
    _endpoint,
    _key,
    _model,
    _prompt,
    _resultPath,
    _sourceParam,
    _targetParam,
    _textParam,
  ];

  List<String> get _providers => widget.ai
      ? ['openai_compatible', 'generic']
      : ['deepl', 'deeplx', 'generic_api', 'llm'];

  String _providerLabel(String provider) => switch (provider) {
    'openai_compatible' => _zh ? 'OpenAI 兼容' : 'OpenAI compatible',
    'generic' => _zh ? '通用接口' : 'Generic',
    'deepl' => 'DeepL',
    'deeplx' => 'DeepL X',
    'generic_api' => _zh ? '通用 API' : 'Generic API',
    'llm' => 'LLM',
    _ => provider,
  };

  /// 摘要／翻译的语言；摘要多一个「原文」。
  List<(String, String, String)> get _languageOptions =>
      widget.ai ? readerSummaryLanguageOptions : readerLanguageOptions;

  Map<String, Object?> get _config => switch (_provider) {
    'openai_compatible' || 'llm' => {
      'type': _provider,
      'endpoint': _endpoint.text.trim(),
      'api_key': _key.text,
      'model': _model.text.trim(),
      'mode': _mode,
    },
    'generic' => {
      'type': _provider,
      'endpoint': _endpoint.text.trim(),
      'api_key': _key.text.isEmpty ? null : _key.text,
      'model': _model.text.trim().isEmpty ? null : _model.text.trim(),
      'prompt_param': _prompt.text.trim(),
      'result_path': _resultPath.text.trim(),
    },
    'deepl' => {'type': _provider, 'api_key': _key.text, 'use_free_api': _free},
    'deeplx' => {'type': _provider, 'endpoint': _endpoint.text.trim()},
    _ => {
      'type': _provider,
      'endpoint': _endpoint.text.trim(),
      'api_key': _key.text.isEmpty ? null : _key.text,
      'source_lang_param': _sourceParam.text.trim(),
      'target_lang_param': _targetParam.text.trim(),
      'text_param': _textParam.text.trim(),
      'result_path': _resultPath.text.trim(),
    },
  };
  String get _state => jsonEncode([_enabled, _config]);
  bool get _dirty => _saved != null && _state != _saved;

  @override
  void initState() {
    super.initState();
    widget.actions.addListener(_invalidate);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_loadLanguage());
      unawaited(_load());
    });
  }

  void _invalidate() {
    if (!mounted || _invalid || !_authorized || widget.actions.authorized) {
      return;
    }
    setState(() {
      _invalid = true;
      for (final controller in _controllers) {
        controller.clear();
      }
      _saved = null;
      _models = [];
      _notice = null;
    });
  }

  @override
  void dispose() {
    widget.actions.removeListener(_invalidate);
    for (final controller in _controllers) {
      controller.dispose();
    }
    _saved = null;
    super.dispose();
  }

  /// 把底层抛出的异常变成一句能看的说明（去掉 `Bad state:` 前缀）。
  String _describe(Object error) {
    var text = error.toString();
    for (final prefix in ['Bad state: ', 'Exception: ']) {
      if (text.startsWith(prefix)) text = text.substring(prefix.length);
    }
    return text.trim();
  }

  Future<void> _loadLanguage() async {
    final stored = await _languages.load(summarize: widget.ai);
    if (!mounted) return;
    final valid =
        stored != null && _languageOptions.any((option) => option.$1 == stored);
    setState(() => _language = valid ? stored : null);
  }

  /// 语言独立于加密的服务配置：选完立刻生效，不需要点「保存」。
  Future<void> _selectLanguage(String code) async {
    if (_invalid || code == _language) return;
    setState(() {
      _language = code;
      _notice = _Notice(_zh ? '语言已保存。' : 'Language saved.');
    });
    await _languages.save(summarize: widget.ai, code: code);
  }

  Future<void> _load() async {
    if (!_current) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final directory = await widget.actions.loadDirectory();
      if (!mounted ||
          !_current ||
          _directory != null && _directory != directory) {
        return;
      }
      _directory = directory;
      if (!await allowProfileChanges(
        context: context,
        actions: widget.actions,
        directory: directory,
        isCurrent: () => _current,
      )) {
        return;
      }
      _authorized = true;
      final settings = await widget.actions.intelligenceSettings(
        directory: directory,
        isCurrent: () => _current,
      );
      if (!_current) return;
      final saved = widget.ai ? settings.ai : settings.translate;
      if (saved != null) {
        final parsed = jsonDecode(saved.config) as Map<String, dynamic>;
        final provider = parsed['type'] as String;
        if (!_providers.contains(provider)) {
          throw const FormatException();
        }
        _provider = provider;
        _endpoint.text = parsed['endpoint'] as String? ?? '';
        _key.text = parsed['api_key'] as String? ?? '';
        _model.text = parsed['model'] as String? ?? '';
        _mode = parsed['mode'] as String? ?? 'completions';
        _free = parsed['use_free_api'] as bool? ?? true;
        _prompt.text = parsed['prompt_param'] as String? ?? 'prompt';
        _resultPath.text = parsed['result_path'] as String? ?? 'data';
        _sourceParam.text =
            parsed['source_lang_param'] as String? ?? 'source_lang';
        _targetParam.text =
            parsed['target_lang_param'] as String? ?? 'target_lang';
        _textParam.text = parsed['text_param'] as String? ?? 'text';
        _enabled = saved.enabled;
      }
      setState(() {
        _saved = _state;
        _justSaved = false;
      });
    } catch (error) {
      if (_current) {
        setState(
          () => _notice = _Notice(
            _zh
                ? '无法读取服务设置，原设置已保留。${_describe(error)}'
                : 'Service settings could not be loaded. Existing settings are retained. ${_describe(error)}',
            error: true,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, String content) async =>
      await showCupertinoDialog<bool>(
            context: context,
            builder: (dialog) => CupertinoAlertDialog(
              title: Text(title),
              content: Text(content),
              actions: [
                CupertinoDialogAction(
                  onPressed: () => Navigator.pop(dialog, false),
                  child: Text(_zh ? '取消' : 'Cancel'),
                ),
                CupertinoDialogAction(
                  onPressed: () => Navigator.pop(dialog, true),
                  child: Text(_zh ? '继续' : 'Continue'),
                ),
              ],
            ),
          ) ==
          true &&
      _current;

  Future<void> _save() async {
    if (!_ready || _saving) return;
    final directory = _directory;
    if (directory == null) {
      setState(
        () => _notice = _Notice(
          _zh ? '资料库目录未知，请重新读取后再保存。' : 'The profile directory is unknown. Reload, then save.',
          error: true,
        ),
      );
      return;
    }
    FocusScope.of(context).unfocus();
    final config = ServiceConfiguration(
      provider: _provider,
      config: jsonEncode(_config),
      enabled: _enabled,
    );
    setState(() {
      _saving = true;
      _busy = true;
      _notice = null;
      _justSaved = false;
    });
    try {
      await widget.actions.saveIntelligenceSettings(
        directory: directory,
        ai: widget.ai,
        config: config,
        isCurrent: () => _current,
      );
      if (!mounted) return;
      if (_current) {
        setState(() {
          _saved = _state;
          _justSaved = true;
          _notice = _Notice(
            _zh ? '设置已加密保存。' : 'Settings saved with encryption.',
          );
        });
      } else {
        setState(
          () => _notice = _Notice(
            _zh ? '保存未完成：编辑权限已失效。' : 'Not saved: editing access ended.',
            error: true,
          ),
        );
      }
    } catch (error) {
      if (!mounted) return;
      setState(
        () => _notice = _Notice(
          _zh
              ? '保存失败：${_describe(error)}'
              : 'Could not save: ${_describe(error)}',
          error: true,
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
          _busy = false;
        });
      }
    }
  }

  Future<void> _network({bool models = false}) async {
    if (!_ready) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final allowed = await _confirm(
        _zh ? '连接所填服务？' : 'Connect to this service?',
        '${_provider == 'deepl' ? 'DeepL API' : _endpoint.text.trim()}\n${_zh ? '会发送所填 API 密钥；检查只发送测试文本，获取模型只请求模型列表，不发送邮件。' : 'Uses the entered API key. Checks send only test text; model discovery requests the model list. Neither sends mail content.'}',
      );
      if (!allowed) return;
      final config = jsonEncode(_config);
      if (models) {
        final values = await widget.actions.intelligenceModels(
          directory: _directory!,
          ai: widget.ai,
          config: config,
          isCurrent: () => _current,
        );
        if (_current) setState(() => _models = List.unmodifiable(values));
      } else {
        await widget.actions.testIntelligenceSettings(
          directory: _directory!,
          ai: widget.ai,
          config: config,
          isCurrent: () => _current,
        );
      }
      if (_current) {
        setState(
          () => _notice = _Notice(
            models
                ? (_zh ? '已获取 ${_models.length} 个模型，点下面的名字选用。' : 'Loaded ${_models.length} models. Pick one below.')
                : (_zh ? '连接成功。输入尚未自动保存，记得点「保存设置」。' : 'Connection succeeded. Your input is not saved yet — press Save settings.'),
          ),
        );
      }
    } catch (error) {
      if (_current) {
        setState(
          () => _notice = _Notice(
            _zh
                ? '请求失败：${_describe(error)}'
                : 'The request failed: ${_describe(error)}',
            error: true,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    if (!_ready) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      if (!await _confirm(
        _zh ? '删除此服务配置？' : 'Delete this service configuration?',
        _zh ? '仅删除当前 AI 或翻译服务，另一项服务和邮件会保留。' : 'Deletes only this AI or translation service. The other service and mail are retained.',
      )) {
        return;
      }
      await widget.actions.deleteIntelligenceSettings(
        directory: _directory!,
        ai: widget.ai,
        isCurrent: () => _current,
      );
      if (_current) {
        setState(() {
          for (final controller in _controllers) {
            controller.clear();
          }
          _enabled = false;
          _models = [];
          _saved = _state;
          _justSaved = false;
          _notice = _Notice(_zh ? '配置已删除。' : 'Configuration deleted.');
        });
      }
    } catch (error) {
      if (_current) {
        setState(
          () => _notice = _Notice(
            _zh
                ? '无法删除配置：${_describe(error)}'
                : 'The configuration could not be deleted: ${_describe(error)}',
            error: true,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _close() async {
    if (_busy || _allowPop) return;
    if (_dirty && !_invalid) {
      setState(() => _busy = true);
      final discard = await _confirm(
        _zh ? '放弃未保存的服务设置？' : 'Discard unsaved service settings?',
        _zh ? '已保存的配置不受影响。' : 'Saved settings are unchanged.',
      );
      if (!mounted) return;
      setState(() => _busy = false);
      if (!discard) return;
    }
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.pop(context);
    });
  }

  void _selectProvider(String provider) {
    if (!_ready || provider == _provider) return;
    setState(() {
      _provider = provider;
      _key.clear();
      _models = [];
      _notice = null;
      _justSaved = false;
    });
  }

  void _touch() => setState(() {
    _notice = null;
    _justSaved = false;
  });

  // ---------------------------------------------------------------------
  // 片段
  // ---------------------------------------------------------------------

  Widget _banner(_Notice notice) {
    final tone = notice.error ? PebbleColors.danger : PebbleColors.success;
    final ink = PebbleColors.text.resolveFrom(context);
    return Semantics(
      liveRegion: true,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: tone.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(PebbleRadius.control),
          border: Border.all(color: tone.withValues(alpha: 0.28)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              notice.error
                  ? CupertinoIcons.exclamationmark_triangle_fill
                  : CupertinoIcons.checkmark_circle_fill,
              size: 15,
              color: tone,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                notice.text,
                style: TextStyle(fontSize: 13, height: 1.4, color: ink),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _chip({
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback? onPressed,
  }) {
    final accent = PebbleColors.accent.resolveFrom(context);
    final ink = PebbleColors.text.resolveFrom(context);
    return CupertinoButton(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      minimumSize: const Size(0, 34),
      borderRadius: BorderRadius.circular(PebbleRadius.pill),
      color: selected
          ? accent.withValues(alpha: 0.14)
          : PebbleColors.sunken.resolveFrom(context),
      onPressed: onPressed,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (selected) ...[
            Icon(CupertinoIcons.checkmark, size: 12, color: accent),
            const SizedBox(width: 5),
          ],
          Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? accent : ink,
            ),
          ),
        ],
      ),
    );
  }

  /// 卡片里的一行：标签 +（可选说明）+ 一组可点选的胶囊。
  Widget _chipField({
    required String label,
    String? hint,
    required List<Widget> chips,
  }) {
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final tertiary = PebbleColors.textTertiary.resolveFrom(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: secondary,
            ),
          ),
          if (hint != null) ...[
            const SizedBox(height: 2),
            Text(hint, style: TextStyle(fontSize: 12, color: tertiary)),
          ],
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: chips),
        ],
      ),
    );
  }

  Widget _segmentedField({
    required String label,
    required String value,
    required Map<String, String> options,
    required ValueChanged<String>? onChanged,
  }) {
    final ink = PebbleColors.text.resolveFrom(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: Row(
        children: [
          Expanded(
            child: Text(label, style: TextStyle(fontSize: 15, color: ink)),
          ),
          const SizedBox(width: 12),
          CupertinoSlidingSegmentedControl<String>(
            groupValue: value,
            children: {
              for (final entry in options.entries) entry.key: Text(entry.value),
            },
            disabledChildren: onChanged == null
                ? options.keys.toSet()
                : const {},
            onValueChanged: (next) {
              if (onChanged != null && next != null) onChanged(next);
            },
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------
  // 内容
  // ---------------------------------------------------------------------

  Widget _content() {
    if (_invalid) {
      return PebbleFormBody(
        children: [
          _banner(
            _Notice(
              _zh
                  ? '编辑权限已失效，敏感输入已清空。请关闭后重新打开。'
                  : 'Editing access ended. Sensitive input was cleared. Close and reopen this page.',
              error: true,
            ),
          ),
        ],
      );
    }
    if (!_loaded && _busy) {
      return const Center(child: CupertinoActivityIndicator());
    }
    return PebbleFormBody(
      children: [
              ToolTitle(widget.ai?(_zh?'写作助手':'Writing assistant'):(_zh?'邮件翻译':'Mail translation'), widget.ai?(_zh?'选择提供商，连接用于摘要的模型。':'Connect the provider and model used for summaries.'):(_zh?'配置提供商与语言；保存后才影响邮件阅读器。':'Choose a provider and language. Save to apply to the reader.'),icon:CupertinoIcons.slider_horizontal_3),
        if (!_loaded) ...[
          _banner(
            _Notice(
              _zh
                  ? '服务设置没能读取，已保存的配置保持不变。'
                  : 'Service settings could not be read. Saved settings are unchanged.',
              error: true,
            ),
          ),
          PebbleFormButton(
            label: _zh ? '重试读取' : 'Retry loading',
            buttonKey: const ValueKey('service-retry'),
            primary: true,
            onPressed: _busy ? null : _load,
          ),
          const SizedBox(height: 20),
        ],
        if (_loaded) ...[
          PebbleFormGroup(
            title: _zh ? '服务' : 'Service',
            children: [
              PebbleFormSwitchRow(
                label: _zh ? '启用此服务' : 'Enable this service',
                subtitle: widget.ai
                    ? (_zh ? '关闭后摘要不再可用。' : 'Summaries are unavailable while off.')
                    : (_zh ? '关闭后翻译不再可用。' : 'Translation is unavailable while off.'),
                value: _enabled,
                onChanged: _ready
                    ? (value) => setState(() {
                        _enabled = value;
                        _touch();
                      })
                    : null,
              ),
            ],
          ),
          PebbleFormGroup(title:_zh?'连接提供商':'Provider connection',children:[
              _chipField(
                label: _zh ? '服务类型' : 'Provider',
                hint: _zh
                    ? '更换类型会清空已填的密钥，需要重新输入。'
                    : 'Changing the provider clears the key for re-entry.',
                chips: [
                  for (final provider in _providers)
                    _chip(
                      key: ValueKey('service-provider-$provider'),
                      label: _providerLabel(provider),
                      selected: _provider == provider,
                      onPressed: _ready
                          ? () => _selectProvider(provider)
                          : null,
                    ),
                ],
              ),
              if (_provider != 'deepl')
                PebbleFormField(
                  label: _zh
                      ? '服务地址（远程需 HTTPS）'
                      : 'Endpoint (HTTPS for remote services)',
                  controller: _endpoint,
                  placeholder: 'https://',
                  enabled: _ready,
                  onChanged: (_) => _touch(),
                ),
              if (_provider != 'deeplx')
                PebbleFormField(
                  label: _zh ? 'API 密钥' : 'API key',
                  controller: _key,
                  secret: true,
                  enabled: _ready,
                  onChanged: (_) => _touch(),
                ),
              if (_isLlm || _provider == 'generic')
                PebbleFormField(
                  label: _zh ? '模型' : 'Model',
                  controller: _model,
                  enabled: _ready,
                  onChanged: (_) => _touch(),
                ),
              if (_isLlm)
                _segmentedField(
                  label: _zh ? '接口' : 'API',
                  value: _mode,
                  options: const {
                    'completions': 'Completions',
                    'responses': 'Responses',
                  },
                  onChanged: _ready
                      ? (value) => setState(() {
                          _mode = value;
                          _touch();
                        })
                      : null,
                ),
              if (_provider == 'deepl')
                PebbleFormSwitchRow(
                  label: _zh ? 'DeepL 免费 API' : 'DeepL free API',
                  value: _free,
                  onChanged: _ready
                      ? (value) => setState(() {
                          _free = value;
                          _touch();
                        })
                      : null,
                ),
              if (_provider == 'generic')
                PebbleFormField(
                  label: _zh ? '提示词字段名' : 'Prompt field name',
                  controller: _prompt,
                  enabled: _ready,
                  onChanged: (_) => _touch(),
                ),
              if (_provider == 'generic_api') ...[
                PebbleFormField(
                  label: _zh ? '源语言字段名' : 'Source language field',
                  controller: _sourceParam,
                  enabled: _ready,
                  onChanged: (_) => _touch(),
                ),
                PebbleFormField(
                  label: _zh ? '目标语言字段名' : 'Target language field',
                  controller: _targetParam,
                  enabled: _ready,
                  onChanged: (_) => _touch(),
                ),
                PebbleFormField(
                  label: _zh ? '文本字段名' : 'Text field',
                  controller: _textParam,
                  enabled: _ready,
                  onChanged: (_) => _touch(),
                ),
              ],
              if (_provider == 'generic' || _provider == 'generic_api')
                PebbleFormField(
                  label: _zh ? '结果 JSON 路径' : 'Result JSON path',
                  controller: _resultPath,
                  enabled: _ready,
                  onChanged: (_) => _touch(),
                ),
            ],
          ),
          PebbleFormNote(
            _zh
                ? '密钥只保存在加密资料库中。更改服务地址或类型会清空密钥，需重新输入。'
                : 'Keys are stored only in the encrypted profile. Changing the endpoint or provider clears the key for re-entry.',
          ),
          const SizedBox(height: 4),
          PebbleFormGroup(
            title: _zh ? '连接检查' : 'Connection check',
            footnote: _zh
                ? '检查只发送测试文本；获取模型只请求模型列表，都不会发送邮件内容。两项都不保存输入。'
                : 'Checks send only test text; model discovery requests the model list. Neither sends mail content, and neither saves your input.',
            children: [
              PebbleFormActionRow(
                label: _zh ? '测试当前输入' : 'Test current input',
                actionKey: const ValueKey('service-test'),
                icon: CupertinoIcons.bolt,
                onPressed: _ready ? () => _network() : null,
              ),
              if (_canListModels)
                PebbleFormActionRow(
                  label: _zh ? '获取模型列表' : 'Load available models',
                  actionKey: const ValueKey('service-models'),
                  icon: CupertinoIcons.arrow_down_circle,
                  onPressed: _ready ? () => _network(models: true) : null,
                ),
            ],
          ),
          if (_models.isNotEmpty)
            PebbleFormGroup(
              title: _zh ? '可用模型' : 'Available models',
              children: [
                _chipField(
                  label: _zh ? '点选即填入「模型」' : 'Tap to fill the model field',
                  chips: [
                    for (final model in _models.take(500))
                      _chip(
                        key: ValueKey('service-model-$model'),
                        label: model,
                        selected: _model.text.trim() == model,
                        onPressed: _ready
                            ? () => setState(() {
                                _model.text = model;
                                _touch();
                              })
                            : null,
                      ),
                  ],
                ),
              ],
            ),
        ],
        PebbleFormGroup(
          title: _zh ? '语言' : 'Language',
          footnote: widget.ai
              ? (_zh
                    ? '阅读时点「AI 摘要」会按这里的语言生成；选「原文」则用邮件本身的语言。选完立即生效。'
                    : 'The reader writes summaries in this language; "Original" keeps the language of the mail. Takes effect at once.')
              : (_zh
                    ? '阅读时点「翻译」会把整封邮件或所选文字译成这里的语言。选完立即生效。'
                    : 'The reader translates the whole message or the selection into this language. Takes effect at once.'),
          children: [
            _chipField(
              label: widget.ai
                  ? (_zh ? '摘要语言' : 'Summary language')
                  : (_zh ? '翻译目标语言' : 'Translation target language'),
              hint: _language == null
                  ? (_zh
                        ? '当前：自动（与界面语言相反）'
                        : 'Now: automatic (opposite of the interface language)')
                  : null,
              chips: [
                for (final option in _languageOptions)
                  _chip(
                    key: ValueKey('service-language-${option.$1}'),
                    label: _zh ? option.$2 : option.$3,
                    selected: _language == option.$1,
                    onPressed: _invalid
                        ? null
                        : () => unawaited(_selectLanguage(option.$1)),
                  ),
              ],
            ),
          ],
        ),
        if (_loaded)
          PebbleFormGroup(
            title: _zh ? '危险操作' : 'Danger zone',
            children: [
              PebbleFormActionRow(
                label: _zh ? '删除此服务配置' : 'Delete this service configuration',
                actionKey: const ValueKey('service-delete'),
                icon: CupertinoIcons.trash,
                destructive: true,
                onPressed: _ready ? _delete : null,
              ),
            ],
          ),
      ],
    );
  }

  /// 常驻底栏：结果提示 + 保存按钮。滚动到哪儿都看得见。
  Widget _actionBar() {
    final hair = PebbleColors.border.resolveFrom(context);
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final accent = PebbleColors.accent.resolveFrom(context);
    final notice = _notice;
    final canSave = _ready && !_saving;
    final saved = _justSaved && !_dirty;
    String? blocked;
    if (_invalid) {
      blocked = _zh ? '编辑权限已失效。' : 'Editing access ended.';
    } else if (!_loaded) {
      blocked = _zh ? '先读取设置才能保存。' : 'Load the settings first.';
    } else if (_busy && !_saving) {
      blocked = _zh ? '正在处理，请稍候…' : 'Working…';
    }
    return Container(
      decoration: BoxDecoration(
        color: PebbleColors.card.resolveFrom(context),
        border: Border(top: BorderSide(color: hair, width: 0.5)),
      ),
      child: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (notice != null) _banner(notice),
                  if (blocked != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        blocked,
                        style: TextStyle(fontSize: 12, color: secondary),
                      ),
                    ),
                  SizedBox(
                    height: 46,
                    child: CupertinoButton(
                      key: const ValueKey('service-save'),
                      padding: EdgeInsets.zero,
                      borderRadius: BorderRadius.circular(PebbleRadius.control),
                      color: accent,
                      onPressed: canSave ? _save : null,
                      child: _saving
                          ? const CupertinoActivityIndicator(
                              color: CupertinoColors.white,
                            )
                          : Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  saved
                                      ? CupertinoIcons.checkmark_circle_fill
                                      : CupertinoIcons.square_arrow_down,
                                  size: 16,
                                  color: CupertinoColors.white,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  saved
                                      ? (_zh ? '已保存' : 'Saved')
                                      : (_zh ? '保存设置' : 'Save settings'),
                                  style: const TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                    color: CupertinoColors.white,
                                  ),
                                ),
                                if (_dirty && !saved) ...[
                                  const SizedBox(width: 8),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: CupertinoColors.white
                                          .withValues(alpha: 0.22),
                                      borderRadius: BorderRadius.circular(
                                        PebbleRadius.pill,
                                      ),
                                    ),
                                    child: Text(
                                      _zh ? '未保存' : 'Unsaved',
                                      style: const TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: CupertinoColors.white,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _allowPop,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) unawaited(_close());
    },
    child: PebbleWorkspacePage(
      area: PebbleArea.device,
      navigationBar: CupertinoNavigationBar(
        automaticallyImplyLeading: false,
        leading: CupertinoButton(
          padding: EdgeInsets.zero,
          minimumSize: const Size(0, 0),
          onPressed: _busy ? null : _close,
          child: Text(_zh ? '关闭' : 'Close'),
        ),
        middle: Text(
          widget.ai
              ? (_zh ? 'AI 助手设置' : 'AI assistant settings')
              : (_zh ? '翻译服务设置' : 'Translation settings'),
        ),
      ),
      child: Column(
        children: [
          Expanded(child: _content()),
          _actionBar(),
        ],
      ),
    ),
  );
}
