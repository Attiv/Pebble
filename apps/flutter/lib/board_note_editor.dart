import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'mail_actions.dart';
import 'board_note_import.dart';

class BoardNoteEditor extends StatefulWidget {
  const BoardNoteEditor({
    super.key,
    required this.directory,
    required this.accountId,
    required this.folderId,
    required this.messageId,
    required this.subject,
    required this.current,
    required this.isCurrent,
    required this.actions,
    this.readLegacyNote = readLegacyBoardNote,
  });

  final String directory;
  final String accountId;
  final String folderId;
  final String messageId;
  final String subject;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final ProfileMailActions actions;
  final Future<String?> Function(String messageId) readLegacyNote;

  @override
  State<BoardNoteEditor> createState() => _BoardNoteEditorState();
}

class _BoardNoteEditorState extends State<BoardNoteEditor> {
  final _note = TextEditingController();
  String? _initial;
  var _loading = false;
  var _saving = false;
  var _loadError = false;
  var _saveError = false;
  var _invalid = false;
  var _closed = false;
  var _confirming = false;
  var _pasting = false;
  String? _pasteStatus;
  var _importing = false;
  String? _importStatus;
  bool get _current =>
      !_invalid &&
      !_closed &&
      widget.current.value &&
      widget.isCurrent() &&
      widget.actions.authorized;
  bool get _dirty => _initial != null && _note.text != _initial;

  @override
  void initState() {
    super.initState();
    widget.current.addListener(_invalidateIfNeeded);
    widget.actions.addListener(_invalidateIfNeeded);
    _load();
  }

  void _invalidateIfNeeded() {
    if (_invalid || _current) {
      return;
    }
    setState(() {
      _invalid = true;
      _initial = null;
      _pasteStatus = null;
      _importStatus = null;
      _note.clear();
    });
  }

