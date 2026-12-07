import 'dart:async';
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
// SelectableText has no Cupertino export in the pinned SDK.
// ignore: deprecated_member_use
import 'package:flutter/material.dart' show SelectableText;

import 'mail_actions.dart';
import 'profile_editing_consent.dart';
import 'rust_api.dart';
import 'shell_commands.dart';
import 'shortcut_bindings.dart';

class AssistantPage extends StatefulWidget {
  const AssistantPage({
    super.key,
    required this.directory,
    required this.actions,
    required this.accountId,
    required this.isCurrent,
    this.folderId,
    this.messageId,
    this.originalText = '',
    this.initialSummarize = true,
    this.initialAction = AssistantAction.polish,
    this.previewOnly = false,
  });
  final String directory;
  final ProfileMailActions actions;
  final String accountId;
  final String? folderId;
  final String? messageId;
  final String originalText;
  final bool initialSummarize;
  final AssistantAction initialAction;
  final bool previewOnly;
  final bool Function() isCurrent;
  @override
  State<AssistantPage> createState() => _AssistantPageState();
}

class _AssistantPageState extends State<AssistantPage> {
  late final _text = TextEditingController(text: widget.originalText);
  final _language = TextEditingController(text: 'zh');
  final _source = TextEditingController(text: 'auto');
  var _action = AssistantAction.polish;
  var _tone = AssistantTone.neutral;
  var _length = AssistantLength.medium;
  late bool _summarize;
  var _bilingual = true;
  var _busy = false;
  var _invalid = false;
  var _authorized = false;
  var _allowPop = false;
  AssistantResult? _result;
  String? _error;
  bool get _reader => widget.messageId != null;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current =>
      mounted &&
      !_invalid &&
      !_allowPop &&
      widget.isCurrent() &&
      (!_authorized || widget.actions.authorized);
  bool get _ready => _current && !_busy;

  @override
  void initState() {
    super.initState();
    _summarize = widget.initialSummarize;
    _action = widget.initialAction;
    _authorized = widget.actions.authorized;
    widget.actions.addListener(_invalidate);
  }

