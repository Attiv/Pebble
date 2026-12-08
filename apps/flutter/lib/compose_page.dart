import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show listEquals;

import 'attachment_export.dart';
import 'compose_tools_page.dart';
import 'compose_body_editor.dart';
import 'recipient_picker.dart';
import 'document_files.dart';
import 'assistant_page.dart';
import 'mail_actions.dart';
import 'pebble_tokens.dart';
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
    this.initial = emptyComposeDraft,
    this.intent,
  });

  final String directory;
  final AccountSummary account;
  final ProfileMailActions actions;
  final ComposeDraft initial;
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
  final _undoFocus = FocusNode(debugLabel: 'Compose undo send');
  final _temporary = <String>{};
  var _busy = false;
  var _invalid = false;
  var _allowPop = false;
  var _confirming = false;
  String? _error;
  DeliveryStatus? _delivery;
  bool _savedNotice = false;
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
      inReplyTo: widget.initial.inReplyTo,
      attachmentIds: _files.map((f) => f.id).toList(),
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
          ...snapshot.take(6),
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
        content: Text(
          '${widget.account.email}\n${_to.text}\n${_subject.text}\n\n'
          '${zh ? '确认后有 $_sendUndoSeconds 秒时间可以撤销发送。' : 'You can undo for $_sendUndoSeconds seconds after confirming.'}',
        ),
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
        _saved = _state;
      });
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
    Widget field(
      String id,
      String label,
      TextEditingController controller, {
      bool email = false,
      bool subject = false,
      bool last = false,
      String? placeholder,
    }) => Container(
      decoration: BoxDecoration(
        border: last
            ? null
            : Border(
                bottom: BorderSide(
                  color: PebbleColors.border.resolveFrom(context),
                  width: 0.5,
                ),
              ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 64,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 14,
                color: PebbleColors.textSecondary.resolveFrom(context),
              ),
            ),
          ),
          Expanded(
            child: Semantics(
              label: label,
              child: CupertinoTextField(
                key: ValueKey(id),
                controller: controller,
                enabled: _textEditable,
                keyboardType: email
                    ? TextInputType.emailAddress
                    : TextInputType.text,
                maxLines: 1,
                autocorrect: !email,
                enableSuggestions: !email,
                placeholder: placeholder,
                placeholderStyle: TextStyle(
                  fontSize: 14,
                  color: PebbleColors.textTertiary.resolveFrom(context),
                ),
                padding: const EdgeInsets.symmetric(vertical: 11),
                decoration: const BoxDecoration(),
                style: TextStyle(
                  fontSize: subject ? 17 : 15,
                  fontWeight: subject ? FontWeight.w600 : FontWeight.w400,
                  color: PebbleColors.text.resolveFrom(context),
                ),
              ),
            ),
          ),
          if (email)
            CupertinoButton(
              key: ValueKey('$id-picker'),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              minimumSize: const Size(0, 32),
              foregroundColor: PebbleColors.accent.resolveFrom(context),
              onPressed: _editable ? () => _chooseRecipient(controller) : null,
              child: Text(
                zh ? '联系人' : 'Contacts',
                style: const TextStyle(fontSize: 13),
              ),
            ),
        ],
      ),
    );
    return Focus(
      focusNode: _undoFocus,
      onKeyEvent: (_, event) {
        if (_hasPendingSend &&
            event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          _undoSend();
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
          navigationBar: CupertinoNavigationBar(
            automaticallyImplyLeading: false,
            leading: CupertinoButton(
              padding: EdgeInsets.zero,
              foregroundColor: CupertinoColors.label.resolveFrom(context),
              onPressed: (_busy && !_preparingSend) || _confirming
                  ? null
                  : _close,
              child: Text(zh ? '关闭' : 'Close'),
            ),
            middle: Text(zh ? '写邮件' : 'Compose'),
            trailing: CupertinoButton(
              key: _hasPendingSend ? const ValueKey('undo-send') : null,
              padding: EdgeInsets.zero,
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
                  : Text(
                      zh ? '发送' : 'Send',
                      style: TextStyle(
                        color: CupertinoTheme.of(context).primaryColor,
                        fontWeight: FontWeight.w700,
                        fontSize: 17,
                      ),
                    ),
            ),
          ),
          child: SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '${zh ? '发件人' : 'From'}: ${widget.account.email}',
                        softWrap: true,
                        style: TextStyle(
                          fontSize: 13,
                          color: CupertinoColors.secondaryLabel.resolveFrom(
                            context,
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      if (_hasPendingSend)
                        Semantics(
                          liveRegion: true,
                          label: zh ? '邮件尚未发送，点击导航栏的撤销可继续编辑。' : 'The message has not been sent. Use Undo in the navigation bar to keep editing.',
                          child: ExcludeSemantics(
                            child: Text(
                              _undoSeconds == null
                                  ? zh
                                        ? '正在等待草稿保存，邮件尚未发送。'
                                        : 'Waiting for the draft to save. The message has not been sent.'
                                  : zh
                                  ? '邮件尚未发送，将于 $_undoSeconds 秒后发送。'
                                  : 'Not sent yet. Sending in $_undoSeconds seconds.',
                            ),
                          ),
                        ),
                      if (_hasPendingSend && _undoSeconds != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Container(
                            height: 3,
                            decoration: BoxDecoration(
                              color: CupertinoColors.systemFill.resolveFrom(
                                context,
                              ),
                              borderRadius: BorderRadius.circular(2),
                            ),
                            child: FractionallySizedBox(
                              alignment: AlignmentDirectional.centerStart,
                              widthFactor: _undoSeconds! / _sendUndoSeconds,
                              child: Container(
                                decoration: BoxDecoration(
                                  color: CupertinoTheme.of(
                                    context,
                                  ).primaryColor,
                                  borderRadius: BorderRadius.circular(2),
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (_sendCancelled)
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            zh
                                ? '已撤销发送，可继续编辑。'
                                : 'Send cancelled. Continue editing.',
                          ),
                        ),
                      if (_hasPendingSend || _sendCancelled)
                        const SizedBox(height: 16),
                      if (_invalid)
                        Text(
                          zh ? '编辑权限已失效，请关闭后重新打开。' : 'Editing access ended. Close and reopen this window.',
                        ),
                      if (_delivery != null)
                        Semantics(
                          liveRegion: true,
                          child: Text(switch (_delivery!) {
                            DeliveryStatus.sent =>
                              zh ? '邮件已发送。' : 'Message sent.',
                            DeliveryStatus.finalizePending =>
                              zh ? '服务器已接受邮件，本地状态正在收尾。请勿重复发送。' : 'The server accepted the message. Local status is pending; do not send again.',
                            DeliveryStatus.outcomeUnknown =>
                              zh ? '发送结果不明，已保留发件箱副本。请先核对服务器的已发送邮件，避免重复发送。' : 'Delivery is uncertain. An outbox copy is retained. Check Sent on the server before sending again.',
                          }),
                        ),
                      Container(
                        decoration: BoxDecoration(
                          color: PebbleColors.card.resolveFrom(context),
                          border: Border.all(
                            color: PebbleColors.border.resolveFrom(context),
                          ),
                          borderRadius: BorderRadius.circular(
                            PebbleRadius.card,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            field(
                              'compose-to',
                              zh ? '收件人' : 'To',
                              _to,
                              email: true,
                              placeholder: zh
                                  ? '多个地址用逗号分隔'
                                  : 'Separate addresses with commas',
                            ),
                            field(
                              'compose-cc',
                              zh ? '抄送' : 'Cc',
                              _cc,
                              email: true,
                            ),
                            field(
                              'compose-bcc',
                              zh ? '密送' : 'Bcc',
                              _bcc,
                              email: true,
                            ),
                            field(
                              'compose-subject',
                              zh ? '主题' : 'Subject',
                              _subject,
                              subject: true,
                              last: true,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),
                      if (_loadingSignature)
                        Center(
                          child: CupertinoActivityIndicator(
                            animating: ModalRoute.isCurrentOf(context) ?? true,
                          ),
                        ),
                      if (_signatureFailed)
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            zh ? '签名未能加载。可继续写信，或重试后从「模板与签名」插入。' : 'The signature could not be loaded. Continue writing or retry, then insert it from Templates & signature.',
                          ),
                        ),
                      if (_signatureFailed)
                        CupertinoButton(
                          onPressed: _editable ? _loadSignature : null,
                          child: Text(zh ? '重试加载签名' : 'Retry signature'),
                        ),
                      CupertinoButton(
                        key: const ValueKey('open-compose-tools'),
                        onPressed: _editable ? _openTools : null,
                        child: Text(zh ? '模板与签名' : 'Templates & signature'),
                      ),
                      ComposeBodyEditor(
                        controller: _body,
                        enabled: _textEditable,
                        fieldKey: 'compose-body',
                        label: zh ? '正文' : 'Message',
                      ),
                      for (final file in _files)
                        CupertinoListTile(
                          title: Text(
                            file.filename,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text('${(file.size / 1024).ceil()} KiB'),
                          trailing: CupertinoButton(
                            padding: EdgeInsets.zero,
                            onPressed: _editable
                                ? () => _removeFile(file)
                                : null,
                            child: Text(zh ? '移除' : 'Remove'),
                          ),
                        ),
                      CupertinoButton(
                        onPressed: _editable ? _attach : null,
                        child: Text(
                          zh
                              ? '添加附件（最大 25 MiB）'
                              : 'Add attachment (up to 25 MiB)',
                        ),
                      ),
                      if (_busy || _activeSave != null)
                        Center(
                          child: CupertinoActivityIndicator(
                            animating: ModalRoute.isCurrentOf(context) ?? true,
                          ),
                        ),
                      CupertinoButton(
                        key: const ValueKey('open-writing-assistant'),
                        onPressed: _editable ? _assistant : null,
                        child: Text(
                          zh ? 'AI 润色、校对、翻译与帮我写' : 'AI polish, proofread, translate and help write',
                        ),
                      ),
                      if (_error != null)
                        Semantics(
                          liveRegion: true,
                          child: Text(switch (_error!) {
                            'send' => zh ? '未发送。请检查收件人、连接和账户权限，输入已保留。' : 'Not sent. Check recipients, connection and account access. Your input is retained.',
                            'attachment' => zh ? '无法添加附件，请选择最大 25 MiB 的可读文件。' : 'Could not add the attachment. Choose a readable file up to 25 MiB.',
                            _ => zh ? '无法保存草稿，输入已保留，请重试。' : 'Could not save the draft. Your input is retained; retry.',
                          }),
                        ),
                      if (widget.actions.editingPaused) ...[
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            zh ? '正在恢复编辑权限，输入已保留。如果其他客户端正在使用此资料库，请等它结束后重试。' : 'Restoring editing access. Your input is retained. If another client is using this profile, wait for it to finish and retry.',
                          ),
                        ),
                        CupertinoButton(
                          onPressed: () async {
                            try {
                              await widget.actions.authorize(
                                expectedDirectory: widget.directory,
                              );
                            } catch (_) {}
                          },
                          child: Text(zh ? '重试恢复编辑' : 'Retry editing access'),
                        ),
                      ],
                      if (_savedNotice)
                        Semantics(
                          liveRegion: true,
                          child: Text(zh ? '草稿已保存。' : 'Draft saved.'),
                        ),
                      CupertinoButton.filled(
                        onPressed: _editable ? _save : null,
                        child: Text(zh ? '保存草稿' : 'Save draft'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