  @override
  void dispose() {
    widget.current.removeListener(_invalidateIfNeeded);
    widget.actions.removeListener(_invalidateIfNeeded);
    _note.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!mounted || _loading || _saving || _importing || !_current) {
      return;
    }
    setState(() {
      _loading = true;
      _loadError = false;
    });
    try {
      final note = await widget.actions.getBoardNote(
        profileDirectory: widget.directory,
        accountId: widget.accountId,
        folderId: widget.folderId,
        messageId: widget.messageId,
      );
      if (!mounted || !_current) {
        return;
      }
      _initial = note ?? '';
      _note.text = _initial!;
    } catch (_) {
      if (mounted && _current) {
        setState(() => _loadError = true);
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _pasteCopiedText() async {
    if (!mounted ||
        !_current ||
        _loading ||
        _saving ||
        _confirming ||
        _pasting ||
        _importing ||
        _initial == null) {
      return;
    }
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    setState(() {
      _pasting = true;
      _pasteStatus = null;
    });
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!mounted || !_current || _confirming) return;
      final text = data?.text;
      if (text == null || text.trim().isEmpty) {
        setState(
          () => _pasteStatus = zh ? '剪贴板中没有文字。' : 'No text on the clipboard.',
        );
        return;
      }
      final existing = _note.text;
      final combined = existing.isEmpty ? text : '$existing\n\n$text';
      _note.value = TextEditingValue(
        text: combined,
        selection: TextSelection.collapsed(offset: combined.length),
      );
      setState(() {
        _saveError = false;
        _importStatus = null;
        _pasteStatus = zh
            ? '已追加文字，保存后才会写入备注。'
            : 'Text appended. Save to update the note.';
      });
    } catch (_) {
      if (mounted && _current) {
        setState(
          () => _pasteStatus = zh
              ? '无法读取剪贴板，请重试。'
              : 'Could not read the clipboard. Please retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _pasting = false);
    }
  }

  Future<void> _cancel() async {
    if (!mounted || _closed || _saving || _confirming) {
      return;
    }
    _confirming = true;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    try {
      if (_dirty && _current) {
        final discard = await showCupertinoDialog<bool>(
          context: context,
          builder: (context) => CupertinoAlertDialog(
            title: Text(zh ? '放弃备注更改？' : 'Discard note changes?'),
            content: Text(
              zh ? '未保存的备注将被丢弃。' : 'Unsaved note changes will be discarded.',
            ),
            actions: [
              CupertinoDialogAction(
                textStyle: TextStyle(
                  color: CupertinoColors.label.resolveFrom(context),
                ),
                onPressed: () => Navigator.pop(context, false),
                child: Text(zh ? '继续编辑' : 'Keep editing'),
              ),
              CupertinoDialogAction(
                isDestructiveAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(zh ? '放弃更改' : 'Discard'),
              ),
            ],
          ),
        );
        if (discard != true) {
          return;
        }
      }
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        _closed = true;
        Navigator.pop(context, false);
      }
    } finally {
      _confirming = false;
    }
  }

  Future<void> _importLegacyNote() async {
    if (!mounted ||
        !_current ||
        _loading ||
        _saving ||
        _pasting ||
        _confirming ||
        _importing ||
        _initial == null ||
        _dirty) {
      return;
    }
    final source = widget;
    final originalText = _note.text;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    bool current() =>
        mounted &&
        _current &&
        source.current.value &&
        source.isCurrent() &&
        source.directory == widget.directory &&
        source.accountId == widget.accountId &&
        source.folderId == widget.folderId &&
        source.messageId == widget.messageId &&
        identical(source.actions, widget.actions) &&
        source.readLegacyNote == widget.readLegacyNote &&
        _note.text == originalText;
    setState(() {
      _importing = true;
      _importStatus = null;
    });
    try {
      final note = await source.readLegacyNote(source.messageId);
      if (!mounted || note == null || !current()) return;
      _confirming = true;
      final confirmed = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => ListenableBuilder(
          listenable: Listenable.merge([source.current, source.actions]),
          builder: (dialog, _) => CupertinoAlertDialog(
            title: Text(
              zh ? '合并此邮件的旧版备注？' : 'Merge this message’s legacy note?',
            ),
            content: Text(
              !current()
                  ? (zh
                        ? '原邮件或编辑会话已不可用，请取消。'
                        : 'The original message or editing session is unavailable. Cancel and reopen.')
                  : zh
                  ? '确认后将加密保存；已有备注优先，其他邮件不受影响。以下仅显示前 400 个字符：\n\n${String.fromCharCodes(note.runes.take(400))}'
                  : 'Confirm to save encrypted notes. Existing notes win; other messages are unchanged. First 400 characters:\n\n${String.fromCharCodes(note.runes.take(400))}',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(dialog, false),
                child: Text(zh ? '取消' : 'Cancel'),
              ),
              if (current())
                CupertinoDialogAction(
                  onPressed: () => Navigator.pop(dialog, true),
                  child: Text(zh ? '合并' : 'Merge'),
                ),
            ],
          ),
        ),
      );
      _confirming = false;
      if (confirmed != true || !current()) return;
      setState(() => _saving = true);
      await source.actions.mergeBoardNote(
        profileDirectory: source.directory,
        accountId: source.accountId,
        folderId: source.folderId,
        messageId: source.messageId,
        note: note,
        isCurrent: current,
      );
      if (mounted && current() && ModalRoute.of(context)?.isCurrent == true) {
        _closed = true;
        Navigator.pop(context, true);
      }
    } catch (_) {
      if (current()) {
        setState(
          () => _importStatus = zh
              ? '无法导入。请选择含此邮件备注的 JSON 文件（文件上限 1 MiB，备注上限 64 KiB），原内容已保留。'
              : 'Could not import. Choose JSON containing this message’s note (file up to 1 MiB; note up to 64 KiB). Existing content is kept.',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
          _importing = false;
          _confirming = false;
        });
      }
    }
  }

  Future<void> _save() async {
    if (!mounted ||
        _loading ||
        _saving ||
        _pasting ||
        _importing ||
        _confirming ||
        !_dirty ||
        !_current) {
      return;
    }
    setState(() {
      _saving = true;
      _saveError = false;
    });
    try {
      await widget.actions.setBoardNote(
        profileDirectory: widget.directory,
        accountId: widget.accountId,
        folderId: widget.folderId,
        messageId: widget.messageId,
        note: _note.text,
      );
      if (mounted && _current && ModalRoute.of(context)?.isCurrent == true) {
        _closed = true;
        Navigator.pop(context, true);
      }
    } catch (_) {
      if (mounted && _current) {
        setState(() => _saveError = true);
      }
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = CupertinoColors.label.resolveFrom(context);
    final current = _current;
    return PopScope(
      canPop: !_saving && (!_dirty || !current),
      onPopInvokedWithResult: (popped, _) {
        if (popped) {
          _closed = true;
        } else {
          _cancel();
        }
      },
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SafeArea(
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 600,
                maxHeight:
                    (MediaQuery.sizeOf(context).height -
                        MediaQuery.viewInsetsOf(context).bottom) *
                    .85,
              ),
              child: CupertinoPopupSurface(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Semantics(
                        header: true,
                        child: Text(
                          zh ? '看板备注' : 'Board note',
                          style: CupertinoTheme.of(context)
                              .textTheme
                              .navTitleTextStyle,
                        ),
                      ),
                      const SizedBox(height: 16),
                      if (!current)
                        Text(
                          zh ? '原邮件或编辑会话已不可用，请关闭后重新打开。' : 'The original message or editing session is unavailable. Close and reopen.',
                        ),
                      if (current) ...[
                        Text(widget.subject),
                        const SizedBox(height: 12),
                        Text(
                          zh ? '备注加密保存在当前资料库。清空并保存只会移除此邮件的备注，不会删除卡片或邮件。' : 'Notes are encrypted in this profile. Saving an empty note removes only this note, keeping the card and email.',
                        ),
                        const SizedBox(height: 16),
                        if (_loading)
                          Semantics(
                            liveRegion: true,
                            child: Text(zh ? '正在读取备注…' : 'Loading note…'),
                          )
                        else if (_loadError) ...[
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              zh
                                  ? '无法读取备注，请重试。'
                                  : 'Could not load the note. Please retry.',
                            ),
                          ),
                          CupertinoButton(
                            key: const ValueKey('retry-board-note'),
                            foregroundColor: ink,
                            onPressed: _load,
                            child: Text(zh ? '重试' : 'Retry'),
                          ),
                        ] else if (_initial != null) ...[
                          Semantics(
                            label: zh ? '备注内容' : 'Note text',
                            child: CupertinoTextField(
                              key: const ValueKey('board-note-text'),
                              controller: _note,
                              enabled:
                                  !_saving &&
                                  !_confirming &&
                                  !_pasting &&
                                  !_importing,
                              minLines: 4,
                              maxLines: 12,
                              keyboardType: TextInputType.multiline,
                              textInputAction: TextInputAction.newline,
                              autocorrect: false,
                              enableSuggestions: false,
                              onChanged: (_) => setState(() {
                                _saveError = false;
                                _importStatus = null;
                              }),
                            ),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            zh ? '先在邮件正文中选择并复制文字，再在这里追加。原备注会保留；只有点击时才读取剪贴板。' : 'Select and copy text in the email, then append it here. Existing notes are kept; the clipboard is read only when tapped.',
                          ),
                          CupertinoButton(
                            key: const ValueKey('paste-board-note'),
                            foregroundColor: ink,
                            onPressed:
                                !_saving &&
                                    !_confirming &&
                                    !_pasting &&
                                    !_importing
                                ? _pasteCopiedText
                                : null,
                            child: Text(zh ? '追加复制的文字' : 'Append copied text'),
                          ),
                          if (_pasteStatus != null)
                            Semantics(
                              liveRegion: true,
                              child: Text(_pasteStatus!),
                            ),
                          const SizedBox(height: 12),
                          Text(
                            zh
                                ? '选择旧版“邮件 ID → 备注”映射或 Pebble 设置备份 JSON，只合并当前邮件。已有备注优先，请先保存或放弃正在编辑的内容。'
                                : 'Choose a legacy message-ID to note JSON map or a Pebble settings backup. Only this message’s note is merged; existing notes win. Save or discard edits first.',
                          ),
                          CupertinoButton(
                            key: const ValueKey('import-legacy-board-note'),
                            foregroundColor: ink,
                            onPressed:
                                !_saving &&
                                    !_confirming &&
                                    !_pasting &&
                                    !_importing &&
                                    !_dirty
                                ? _importLegacyNote
                                : null,
                            child: Text(
                              _importing
                                  ? (zh ? '正在导入…' : 'Importing…')
                                  : (zh ? '导入旧版备注…' : 'Import legacy note…'),
                            ),
                          ),
                          if (_importStatus != null)
                            Semantics(
                              liveRegion: true,
                              child: Text(_importStatus!),
                            ),
                          if (_saveError)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                zh ? '无法保存备注。输入已保留，请重试。' : 'Could not save the note. Your text is kept; please retry.',
                              ),
                            ),
                          const SizedBox(height: 20),
                          CupertinoButton.filled(
                            key: const ValueKey('save-board-note'),
                            foregroundColor: const Color(0xff1e1e1e),
                            onPressed:
                                !_saving &&
                                    !_confirming &&
                                    !_pasting &&
                                    !_importing &&
                                    _dirty
                                ? _save
                                : null,
                            child: Text(
                              _saving
                                  ? (zh ? '正在保存…' : 'Saving…')
                                  : (zh ? '保存备注' : 'Save note'),
                            ),
                          ),
                        ],
                      ],
                      CupertinoButton(
                        key: const ValueKey('cancel-board-note'),
                        foregroundColor: ink,
                        onPressed: _saving || _confirming ? null : _cancel,
                        child: Text(
                          current
                              ? (zh ? '取消' : 'Cancel')
                              : (zh ? '关闭' : 'Close'),
                        ),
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
