import 'dart:async';
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';

import 'mail_actions.dart';
import 'profile_editing_consent.dart';
import 'rust_api.dart';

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

class _ServiceSettingsPageState extends State<ServiceSettingsPage> {
  final _endpoint = TextEditingController();
  final _key = TextEditingController();
  final _model = TextEditingController();
  final _prompt = TextEditingController(text: 'prompt');
  final _resultPath = TextEditingController(text: 'data');
  final _sourceParam = TextEditingController(text: 'source_lang');
  final _targetParam = TextEditingController(text: 'target_lang');
  final _textParam = TextEditingController(text: 'text');
  late String _provider = widget.ai ? 'openai_compatible' : 'deepl';
  var _mode = 'completions';
  var _free = true;
  var _enabled = false;
  var _busy = true;
  var _authorized = false;
  var _invalid = false;
  var _allowPop = false;
  String? _directory;
  String? _saved;
  String? _status;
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
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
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
      _status = null;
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

  Future<void> _load() async {
    if (!_current) return;
    setState(() {
      _busy = true;
      _status = null;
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
        if (!(widget.ai
                ? ['openai_compatible', 'generic']
                : ['deepl', 'deeplx', 'generic_api', 'llm'])
            .contains(provider)) {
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
      setState(() => _saved = _state);
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh ? '无法读取服务设置，原设置已保留，请重试。' : 'Service settings could not be loaded. Existing settings are retained. Retry.',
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
    if (!_ready) return;
    final config = ServiceConfiguration(
      provider: _provider,
      config: jsonEncode(_config),
      enabled: _enabled,
    );
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      await widget.actions.saveIntelligenceSettings(
        directory: _directory!,
        ai: widget.ai,
        config: config,
        isCurrent: () => _current,
      );
      if (_current) {
        setState(() {
          _saved = _state;
          _status = _zh ? '设置已加密保存。' : 'Settings saved with encryption.';
        });
      }
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh ? '无法保存，请检查字段和 HTTPS 地址。输入已保留。' : 'Settings could not be saved. Check fields and HTTPS endpoint. Your input is retained.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _network({bool models = false}) async {
    if (!_ready) return;
    setState(() {
      _busy = true;
      _status = null;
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
          () => _status = _zh ? '服务请求已完成；输入尚未自动保存。' : 'Service request completed. Your input has not been saved automatically.',
        );
      }
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh ? '请求失败，请检查服务、代理和密钥；此服务也可能不提供模型列表。输入已保留。' : 'The request failed. Check the service, proxy and key; this provider may not publish a model list. Your input is retained.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    if (!_ready) return;
    setState(() => _busy = true);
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
          _status = _zh ? '配置已删除。' : 'Configuration deleted.';
        });
      }
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh
              ? '无法删除配置，请重试。'
              : 'The configuration could not be deleted. Retry.',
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

  Future<void> _chooseProvider() async {
    if (!_ready) return;
    setState(() => _busy = true);
    final selected = await showCupertinoModalPopup<String>(
      context: context,
      builder: (sheet) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600),
          child: CupertinoActionSheet(
            title: Text(_zh ? '服务类型' : 'Provider'),
            actions: [
              for (final provider
                  in widget.ai
                      ? ['openai_compatible', 'generic']
                      : ['deepl', 'deeplx', 'generic_api', 'llm'])
                CupertinoActionSheetAction(
                  onPressed: () => Navigator.pop(sheet, provider),
                  child: Text(provider),
                ),
            ],
            cancelButton: CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(sheet),
              child: Text(_zh ? '取消' : 'Cancel'),
            ),
          ),
        ),
      ),
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (selected != null && _current && selected != _provider) {
        _provider = selected;
        _key.clear();
        _models = [];
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    Widget field(
      String name,
      TextEditingController controller, {
      bool secret = false,
      bool endpoint = false,
    }) => Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(name),
          const SizedBox(height: 8),
          CupertinoTextField(
            controller: controller,
            enabled: _ready && _saved != null,
            obscureText: secret,
            enableSuggestions: false,
            autocorrect: false,
            padding: const EdgeInsets.all(12),
            onChanged: (_) => setState(() {
              if (endpoint) {
                _key.clear();
                _models = [];
              }
              _status = null;
            }),
          ),
        ],
      ),
    );
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_close());
      },
      child: CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          automaticallyImplyLeading: false,
          leading: CupertinoButton(
            foregroundColor: CupertinoColors.label.resolveFrom(context),
            onPressed: _busy ? null : _close,
            padding: EdgeInsets.zero,
            child: Text(_zh ? '关闭' : 'Close'),
          ),
          middle: Text(
            widget.ai
                ? (_zh ? 'AI 助手设置' : 'AI assistant settings')
                : (_zh ? '翻译服务设置' : 'Translation settings'),
          ),
          trailing: CupertinoButton(
            foregroundColor: CupertinoTheme.of(context).primaryColor,
            onPressed: _ready && _saved != null ? _save : null,
            padding: EdgeInsets.zero,
            child: Text(
              _zh ? '保存' : 'Save',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
        ),
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  if (_invalid)
                    Text(
                      _zh ? '编辑权限已失效，敏感输入已清空。请关闭。' : 'Editing access ended. Sensitive input was cleared. Close this page.',
                    ),
                  if (_busy) const Center(child: CupertinoActivityIndicator()),
                  if (_saved == null && !_busy && !_invalid)
                    CupertinoButton(
                      onPressed: _load,
                      child: Text(_zh ? '重试读取' : 'Retry loading'),
                    ),
                  if (_saved != null && !_invalid) ...[
                    Text(
                      _zh ? '密钥仅保存在加密资料库中。每次发送文本前仍需确认。更改服务地址或类型会清空密钥，需重新输入。' : 'Keys are stored only in the encrypted profile. Text actions still require confirmation. Changing endpoint or provider clears the key for re-entry.',
                    ),
                    CupertinoButton(
                      onPressed: _ready ? _chooseProvider : null,
                      child: Text(_provider),
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: Text(_zh ? '启用此服务' : 'Enable this service'),
                        ),
                        CupertinoSwitch(
                          value: _enabled,
                          onChanged: _ready
                              ? (value) => setState(() => _enabled = value)
                              : null,
                        ),
                      ],
                    ),
                    if (_provider != 'deepl')
                      field(
                        _zh
                            ? '服务地址（远程需 HTTPS）'
                            : 'Endpoint (HTTPS for remote services)',
                        _endpoint,
                        endpoint: true,
                      ),
                    if (_provider != 'deeplx')
                      field(_zh ? 'API 密钥' : 'API key', _key, secret: true),
                    if (_isLlm || _provider == 'generic')
                      field(_zh ? '模型' : 'Model', _model),
                    if (_isLlm)
                      CupertinoSlidingSegmentedControl<String>(
                        groupValue: _mode,
                        children: const {
                          'completions': Text('Completions'),
                          'responses': Text('Responses'),
                        },
                        disabledChildren: _ready
                            ? const {}
                            : const {'completions', 'responses'},
                        onValueChanged: (value) {
                          if (_ready && value != null) {
                            setState(() => _mode = value);
                          }
                        },
                      ),
                    if (_provider == 'deepl')
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _zh ? 'DeepL 免费 API' : 'DeepL free API',
                            ),
                          ),
                          CupertinoSwitch(
                            value: _free,
                            onChanged: _ready
                                ? (value) => setState(() => _free = value)
                                : null,
                          ),
                        ],
                      ),
                    if (_provider == 'generic')
                      field(_zh ? '提示词字段名' : 'Prompt field name', _prompt),
                    if (_provider == 'generic_api') ...[
                      field(
                        _zh ? '源语言字段名' : 'Source language field',
                        _sourceParam,
                      ),
                      field(
                        _zh ? '目标语言字段名' : 'Target language field',
                        _targetParam,
                      ),
                      field(_zh ? '文本字段名' : 'Text field', _textParam),
                    ],
                    if (_provider == 'generic' || _provider == 'generic_api')
                      field(
                        _zh ? '结果 JSON 路径' : 'Result JSON path',
                        _resultPath,
                      ),
                    CupertinoButton(
                      onPressed: _ready ? () => _network() : null,
                      child: Text(
                        _zh
                            ? '测试当前输入（不保存）'
                            : 'Test current input (without saving)',
                      ),
                    ),
                    if (_canListModels)
                      CupertinoButton(
                        onPressed: _ready ? () => _network(models: true) : null,
                        child: Text(_zh ? '获取模型列表' : 'Load available models'),
                      ),
                    for (final model in _models.take(500))
                      CupertinoButton(
                        onPressed: _ready
                            ? () => setState(() => _model.text = model)
                            : null,
                        child: Text(model),
                      ),
                    CupertinoButton(
                      onPressed: _ready ? _delete : null,
                      child: Text(
                        _zh ? '删除此服务配置' : 'Delete this service configuration',
                      ),
                    ),
                  ],
                  if (_status != null)
                    Semantics(liveRegion: true, child: Text(_status!)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