  KeyEventResult _assistantKey(KeyEvent event) {
    if (!desktopKeyEventAllowed(context, event)) return KeyEventResult.ignored;
    if (mailShortcutAccepts(context, MailShortcut.bilingual, event)) {
      if (_result?.segments.isNotEmpty != true) return KeyEventResult.ignored;
      setState(() => _bilingual = !_bilingual);
      return KeyEventResult.handled;
    }
    if (_reader && !_busy) {
      if (mailShortcutAccepts(context, MailShortcut.summarize, event)) {
        setState(() {
          _summarize = true;
          _result = null;
        });
        return KeyEventResult.handled;
      }
      if (mailShortcutAccepts(
        context,
        MailShortcut.translateSelection,
        event,
      )) {
        setState(() {
          _summarize = false;
          _result = null;
        });
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _invalidate() {
    if (!mounted || _invalid || !_authorized || widget.actions.authorized) {
      return;
    }
    setState(() {
      _invalid = true;
      _text.clear();
      _result = null;
      _error = null;
    });
  }

  @override
  void dispose() {
    widget.actions.removeListener(_invalidate);
    _text.dispose();
    _language.dispose();
    _source.dispose();
    _result = null;
    super.dispose();
  }

  String _actionName(AssistantAction value) => switch (value) {
    AssistantAction.polish => _zh ? '润色' : 'Polish',
    AssistantAction.proofread => _zh ? '校对' : 'Proofread',
    AssistantAction.translate => _zh ? '翻译' : 'Translate',
    AssistantAction.helpWrite => _zh ? '帮我写' : 'Help me write',
  };

  Future<void> _chooseAction() async {
    if (!_ready) return;
    setState(() => _busy = true);
    final selected = await showCupertinoModalPopup<AssistantAction>(
      context: context,
      builder: (sheet) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600),
          child: CupertinoActionSheet(
            title: Text(_zh ? '写作操作' : 'Writing action'),
            actions: [
              for (final action in AssistantAction.values)
                CupertinoActionSheetAction(
                  onPressed: () => Navigator.pop(sheet, action),
                  child: Text(_actionName(action)),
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
    if (mounted) {
      setState(() {
        _busy = false;
        if (selected != null && _current) {
          _action = selected;
          _result = null;
        }
      });
    }
  }

  Future<bool> _confirm(String title, String message) async =>
      await showCupertinoDialog<bool>(
            context: context,
            barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
            builder: (dialog) => CupertinoAlertDialog(
              title: Text(title),
              content: Text(message),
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

  Future<void> _run() async {
    if (!_ready) return;
    if (_language.text.trim().isEmpty ||
        (!_reader &&
            (_text.text.trim().isEmpty || _text.text.runes.length > 20000))) {
      setState(
        () => _error = _zh ? '请输入目标语言与最多 20000 字符的文本或写作意图。' : 'Enter a target language and text or intent up to 20,000 characters.',
      );
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!await allowProfileChanges(
        context: context,
        actions: widget.actions,
        directory: widget.directory,
        isCurrent: () => _current,
      )) {
        return;
      }
      _authorized = true;
      final settings = await widget.actions.intelligenceSettings(
        directory: widget.directory,
        isCurrent: () => _current,
      );
      final usesTranslate = _reader
          ? !_summarize
          : _action == AssistantAction.translate &&
                settings.ai?.enabled != true;
      final config = usesTranslate ? settings.translate : settings.ai;
      if (config == null || !config.enabled) {
        throw StateError('Service unavailable');
      }
      final fields = jsonDecode(config.config) as Map;
      final destination = fields['endpoint'] is String
          ? fields['endpoint'] as String
          : config.provider;
      final allowed = await _confirm(
        _zh ? '将文本发送到所选服务？' : 'Send text to the selected service?',
        '$destination\n${_reader ? (_zh ? '将发送当前邮件的文本内容，用于摘要或翻译。' : 'Sends text from this message for a summary or translation.') : (_zh ? '将发送当前文本或写作意图；帮我写也会使用原草稿作为上下文。' : 'Sends the current text or intent. Help me write also uses the original draft as context.')}\n${_zh ? '输出仅供预览，不会自动修改或发送邮件。' : 'Results are previewed only. Mail is never modified or sent automatically.'}',
      );
      if (!allowed) return;
      final result = _reader
          ? await widget.actions.readerIntelligence(
              directory: widget.directory,
              accountId: widget.accountId,
              folderId: widget.folderId,
              messageId: widget.messageId!,
              summarize: _summarize,
              targetLang: _language.text.trim(),
              isCurrent: () => _current,
            )
          : await widget.actions.assistCompose(
              directory: widget.directory,
              accountId: widget.accountId,
              request: ComposeAssistantRequest(
                action: _action,
                text: _text.text,
                fromLang: _source.text.trim(),
                toLang: _language.text.trim(),
                tone: _tone,
                length: _length,
                context: _action == AssistantAction.helpWrite
                    ? widget.originalText
                    : null,
              ),
              isCurrent: () => _current,
            );
      if (_current) setState(() => _result = result);
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh ? '操作未完成，请检查已启用的 AI / 翻译服务。输入和原邮件已保留。' : 'The action did not finish. Check the enabled AI or translation service. Your input and original mail are retained.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _finish([String? text]) {
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.pop(context, text);
    });
  }

  Future<void> _apply() async {
    final result = _result;
    if (!_ready || _reader || result == null) return;
    setState(() => _busy = true);
    final allow = await _confirm(
      _zh ? '用此结果替换草稿正文？' : 'Replace the draft body with this result?',
      _zh ? '仅替换正文；收件人、主题和附件会保留。仍需你确认后才能发送。' : 'Replaces only the body. Recipients, subject and attachments are retained. Sending still requires your confirmation.',
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (allow && _ready) _finish(result.text);
  }

  Future<void> _close() async {
    if (_allowPop) return;
    if (!_busy &&
        !_invalid &&
        !_reader &&
        !widget.previewOnly &&
        (_text.text != widget.originalText || _result != null)) {
      setState(() => _busy = true);
      final discard = await _confirm(
        _zh
            ? '关闭助手并保留原草稿？'
            : 'Close the assistant and keep the original draft?',
        _zh
            ? '当前助手输入和未应用结果将被丢弃。'
            : 'Assistant input and unapplied results will be discarded.',
      );
      if (!mounted) return;
      setState(() => _busy = false);
      if (!discard) return;
    }
    _finish();
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_close());
      },
      child: Focus(
        autofocus: desktopCommandsSupported,
        onKeyEvent: (_, event) => _assistantKey(event),
        child: CupertinoPageScaffold(
          navigationBar: CupertinoNavigationBar(
            automaticallyImplyLeading: false,
            leading: CupertinoButton(
              foregroundColor: CupertinoColors.label.resolveFrom(context),
              onPressed: _close,
              padding: EdgeInsets.zero,
              child: Text(_zh ? '关闭' : 'Close'),
            ),
            middle: Text(
              _reader
                  ? (_zh ? '邮件摘要与翻译' : 'Summary and translation')
                  : widget.previewOnly
                  ? (_zh ? '选区翻译' : 'Translate selection')
                  : (_zh ? '写作助手' : 'Writing assistant'),
            ),
          ),
          child: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: ListView(
                  padding: const EdgeInsets.all(20),
                  children: [
                    if (_invalid)
                      Text(
                        _zh ? '编辑权限或邮件范围已变更，输入和结果已清空。请关闭。' : 'Editing access or message scope changed. Input and results were cleared. Close this page.',
                      ),
                    Text(
                      _zh ? '文本只会在你确认后发送到配置的服务。输出不会自动发送邮件。' : 'Text is sent to the configured service only after confirmation. Results never send mail automatically.',
                    ),
                    const SizedBox(height: 16),
                    if (_reader)
                      CupertinoSlidingSegmentedControl<bool>(
                        groupValue: _summarize,
                        children: {
                          true: Text(_zh ? '摘要' : 'Summary'),
                          false: Text(_zh ? '翻译' : 'Translate'),
                        },
                        disabledChildren: _ready
                            ? const {}
                            : const {true, false},
                        onValueChanged: (value) {
                          if (_ready && value != null) {
                            setState(() {
                              _summarize = value;
                              _result = null;
                            });
                          }
                        },
                      )
                    else ...[
                      CupertinoButton(
                        onPressed: _ready ? _chooseAction : null,
                        child: Text(_actionName(_action)),
                      ),
                      Text(
                        _action == AssistantAction.helpWrite
                            ? (_zh
                                  ? '写作意图（原草稿将作为上下文）'
                                  : 'Writing intent (original draft is included as context)')
                            : (_zh ? '待处理文本' : 'Text to process'),
                      ),
                      const SizedBox(height: 8),
                      CupertinoTextField(
                        key: const ValueKey('assistant-input'),
                        controller: _text,
                        enabled: _ready,
                        minLines: 5,
                        maxLines: null,
                        keyboardType: TextInputType.multiline,
                        onChanged: (_) => setState(() => _result = null),
                      ),
                      if (_action == AssistantAction.polish ||
                          _action == AssistantAction.helpWrite)
                        CupertinoButton(
                          onPressed: _ready
                              ? () => setState(
                                  () => _tone =
                                      AssistantTone.values[(_tone.index + 1) %
                                          AssistantTone.values.length],
                                )
                              : null,
                          child: Text(
                            '${_zh ? '语气' : 'Tone'}: ${switch (_tone) {
                              AssistantTone.neutral => _zh ? '自然' : 'Neutral',
                              AssistantTone.formal => _zh ? '正式' : 'Formal',
                              AssistantTone.friendly => _zh ? '友好' : 'Friendly',
                              AssistantTone.concise => _zh ? '简洁' : 'Concise',
                            }}',
                          ),
                        ),
                      if (_action == AssistantAction.helpWrite)
                        CupertinoButton(
                          onPressed: _ready
                              ? () => setState(
                                  () => _length =
                                      AssistantLength.values[(_length.index +
                                              1) %
                                          AssistantLength.values.length],
                                )
                              : null,
                          child: Text(
                            '${_zh ? '长度' : 'Length'}: ${switch (_length) {
                              AssistantLength.short => _zh ? '短' : 'Short',
                              AssistantLength.medium => _zh ? '中' : 'Medium',
                              AssistantLength.long => _zh ? '长' : 'Long',
                            }}',
                          ),
                        ),
                      if (_action == AssistantAction.translate) ...[
                        const SizedBox(height: 12),
                        Text(
                          _zh
                              ? '源语言（auto 自动）'
                              : 'Source language (auto for detection)',
                        ),
                        CupertinoTextField(
                          controller: _source,
                          enabled: _ready,
                          onChanged: (_) => setState(() => _result = null),
                        ),
                      ],
                    ],
                    const SizedBox(height: 16),
                    Text(
                      _zh
                          ? '目标语言（如 zh、en）'
                          : 'Target language (for example zh or en)',
                    ),
                    CupertinoTextField(
                      controller: _language,
                      enabled: _ready,
                      onChanged: (_) => setState(() => _result = null),
                    ),
                    CupertinoButton.filled(
                      key: const ValueKey('run-assistant'),
                      onPressed: _ready ? _run : null,
                      child: Text(_zh ? '预览结果' : 'Preview result'),
                    ),
                    if (_busy)
                      const Center(child: CupertinoActivityIndicator()),
                    if (_error != null)
                      Semantics(liveRegion: true, child: Text(_error!)),
                    if (result != null) ...[
                      const SizedBox(height: 24),
                      Text('${_zh ? '生成来源' : 'Engine'}: ${result.engine}'),
                      if (result.segments.isNotEmpty)
                        CupertinoButton(
                          key: const ValueKey('toggle-bilingual-view'),
                          padding: EdgeInsets.zero,
                          onPressed: () =>
                              setState(() => _bilingual = !_bilingual),
                          child: Text(
                            _bilingual
                                ? (_zh ? '只看译文' : 'Translation only')
                                : (_zh ? '双语对照' : 'Bilingual view'),
                          ),
                        ),
                      if (result.segments.isNotEmpty && _bilingual)
                        for (final segment in result.segments)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                SelectableText(segment.source),
                                const SizedBox(height: 8),
                                SelectableText(segment.target),
                              ],
                            ),
                          )
                      else
                        SelectableText(result.text),
                      if (!_reader && !widget.previewOnly)
                        CupertinoButton(
                          key: const ValueKey('apply-assistant-result'),
                          onPressed: _ready ? _apply : null,
                          child: Text(_zh ? '替换草稿正文' : 'Replace draft body'),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
