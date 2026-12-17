import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';

import 'attachment_export.dart';
import 'compose_tools_page.dart';
import 'compose_body_editor.dart';
import 'recipient_picker.dart';
import 'document_files.dart';
import 'assistant_page.dart';
import 'mail_actions.dart';
import 'pebble_touch.dart';
import 'pebble_tokens.dart';
import 'pebble_toast.dart';
import 'rust_api.dart';

const emptyComposeDraft = ComposeDraft(
  to: [],
  cc: [],
  bcc: [],
  subject: '',
  bodyText: '',
  attachments: [],
);

/// All callers provide the original profile, account and shared authorized writer.
class ComposePage extends StatefulWidget {
  const ComposePage({
    super.key,
    required this.directory,
    required this.account,
    required this.actions,
    this.returnAfterConfirmedSend = false,
    this.initial = emptyComposeDraft,
    this.intent,
  });

  final String directory;
  final AccountSummary account;
  final ProfileMailActions actions;
  final ComposeDraft initial;

  /// Only navigation-owned composers may close their own route, never a host window.
  final bool returnAfterConfirmedSend;
  final ReplyIntent? intent;

  @override
  State<ComposePage> createState() => _ComposePageState();
}

class _ComposePageState extends State<ComposePage> with WidgetsBindingObserver {
  static const _sendUndoSeconds = 5;
  late final _owner = widget;
  late final _to = TextEditingController(text: widget.initial.to.join(', '));
  late final _cc = TextEditingController(text: widget.initial.cc.join(', '));
  late final _bcc = TextEditingController(text: widget.initial.bcc.join(', '));
  late final _subject = TextEditingController(text: widget.initial.subject);
  late final _body = ComposeBodyController(
    text: widget.initial.bodyText,
    html: widget.initial.bodyHtml,
  );
  late var _draftId = widget.initial.draftId;
  late var _includeQuote = widget.initial.quote != null;
  var _showQuote = false;
  late var _files = List<ComposeFile>.of(widget.initial.attachments);
  late List<Object> _saved;
  late List<Object> _observed;
  Timer? _autosaveTimer;
  Future<void>? _activeSave;
  Timer? _sendTimer;
  ComposeRequest? _pendingSend;
  int? _undoSeconds;
  var _sendEpoch = 0;
  var _preparingSend = false;
  var _sendCancelled = false;
  final _undoFocus = FocusNode(debugLabel: 'Compose commands');
  final _attachmentSection = GlobalKey(debugLabel: 'Compose attachments');
  final _temporary = <String>{};
  var _busy = false;
  var _invalid = false;
  var _allowPop = false;
  var _confirming = false;
  String? _error;
  DeliveryStatus? _delivery;
  bool _savedNotice = false;
  late bool _showCopies =
      _cc.text.trim().isNotEmpty || _bcc.text.trim().isNotEmpty;
  bool _loadingSignature = false;
  bool _signatureFailed = false;
  bool _signatureApplied = false;
  bool get _current =>
      mounted && !_allowPop && !_invalid && widget.actions.authorized;
  bool get _textEditable =>
      _current &&
      !_busy &&
      !_loadingSignature &&
      _delivery == null &&
      !_hasPendingSend &&
      !widget.actions.editingPaused &&
      !_confirming;
  bool get _hasPendingSend => _preparingSend || _pendingSend != null;
  bool get _sendVisible {
    final state = WidgetsBinding.instance.lifecycleState;
    return _current &&
        (state == null || state == AppLifecycleState.resumed) &&
        ModalRoute.of(context)?.isCurrent == true;
  }

  bool get _editable => _textEditable && _activeSave == null;
  List<Object> get _state => [
    _to.text,
    _cc.text,
    _bcc.text,
    _subject.text,
    _body.text,
    _body.bodyHtml ?? '',
    _includeQuote,
    _files.map((file) => file.id).join('\n'),
  ];
  bool get _dirty => !listEquals(_state, _saved);
  List<TextEditingController> get _controllers => [
    _to,
    _cc,
    _bcc,
    _subject,
    _body,
  ];

  @override
  void initState() {
    super.initState();
    _saved = _state;
    _observed = _state;
    _temporary.addAll(
      widget.initial.draftId == null ? _files.map((f) => f.id) : <String>[],
    );
    _owner.actions.addListener(_sessionChanged);
    _owner.actions.addBackgroundFlush(_flushBeforeBackground);
    for (final controller in _controllers) {
      controller.addListener(_draftChanged);
    }
    WidgetsBinding.instance.addObserver(this);
    if (widget.initial.draftId == null) _loadSignature();
  }

  @override
  void didUpdateWidget(covariant ComposePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.directory != oldWidget.directory ||
        widget.account.id != oldWidget.account.id ||
        !identical(widget.actions, oldWidget.actions) ||
        !identical(widget.initial, oldWidget.initial) ||
        widget.intent != oldWidget.intent) {
      _invalidate();
    }
  }

  void _draftChanged() {
    final state = _state;
    if (listEquals(state, _observed)) return;
    _observed = state;
    _autosaveTimer?.cancel();
    if (!_current) return;
    setState(() {
      _error = null;
      _savedNotice = false;
      _sendCancelled = false;
    });
    _scheduleAutosave();
  }

  void _scheduleAutosave() {
    _autosaveTimer?.cancel();
    _autosaveTimer = null;
    if (!_editable || !_dirty) return;
    _autosaveTimer = Timer(const Duration(seconds: 3), () {
      unawaited(_save(automatic: true));
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) return;
    if (_hasPendingSend) _undoSend();
    _autosaveTimer?.cancel();
    if (state != AppLifecycleState.detached && _dirty) {
      unawaited(_save(automatic: true));
    }
  }

  Future<bool> _flushBeforeBackground() async {
    if (!_current) return true;
    if (_hasPendingSend) _undoSend();
    await _activeSave;
    if (!_current) return true;
    if (_dirty) await _save(automatic: true);
    return !_current || !_dirty;
  }

  Future<void> _loadSignature() async {
    if (!_current ||
        _loadingSignature ||
        _busy ||
        _signatureApplied ||
        widget.initial.draftId != null) {
      return;
    }
    setState(() {
      _loadingSignature = true;
      _signatureFailed = false;
    });
    try {
      final signature = await widget.actions.getEmailSignature(
        directory: widget.directory,
        accountId: widget.account.id,
        isCurrent: () => _current,
      );
      if (!_current) return;
      final unchanged = !_dirty;
      setState(() {
        // A late optional signature must not replace text already entered after a failed load.
        if (signature.bodyText.isNotEmpty &&
            _body.text == widget.initial.bodyText &&
            _body.bodyHtml == widget.initial.bodyHtml) {
          _appendSignature(signature, prepend: widget.intent != null);
        }
        if (unchanged) _saved = _state;
        _signatureApplied = true;
      });
    } catch (_) {
      if (_current) setState(() => _signatureFailed = true);
    } finally {
      if (mounted) setState(() => _loadingSignature = false);
      _scheduleAutosave();
    }
  }

  void _appendSignature(
    SavedEmailSignature signature, {
    bool prepend = false,
    bool separate = true,
  }) {
    final prefix = separate ? '\n\n--\n' : '--\n';
    _body.appendContent(
      '$prefix${signature.bodyText}',
      signature.bodyHtml == null
          ? null
          : '${composeTextHtml(prefix)}${signature.bodyHtml}',
      prepend: prepend,
    );
  }

  Future<void> _chooseRecipient(TextEditingController field) async {
    if (!_editable) return;
    FocusScope.of(context).unfocus();
    setState(() => _busy = true);
    try {
      final address = await Navigator.of(context, rootNavigator: true)
          .push<String>(
            CupertinoPageRoute(
              builder: (_) => RecipientPicker(
                directory: widget.directory,
                accountId: widget.account.id,
                actions: widget.actions,
              ),
            ),
          );
      if (!_current || address == null) return;
      final existing = field.text
          .split(RegExp(r'[,;\n]'))
          .map((value) => value.trim().toLowerCase())
          .toSet();
      if (!existing.contains(address.toLowerCase())) {
        setState(() {
          field.text =
              '${field.text}${field.text.trim().isEmpty ? '' : ', '}$address';
          _savedNotice = false;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      _scheduleAutosave();
    }
  }

  Future<void> _openTools() async {
    if (!_editable) return;
    FocusScope.of(context).unfocus();
    setState(() => _busy = true);
    try {
      final selection = await Navigator.of(context, rootNavigator: true)
          .push<ComposeToolSelection>(
            CupertinoPageRoute(
              builder: (_) => ComposeToolsPage(
                directory: widget.directory,
                account: widget.account,
                actions: widget.actions,
                subject: _subject.text,
                bodyText: _body.text,
                bodyHtml: _body.bodyHtml,
              ),
            ),
          );
      if (!mounted || !_current || selection == null) return;
      final template = selection.template;
      if (template != null) {
        if (_subject.text.isNotEmpty || _body.text.isNotEmpty) {
          final zh = Localizations.localeOf(context).languageCode == 'zh';
          final replace = await showCupertinoDialog<bool>(
            context: context,
            builder: (context) => CupertinoAlertDialog(
              title: Text(zh ? '用模板替换主题和正文？' : 'Replace subject and message?'),
              content: Text(
                zh
                    ? '当前主题和正文会被「${template.name}」替换。收件人和附件会保留。'
                    : 'Replace the current subject and message with “${template.name}”. Recipients and attachments are kept.',
              ),
              actions: [
                CupertinoDialogAction(
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(zh ? '取消' : 'Cancel'),
                ),
                CupertinoDialogAction(
                  isDestructiveAction: true,
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(zh ? '替换' : 'Replace'),
                ),
              ],
            ),
          );
          if (!_current || replace != true) return;
        }
        setState(() {
          _subject.text = template.subject;
          _body.replaceContent(template.bodyText, template.bodyHtml);
        });
      } else if (selection.signature != null) {
        setState(() {
          _appendSignature(
            selection.signature!,
            separate: _body.text.isNotEmpty,
          );
          _signatureApplied = true;
          _signatureFailed = false;
        });
      }
      if (_current) {
        setState(() {
          _error = null;
          _savedNotice = false;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      _scheduleAutosave();
    }
  }

  void _sessionChanged() {
    if (!_owner.actions.authorized) {
      _invalidate();
    } else if (mounted) {
      setState(() {});
      _scheduleAutosave();
    }
  }

  void _invalidate() {
    if (_invalid) return;
    _autosaveTimer?.cancel();
    setState(() {
      _invalid = true;
      _savedNotice = false;
      _sendCancelled = false;
      _clearPendingSend();
      for (final controller in _controllers) {
        controller.clear();
      }
      _files = [];
    });
  }

  @override
  void dispose() {
    _clearPendingSend();
    _autosaveTimer?.cancel();
    _undoFocus.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _owner.actions.removeListener(_sessionChanged);
    _owner.actions.removeBackgroundFlush(_flushBeforeBackground);
    for (final controller in _controllers) {
      controller.removeListener(_draftChanged);
    }
    for (final id in _temporary) {
      unawaited(
        _owner.actions
            .cleanupComposeFile(
              directory: _owner.directory,
              accountId: _owner.account.id,
              attachmentId: id,
            )
            .catchError((Object _) {}),
      );
    }
    for (final controller in _controllers) {
      controller.dispose();
    }
    super.dispose();
  }

  ComposeRequest _request() {
    List<String> addresses(String value) => value
        .split(RegExp(r'[,;\n]'))
        .map((a) => a.trim())
        .where((a) => a.isNotEmpty)
        .toList(growable: false);
    return ComposeRequest(
      draftId: _draftId,
      to: addresses(_to.text),
      cc: addresses(_cc.text),
      bcc: addresses(_bcc.text),
      subject: _subject.text,
      bodyText: _body.text,
      bodyHtml: _body.bodyHtml,
      quote: _includeQuote ? widget.initial.quote : null,
      inReplyTo: widget.initial.inReplyTo,
      attachmentIds: _files.map((f) => f.id).toList(),
    );
  }

  Widget _quoteControls({
    required ComposeQuote quote,
    required bool zh,
    required bool touch,
    required Color muted,
  }) {
    final caption = zh ? '引用原邮件' : 'Include original message';
    return Column(
      key: const ValueKey('compose-original-quote'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(caption, style: TextStyle(color: muted, fontSize: 13)),
            Semantics(
              label: caption,
              child: CupertinoSwitch(
                key: const ValueKey('compose-include-quote'),
                value: _includeQuote,
                onChanged: !_textEditable
                    ? null
                    : (value) {
                        _includeQuote = value;
                        if (!value) _showQuote = false;
                        _draftChanged();
                      },
              ),
            ),
            if (_includeQuote)
              CupertinoButton(
                key: const ValueKey('compose-preview-quote'),
                padding: const EdgeInsets.symmetric(horizontal: 4),
                minimumSize: Size(28, touch ? 44 : 28),
                onPressed: () => setState(() => _showQuote = !_showQuote),
                child: Text(
                  _showQuote
                      ? (zh ? '收起原邮件' : 'Hide original')
                      : (zh ? '查看原邮件' : 'Show original'),
                  style: const TextStyle(fontSize: 13),
                ),
              ),
          ],
        ),
        if (_includeQuote && _showQuote)
          HtmlWidget(
            quote.html,
            key: const ValueKey('compose-quote-preview'),
            onTapUrl: (_) => true,
          ),
      ],
    );
  }

  Future<void> _save({bool automatic = false}) async {
    if (!_editable || (automatic && !_dirty)) return;
    if (automatic &&
        _controllers.any(
          (controller) =>
              controller.value.composing.isValid &&
              !controller.value.composing.isCollapsed,
        )) {
      _scheduleAutosave();
      return;
    }
    _autosaveTimer?.cancel();
    final snapshot = _state;
    final request = _request();
    final completion = Completer<void>();
    _activeSave = completion.future;
    setState(() {
      _error = null;
      _savedNotice = false;
    });
    try {
      final result = await widget.actions.saveCompose(
        directory: widget.directory,
        accountId: widget.account.id,
        request: request,
        isCurrent: () => _current,
      );
      if (!_current) return;
      setState(() {
        _draftId = result.draftId;
        _files = List.of(result.attachments);
        // Saved attachment tokens change; text typed during the save must stay dirty.
        _saved = [
          ...snapshot.take(snapshot.length - 1),
          _files.map((file) => file.id).join('\n'),
        ];
        _observed = _state;
        _savedNotice = !_dirty;
      });
    } catch (_) {
      if (_current) setState(() => _error = 'save');
    } finally {
      _activeSave = null;
      if (mounted) setState(() {});
      // Retry only newer edits, not the same failed request in a tight loop.
      if (_current && !listEquals(snapshot, _state)) _scheduleAutosave();
      completion.complete();
    }
  }

  Future<void> _send() async {
    if (!_textEditable) return;
    _autosaveTimer?.cancel();
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    setState(() => _confirming = true);
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: Text(zh ? '发送这封邮件？' : 'Send this message?'),
        content: Text([
          '${zh ? '发件人' : 'From'}: ${widget.account.email}',
          '${zh ? '收件人' : 'To'}: ${_to.text}',
          if (_cc.text.trim().isNotEmpty) '${zh ? '抄送' : 'Cc'}: ${_cc.text}',
          if (_bcc.text.trim().isNotEmpty) '${zh ? '密送' : 'Bcc'}: ${_bcc.text}',
          _subject.text,
          '',
          zh
              ? '确认后有 $_sendUndoSeconds 秒时间可以撤销发送。'
              : 'You can undo for $_sendUndoSeconds seconds after confirming.',
        ].join('\n')),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: Text(zh ? '取消' : 'Cancel'),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: Text(zh ? '发送' : 'Send'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    setState(() => _confirming = false);
    if (confirmed != true || !_current) {
      _scheduleAutosave();
      return;
    }
    FocusScope.of(context).unfocus();
    final epoch = ++_sendEpoch;
    setState(() {
      _busy = true;
      _preparingSend = true;
      _sendCancelled = false;
      _error = null;
      _savedNotice = false;
    });
    _undoFocus.requestFocus();
    try {
      final saving = _activeSave;
      if (saving != null) await saving;
      if (!_current || epoch != _sendEpoch) return;
      if (!_sendVisible) {
        _undoSend();
        return;
      }
      setState(() {
        _preparingSend = false;
        _busy = false;
        _pendingSend = _request();
        _undoSeconds = _sendUndoSeconds;
        _savedNotice = false;
      });
      _sendTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!_current || epoch != _sendEpoch) {
          timer.cancel();
          return;
        }
        if (!_sendVisible) {
          _undoSend();
          return;
        }
        // Missed ticks still count elapsed intervals without using the wall clock.
        final remaining = _sendUndoSeconds - timer.tick;
        if (remaining <= 0) {
          unawaited(_dispatchSend(epoch));
        } else {
          setState(() => _undoSeconds = remaining);
        }
      });
    } catch (_) {
      if (_current && epoch == _sendEpoch) setState(() => _error = 'send');
    } finally {
      if (mounted && epoch == _sendEpoch && _preparingSend) {
        setState(() {
          _preparingSend = false;
          _busy = false;
        });
        _scheduleAutosave();
      }
    }
    if (_current && epoch == _sendEpoch && _hasPendingSend) {
      _undoFocus.requestFocus();
    }
  }

  void _clearPendingSend() {
    if (_hasPendingSend) _sendEpoch++;
    _sendTimer?.cancel();
    _sendTimer = null;
    _pendingSend = null;
    _undoSeconds = null;
    if (_preparingSend) _busy = false;
    _preparingSend = false;
  }

  void _undoSend() {
    if (!_current || !_hasPendingSend) return;
    setState(() {
      _clearPendingSend();
      _sendCancelled = true;
    });
    _scheduleAutosave();
  }

  Future<void> _dispatchSend(int epoch) async {
    final request = _pendingSend;
    final sentState = List<Object>.of(_state);
    final route = ModalRoute.of(context);
    if (!_current || epoch != _sendEpoch || request == null) return;
    _sendTimer?.cancel();
    _sendTimer = null;
    setState(() {
      _pendingSend = null;
      _undoSeconds = null;
      _busy = true;
    });
    try {
      final result = await widget.actions.sendCompose(
        directory: widget.directory,
        accountId: widget.account.id,
        request: request,
        isCurrent: () => _current,
      );
      if (!mounted) return;
      setState(() {
        _delivery = result;
        _saved = sentState;
      });
      if (result == DeliveryStatus.sent &&
          widget.returnAfterConfirmedSend &&
          _current &&
          epoch == _sendEpoch &&
          listEquals(_state, sentState) &&
          route?.isCurrent == true &&
          route!.navigator?.canPop() == true) {
        setState(() => _allowPop = true);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !route.isCurrent || !listEquals(_state, sentState))
            return;
          final zh = Localizations.localeOf(context).languageCode == 'zh';
          route.navigator!.pop();
          PebbleToast.show(
            zh ? '邮件已发送' : 'Message sent',
            kind: PebbleToastKind.success,
          );
        });
      }
    } catch (_) {
      if (_current) setState(() => _error = 'send');
    } finally {
      if (mounted) setState(() => _busy = false);
      _scheduleAutosave();
    }
  }

  Future<void> _attach() async {
    if (!_editable) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final selected = Platform.isWindows || Platform.isLinux
          ? await pickDocument(maximumBytes: maximumAttachmentExportBytes)
          : null;
      final native = Platform.isWindows || Platform.isLinux
          ? null
          : await attachmentExportChannel.invokeMapMethod<String, Object?>(
              'pickComposeAttachment',
            );
      final payload = selected == null
          ? native
          : <String, Object?>{
              'filename': selected.name,
              'bytes': selected.bytes,
            };
      if (!_current || payload == null) return;
      final name = payload['filename'];
      final bytes = payload['bytes'];
      if (name is! String ||
          bytes is! Uint8List ||
          bytes.length > maximumAttachmentExportBytes) {
        throw StateError('Attachment unavailable');
      }
      final file = await widget.actions.stageComposeFile(
        directory: widget.directory,
        accountId: widget.account.id,
        filename: name,
        bytes: bytes,
        isCurrent: () => _current,
      );
      if (!_current) return;
      setState(() {
        _temporary.add(file.id);
        _files.add(file);
        _savedNotice = false;
      });
      _draftChanged();
    } catch (_) {
      if (_current) setState(() => _error = 'attachment');
    } finally {
      if (mounted) setState(() => _busy = false);
      _scheduleAutosave();
    }
  }

  Future<void> _assistant() async {
    if (!_editable) return;
    final original = _body.text;
    setState(() => _busy = true);
    try {
      final result = await Navigator.of(context).push<String>(
        CupertinoPageRoute(
          builder: (_) => AssistantPage(
            directory: widget.directory,
            actions: widget.actions,
            accountId: widget.account.id,
            originalText: original,
            isCurrent: () => _current,
          ),
        ),
      );
      if (_current && result != null && _body.text == original) {
        setState(() {
          _body.text = result;
          _savedNotice = false;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      _scheduleAutosave();
    }
  }

  Future<void> _removeFile(ComposeFile file) async {
    if (!_editable) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_temporary.contains(file.id)) {
        await widget.actions.cleanupComposeFile(
          directory: widget.directory,
          accountId: widget.account.id,
          attachmentId: file.id,
        );
        _temporary.remove(file.id);
      }
      if (_current) {
        setState(() {
          _files.remove(file);
          _savedNotice = false;
        });
        _draftChanged();
      }
    } catch (_) {
      if (_current) setState(() => _error = 'attachment');
    } finally {
      if (mounted) setState(() => _busy = false);
      _scheduleAutosave();
    }
  }

  Future<void> _close() async {
    if (_hasPendingSend) {
      _undoSend();
      return;
    }
    if (_busy || _confirming) return;
    _autosaveTimer?.cancel();
    setState(() => _confirming = true);
    final saving = _activeSave;
    if (saving != null) await saving;
    if (!mounted) return;
    if (_dirty && !_invalid && _delivery == null) {
      final zh = Localizations.localeOf(context).languageCode == 'zh';
      final discard = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(zh ? '放弃未保存的更改？' : 'Discard unsaved changes?'),
          content: Text(
            zh ? '已保存的草稿会保留。' : 'Any previously saved draft will remain.',
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(zh ? '继续编辑' : 'Keep editing'),
            ),
            CupertinoDialogAction(
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(context, true),
              child: Text(zh ? '放弃更改' : 'Discard changes'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      setState(() => _confirming = false);
      if (discard != true) {
        _scheduleAutosave();
        return;
      }
    }
    setState(() {
      _confirming = false;
      _allowPop = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.pop(context);
    });
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final touch = PebbleTouch.enabled;
    final main = PebbleColors.main.resolveFrom(context);
    final sidebar = PebbleColors.sidebar.resolveFrom(context);
    final line = PebbleColors.border.resolveFrom(context);
    final ink = PebbleColors.text.resolveFrom(context);
    final muted = PebbleColors.textSecondary.resolveFrom(context);
    final accent = PebbleTouch.ink(
      CupertinoTheme.of(context).primaryColor,
      main,
    );
    final sendBlue = PebbleTouch.ink(
      PebbleColors.accent.resolveFrom(context),
      const Color(0xFFFFFFFF),
    );
    final title = switch (widget.intent) {
      ReplyIntent.reply => zh ? '回复邮件' : 'Reply',
      ReplyIntent.replyAll => zh ? '回复全部' : 'Reply all',
      ReplyIntent.forward => zh ? '转发邮件' : 'Forward',
      null => widget.initial.draftId != null ? (zh ? '续写草稿' : 'Edit draft') : (zh ? '写邮件' : 'Compose'),
    };
    final close = CupertinoButton(
      key: const ValueKey('compose-close'),
      padding: const EdgeInsets.symmetric(horizontal: 7),
      minimumSize: Size(44, touch ? 44 : 32),
      foregroundColor: muted,
      onPressed: (_busy && !_preparingSend) || _confirming ? null : _close,
      child: Text(zh ? '关闭' : 'Close', style: const TextStyle(fontSize: 14)),
    );
    final send = CupertinoButton(
      key: _hasPendingSend
          ? const ValueKey('undo-send')
          : const ValueKey('compose-send'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      borderRadius: BorderRadius.circular(PebbleRadius.control),
      minimumSize: touch ? const Size(54, 44) : const Size(92, 32),
      color: _hasPendingSend ? null : sendBlue,
      foregroundColor: _hasPendingSend ? accent : const Color(0xFFFFFFFF),
      onPressed: _hasPendingSend
          ? _undoSend
          : _textEditable
          ? _send
          : null,
      child: _hasPendingSend
          ? Semantics(
              label: zh ? '撤销发送' : 'Undo send',
              child: ExcludeSemantics(child: Text(zh ? '撤销' : 'Undo')),
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!touch) ...[
                  const Icon(CupertinoIcons.paperplane_fill, size: 15),
                  const SizedBox(width: 7),
                ],
                Text(
                  zh ? '发送' : 'Send',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ],
            ),
    );
    return FocusTraversalGroup(
      policy: ReadingOrderTraversalPolicy(),
      child: Focus(
        focusNode: _undoFocus,
        onKeyEvent: (_, event) {
          if (_hasPendingSend &&
              event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.escape) {
            _undoSend();
            return KeyEventResult.handled;
          }
          // The same confirmation/undo path as clicking Send; never send while an IME owns Enter.
          if (!touch &&
              _textEditable &&
              event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.enter &&
              HardwareKeyboard.instance.isMetaPressed &&
              !_controllers.any(
                (ctrl) =>
                    ctrl.value.isComposingRangeValid &&
                    !ctrl.value.composing.isCollapsed,
              )) {
            unawaited(_send());
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: PopScope(
          canPop: _allowPop,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) unawaited(_close());
          },
          child: CupertinoPageScaffold(
            backgroundColor: touch ? main : sidebar,
            navigationBar: CupertinoNavigationBar(
              automaticallyImplyLeading: false,
              backgroundColor: main,
              border: Border(bottom: BorderSide(color: line, width: .5)),
              leading: close,
              middle: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: send,
            ),
            child: SafeArea(
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 840),
                  child: ColoredBox(
                    color: main,
                    child: LayoutBuilder(
                      builder: (context, box) {
                        final stacked =
                            box.maxWidth < 370 &&
                            MediaQuery.textScalerOf(context).scale(14) >= 20;
                        final inset = touch
                            ? 16.0
                            : box.maxWidth < 520
                            ? 18.0
                            : 28.0;
                        final pinned = !touch && box.maxHeight >= 385;
                        final footer = _composeFooter(
                          zh: zh,
                          touch: touch,
                          inset: inset,
                          main: main,
                                          line: line,
                          muted: muted,
                        );
                        Widget row(
                          String label,
                          Widget control, {
                          Widget? last,
                        }) {
                          final heading = Text(
                            label,
                            style: TextStyle(fontSize: touch ? 15 : 13, color: muted),
                          );
                          return Container(
                            decoration: BoxDecoration(
                              border: Border(
                                bottom: BorderSide(color: line, width: .6),
                              ),
                            ),
                            constraints: BoxConstraints(
                              minHeight: touch ? 48 : 45,
                            ),
                            child: stacked
                                ? Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Padding(
                                        padding: const EdgeInsets.only(top: 8),
                                        child: heading,
                                      ),
                                      Row(
                                        children: [
                                          Expanded(child: control),
                                          if (last != null) last,
                                        ],
                                      ),
                                    ],
                                  )
                                : Row(
                                    children: [
                                      SizedBox(
                                        width: zh ? 54 : 62,
                                        child: heading,
                                      ),
                                      Expanded(child: control),
                                      if (last != null) last,
                                    ],
                                  ),
                          );
                        }

                        Widget email(
                          String id,
                          String label,
                          TextEditingController controller,
                        ) => _ComposeRecipientField(
                          fieldId: id,
                          focusEmptyDraft: controller == _to && widget.initial.draftId != null && widget.initial.to.isEmpty,
                          label: label,
                          controller: controller,
                          enabled: _textEditable,
                          canPick: _editable,
                          touch: touch,
                          zh: zh,
                          choose: () => _chooseRecipient(controller),
                        );
                        final notices = _composeNotices(zh, inset, muted);
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              child: SingleChildScrollView(
                                key: const ValueKey('compose-scroll'),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Padding(
                                      padding: EdgeInsets.fromLTRB(
                                        inset,
                                        touch ? 2 : 11,
                                        inset,
                                        0,
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          row(
                                            zh ? '发件人' : 'From',
                                            Padding(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    vertical: 8,
                                                  ),
                                              child: Text(
                                                widget.account.email,
                                                textDirection:
                                                    TextDirection.ltr,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  color: ink,
                                                  fontSize: 14,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ),
                                            last: CupertinoButton(
                                              key: const ValueKey(
                                                'compose-copy-fields',
                                              ),
                                              minimumSize: const Size(38, 44),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 3,
                                                  ),
                                              foregroundColor: muted,
                                              onPressed:
                                                  _textEditable &&
                                                      (!_showCopies ||
                                                          (_cc.text
                                                                  .trim()
                                                                  .isEmpty &&
                                                              _bcc.text
                                                                  .trim()
                                                                  .isEmpty))
                                                  ? () => setState(
                                                      () => _showCopies =
                                                          !_showCopies,
                                                    )
                                                  : null,
                                              child: Semantics(
                                                label: zh
                                                    ? '显示抄送和密送'
                                                    : 'Show Cc and Bcc',
                                                toggled: _showCopies,
                                                child: ExcludeSemantics(
                                                  child: Text(
                                                    zh ? '抄送 / 密送' : 'Cc / Bcc',
                                                    style: const TextStyle(
                                                      fontSize: 12,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                          row(
                                            zh ? '收件人' : 'To',
                                            email(
                                              'compose-to',
                                              zh ? '收件人' : 'To',
                                              _to,
                                            ),
                                          ),
                                          if (_showCopies) ...[
                                            row(
                                              zh ? '抄送' : 'Cc',
                                              email(
                                                'compose-cc',
                                                zh ? '抄送' : 'Cc',
                                                _cc,
                                              ),
                                            ),
                                            row(
                                              zh ? '密送' : 'Bcc',
                                              email(
                                                'compose-bcc',
                                                zh ? '密送' : 'Bcc',
                                                _bcc,
                                              ),
                                            ),
                                          ],
                                          row(
                                            zh ? '主题' : 'Subject',
                                            Semantics(
                                              label: zh ? '主题' : 'Subject',
                                              child: CupertinoTextField(
                                                key: const ValueKey(
                                                  'compose-subject',
                                                ),
                                                controller: _subject,
                                                enabled: _textEditable,
                                                textInputAction:
                                                    TextInputAction.next,
                                                decoration:
                                                    const BoxDecoration(),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      vertical: 10,
                                                    ),
                                                placeholder: zh
                                                    ? '添加主题'
                                                    : 'Add a subject',
                                                placeholderStyle: TextStyle(
                                                  fontSize: 15,
                                                  color: muted,
                                                  fontWeight: FontWeight.w400,
                                                ),
                                                style: TextStyle(
                                                  color: ink,
                                                  fontSize: touch ? 19 : 18,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    notices,
                                    Padding(
                                      padding: EdgeInsets.fromLTRB(
                                        inset,
                                        touch ? 8 : 10,
                                        inset,
                                        4,
                                      ),
                                      child: ComposeBodyEditor(
                                        controller: _body,
                                        enabled: _textEditable,
                                        fieldKey: 'compose-body',
                                        label: zh ? '正文' : 'Message',
                                        minLines: touch
                                            ? 8
                                            : ((box.maxHeight - 265) / 28)
                                                  .floor()
                                                  .clamp(6, 17),
                                        ink: ink,
                                        muted: muted,
                                        touch: touch,
                                      ),
                                    ),
                                    if (widget.initial.quote case final quote? when !_invalid)
                                      Padding(
                                        padding: EdgeInsets.fromLTRB(inset, 0, inset, 12),
                                        child: _quoteControls(
                                          quote: quote,
                                          zh: zh,
                                          touch: touch,
                                          muted: muted,
                                        ),
                                      ),
                                    if (_files.isNotEmpty)
                                      Padding(
                                        key: _attachmentSection,
                                        padding: EdgeInsets.fromLTRB(
                                          inset,
                                          0,
                                          inset,
                                          14,
                                        ),
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              zh
                                                  ? '附件（${_files.length}）'
                                                  : 'Attachments (${_files.length})',
                                              style: TextStyle(
                                                color: muted,
                                                fontSize: 12,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            const SizedBox(height: 6),
                                            for (final file in _files)
                                              Row(
                                                key: ValueKey(
                                                  'compose-attachment-${file.id}',
                                                ),
                                                children: [
                                                  Icon(
                                                    CupertinoIcons.doc,
                                                    color: muted,
                                                    size: 15,
                                                  ),
                                                  const SizedBox(width: 8),
                                                  Expanded(
                                                    child: Column(
                                                      crossAxisAlignment:
                                                          CrossAxisAlignment
                                                              .start,
                                                      children: [
                                                        Text(
                                                          file.filename,
                                                          maxLines: 2,
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                          style: TextStyle(
                                                            fontSize: 14,
                                                            color: ink,
                                                          ),
                                                        ),
                                                        Text(
                                                          '${(file.size / 1024).ceil()} KiB',
                                                          style: TextStyle(
                                                            fontSize: 11,
                                                            color: muted,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                  CupertinoButton(
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 4,
                                                        ),
                                                    minimumSize: Size(
                                                      touch ? 44 : 32,
                                                      touch ? 44 : 32,
                                                    ),
                                                    foregroundColor: muted,
                                                    onPressed: _editable
                                                        ? () =>
                                                              _removeFile(file)
                                                        : null,
                                                    child: Semantics(
                                                      label: zh
                                                          ? '移除 ${file.filename}'
                                                          : 'Remove ${file.filename}',
                                                      child: const Icon(
                                                        CupertinoIcons
                                                            .xmark_circle,
                                                        size: 17,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                          ],
                                        ),
                                      ),
                                    if (!pinned) footer,
                                  ],
                                ),
                              ),
                            ),
                            if (pinned) footer,
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _composeFooter({
    required bool zh,
    required bool touch,
    required double inset,
    required Color main,
    required Color line,
    required Color muted,
  }) {
    Widget item(
      String key,
      String label,
      IconData icon,
      VoidCallback? onPress, {
      bool save = false,
    }) => CupertinoButton(
      key: ValueKey(key),
      foregroundColor: save ? PebbleColors.text.resolveFrom(context) : muted,
      borderRadius:BorderRadius.circular(PebbleRadius.control),
      color: save ? PebbleColors.secondaryFill.resolveFrom(context) : null,
      minimumSize: Size.square(touch ? PebbleTouch.target : 34),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
      onPressed: onPress,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 15),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontWeight: save ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ],
      ),
    );
    return Container(
      key: const ValueKey('compose-command-bar'),
      decoration: BoxDecoration(
        color: main,
        border: Border(top: BorderSide(color: line, width: .7)),
      ),
      padding: EdgeInsets.fromLTRB(inset, 5, inset, 5),
      child: Wrap(
        spacing: touch ? 6 : 12,
        runSpacing: 1,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          item(
            'compose-add-file',
            zh ? '添加附件' : 'Attach file',
            CupertinoIcons.paperclip,
            _editable ? _attach : null,
          ),
          if (!touch && _files.isNotEmpty)
            item(
              'compose-attachment-inventory',
              zh ? '附件 ${_files.length}' : 'Files ${_files.length}',
              CupertinoIcons.doc,
              () {
                final target = _attachmentSection.currentContext;
                if (target != null)
                  unawaited(
                    Scrollable.ensureVisible(
                      target,
                      duration: const Duration(milliseconds: 180),
                    ),
                  );
              },
            ),
          item(
            'open-compose-tools',
            zh ? '模板与签名' : 'Templates & signature',
            CupertinoIcons.doc_on_doc,
            _editable ? _openTools : null,
          ),
          item(
            'open-writing-assistant',
            zh ? 'AI 写作' : 'Writing assistant',
            CupertinoIcons.wand_stars,
            _editable ? _assistant : null,
          ),
          item(
            'compose-save-draft',
            zh ? '保存草稿' : 'Save draft',
            CupertinoIcons.tray_arrow_down_fill,
            _editable ? _save : null,
            save: true,
          ),
          if (_busy || _activeSave != null || _loadingSignature)
            CupertinoActivityIndicator(
              animating: ModalRoute.isCurrentOf(context) ?? true,
            ),
          if (_savedNotice)
            Semantics(
              liveRegion: true,
              child: Text(
                zh ? '草稿已保存。' : 'Draft saved.',
                style: TextStyle(color: muted, fontSize: 12),
              ),
            ),
        ],
      ),
    );
  }

  Widget _composeNotices(bool zh, double inset, Color muted) {
    final copy = <String>[
      if (_hasPendingSend)
        if (_undoSeconds == null)
          zh
              ? '正在等待草稿保存，邮件尚未发送。'
              : 'Waiting for the draft to save. The message has not been sent.'
        else
          zh
              ? '邮件尚未发送，将于 $_undoSeconds 秒后发送。'
              : 'Not sent yet. Sending in $_undoSeconds seconds.',
      if (_sendCancelled)
        zh ? '已撤销发送，可继续编辑。' : 'Send cancelled. Continue editing.',
      if (_invalid)
        zh
            ? '编辑权限已失效，请关闭后重新打开。'
            : 'Editing access ended. Close and reopen this window.',
      if (_delivery != null)
        switch (_delivery!) {
          DeliveryStatus.sent => zh ? '邮件已发送。' : 'Message sent.',
          DeliveryStatus.finalizePending => zh ? '服务器已接受邮件，本地状态正在收尾。请勿重复发送。' : 'The server accepted the message. Local status is pending; do not send again.',
          DeliveryStatus.outcomeUnknown =>
            zh ? '发送结果不明，已保留发件箱副本。请先核对服务器的已发送邮件，避免重复发送。' : 'Delivery is uncertain. An outbox copy is retained. Check Sent on the server before sending again.',
        },
      if (_signatureFailed) zh ? '签名未能加载。可继续写信，或重试后从「模板与签名」插入。' : 'The signature could not be loaded. Continue writing or retry, then insert it from Templates & signature.',
      if (_error != null)
        switch (_error!) {
          'send' => zh ? '未发送。请检查收件人、连接和账户权限，输入已保留。' : 'Not sent. Check recipients, connection and account access. Your input is retained.',
          'attachment' => zh ? '无法添加附件，请选择最大 25 MiB 的可读文件。' : 'Could not add the attachment. Choose a readable file up to 25 MiB.',
          _ =>
            zh
                ? '无法保存草稿，输入已保留，请重试。'
                : 'Could not save the draft. Your input is retained; retry.',
        },
      if (widget.actions.editingPaused)
        zh ? '正在恢复编辑权限，输入已保留。如果其他客户端正在使用此资料库，请等它结束后重试。' : 'Restoring editing access. Your input is retained. If another client is using this profile, wait for it to finish and retry.',
    ];
    if (copy.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.fromLTRB(inset, 10, inset, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final text in copy)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Semantics(
                liveRegion: true,
                child: Text(text, style: TextStyle(fontSize: 13, color: muted)),
              ),
            ),
          if (_hasPendingSend && _undoSeconds != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: FractionallySizedBox(
                widthFactor: _undoSeconds! / _sendUndoSeconds,
                child: Container(
                  height: 2,
                  color: CupertinoTheme.of(context).primaryColor,
                ),
              ),
            ),
          if (_signatureFailed)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: CupertinoButton(
                onPressed: _editable ? _loadSignature : null,
                child: Text(zh ? '重试加载签名' : 'Retry signature'),
              ),
            ),
          if (widget.actions.editingPaused)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: CupertinoButton(
                onPressed: () async {
                  try {
                    await widget.actions.authorize(
                      expectedDirectory: widget.directory,
                    );
                  } catch (_) {}
                },
                child: Text(zh ? '重试恢复编辑' : 'Retry editing access'),
              ),
            ),
        ],
      ),
    );
  }
}

/// Existing address controllers remain the source of truth. A draft with
/// unusual addresses is always shown as editable text, never normalized away.
class _ComposeRecipientField extends StatefulWidget {
  const _ComposeRecipientField({
    required this.fieldId,
    required this.focusEmptyDraft,
    required this.label,
    required this.controller,
    required this.enabled,
    required this.canPick,
    required this.touch,
    required this.zh,
    required this.choose,
  });
  final String fieldId, label;
  final TextEditingController controller;
  final bool enabled, canPick, touch, zh, focusEmptyDraft;
  final VoidCallback choose;

  @override
  State<_ComposeRecipientField> createState() => _ComposeRecipientFieldState();
}

class _ComposeRecipientFieldState extends State<_ComposeRecipientField> {
  final _focus = FocusNode(debugLabel: 'Recipient address');
  bool _edit = false;
  static final _separator = RegExp(r'[,;\n]');
  static final _compact = RegExp(r'^[^\s@<>"(),;]+@[^\s@<>"(),;]+$');

  @override
  void initState() {
    super.initState();
    _focus.addListener(_focusChanged);
  }

  void _focusChanged() {
    if (mounted) setState(() => _edit = _focus.hasFocus);
  }

  void _startEditing() {
    if (!widget.enabled) return;
    setState(() => _edit = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.enabled) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _focus.removeListener(_focusChanged);
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final textColor = PebbleColors.text.resolveFrom(context);
    final muted = PebbleColors.textSecondary.resolveFrom(context);
    final rail = PebbleTouch.wash(
      context,
      PebbleColors.accent.resolveFrom(context),
      .09,
    );
    final picker = widget.zh ? '联系人' : 'Contacts';
    return Row(
      children: [
        Expanded(
          child: ValueListenableBuilder<TextEditingValue>(
            valueListenable: widget.controller,
            builder: (context, value, _) {
              final pieces = value.text.split(_separator);
              final addresses = pieces.map((v) => v.trim()).toList();
              final chips =
                  !_edit &&
                  !_focus.hasFocus &&
                  value.text.isNotEmpty &&
                  addresses.every(_compact.hasMatch);
              if (!chips) {
                return Semantics(
                  label: widget.label,
                  child: CupertinoTextField(
                    key: ValueKey(widget.fieldId),
                    focusNode: _focus,
                    autofocus: widget.focusEmptyDraft,
                    controller: widget.controller,
                    enabled: widget.enabled,
                    keyboardType: TextInputType.emailAddress,
                    textInputAction: TextInputAction.next,
                    autocorrect: false,
                    enableSuggestions: false,
                    placeholder: widget.fieldId == 'compose-to'
                        ? (widget.zh
                              ? '输入邮箱，多个地址用逗号分隔'
                              : 'Add addresses, separated by commas')
                        : null,
                    placeholderStyle: TextStyle(fontSize: 13, color: muted),
                    padding: EdgeInsets.symmetric(
                      vertical: widget.touch ? 13 : 10,
                    ),
                    decoration: const BoxDecoration(),
                    style: TextStyle(color: textColor, fontSize: widget.touch ? 16 : 14),
                  ),
                );
              }
              return Align(
                alignment: AlignmentDirectional.centerStart,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Wrap(
                    spacing: 5,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      for (var i = 0; i < addresses.length; i++)
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: rail,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: CupertinoButton(
                                  key: ValueKey('${widget.fieldId}-chip-$i'),
                                  minimumSize: Size(0, widget.touch ? 44 : 30),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  foregroundColor: textColor,
                                  onPressed: widget.enabled
                                      ? _startEditing
                                      : null,
                                  child: Text(
                                    addresses[i],
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textDirection: TextDirection.ltr,
                                    style: const TextStyle(fontSize: 13),
                                  ),
                                ),
                              ),
                              if (widget.enabled)
                                CupertinoButton(
                                  key: ValueKey('${widget.fieldId}-remove-$i'),
                                  minimumSize: Size(
                                    widget.touch ? 44 : 26,
                                    widget.touch ? 44 : 30,
                                  ),
                                  padding: EdgeInsets.zero,
                                  foregroundColor: muted,
                                  onPressed: () {
                                    final updated = [...addresses]..removeAt(i);
                                    widget.controller.text = updated.join(', ');
                                    if (updated.isEmpty) _startEditing();
                                  },
                                  child: Semantics(
                                    label: widget.zh
                                        ? '移除 ${addresses[i]}'
                                        : 'Remove ${addresses[i]}',
                                    child: const Icon(
                                      CupertinoIcons.xmark,
                                      size: 10,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      if (widget.enabled)
                        CupertinoButton(
                          key: ValueKey('${widget.fieldId}-edit'),
                          minimumSize: Size(
                            widget.touch ? 44 : 29,
                            widget.touch ? 44 : 29,
                          ),
                          padding: EdgeInsets.zero,
                          foregroundColor: muted,
                          onPressed: _startEditing,
                          child: Semantics(
                            label: widget.zh
                                ? '编辑${widget.label}'
                                : 'Edit ${widget.label}',
                            child: const Icon(CupertinoIcons.plus, size: 14),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        CupertinoButton(
          key: ValueKey('${widget.fieldId}-picker'),
          minimumSize: Size(widget.touch ? 44 : 34, widget.touch ? 44 : 34),
          padding: const EdgeInsets.symmetric(horizontal: 6),
          foregroundColor: muted,
          onPressed: widget.canPick ? widget.choose : null,
          child: Semantics(
            label: '${widget.label}: $picker',
            child: ExcludeSemantics(
              child: widget.touch
                  ? const Icon(
                      CupertinoIcons.person_crop_circle_badge_plus,
                      size: 21,
                    )
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          CupertinoIcons.person_crop_circle_badge_plus,
                          size: 15,
                        ),
                        const SizedBox(width: 5),
                        Text(picker, style: const TextStyle(fontSize: 12)),
                      ],
                    ),
            ),
          ),
        ),
      ],
    );
  }
}
