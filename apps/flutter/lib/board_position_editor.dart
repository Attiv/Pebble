import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'mail_actions.dart';
import 'rust_api.dart';

class BoardPositionEditor extends StatefulWidget {
  const BoardPositionEditor({
    super.key,
    required this.directory,
    required this.message,
    required this.current,
    required this.isCurrent,
    required this.actions,
  });

  final String directory;
  final MessagePreview message;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final ProfileMailActions actions;

  @override
  State<BoardPositionEditor> createState() => _BoardPositionEditorState();
}

class _BoardPositionEditorState extends State<BoardPositionEditor> {
  final _position = TextEditingController();
  BoardCardPosition? _initial;
  var _missing = false;
  var _badValue = false;
  var _loading = false;
  var _saving = false;
  var _loadError = false;
  var _saveError = false;
  var _invalid = false;
  var _closed = false;
  var _confirming = false;
  bool get _current =>
      !_invalid &&
      !_closed &&
      widget.current.value &&
      widget.isCurrent() &&
      widget.actions.authorized;
  int? get _value => int.tryParse(_position.text.trim(), radix: 10);
  bool get _dirty => _initial != null && _value != _initial!.position;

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
      _position.clear();
    });
  }

  @override
  void dispose() {
    widget.current.removeListener(_invalidateIfNeeded);
    widget.actions.removeListener(_invalidateIfNeeded);
    _position.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!mounted || _loading || _saving || !_current) {
      return;
    }
    setState(() {
      _loading = true;
      _loadError = false;
    });
    try {
      final card = await widget.actions.getBoardPosition(
        profileDirectory: widget.directory,
        accountId: widget.message.accountId,
        folderId: widget.message.readerFolderId!,
        messageId: widget.message.id,
      );
      if (!mounted || !_current) {
        return;
      }
      _initial = card;
      _missing = card == null;
      _position.text = card?.position.toString() ?? '';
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
            title: Text(zh ? '放弃排序更改？' : 'Discard order changes?'),
            content: Text(
              zh
                  ? '未保存的排序值将被丢弃。'
                  : 'The unsaved order value will be discarded.',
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

  Future<void> _save() async {
    if (!mounted ||
        _loading ||
        _saving ||
        _confirming ||
        !_dirty ||
        !_current) {
      return;
    }
    final value = _value;
    if (value == null || value < -2147483648 || value > 2147483647) {
      setState(() => _badValue = true);
      return;
    }
    setState(() {
      _saving = true;
      _saveError = false;
      _badValue = false;
    });
    try {
      await widget.actions.updateBoardPosition(
        profileDirectory: widget.directory,
        accountId: widget.message.accountId,
        folderId: widget.message.readerFolderId!,
        messageId: widget.message.id,
        expected: _initial!,
        position: value,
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
    final columnTitle = switch (_initial?.column) {
      BoardColumn.todo => zh ? '待办' : 'To do',
      BoardColumn.waiting => zh ? '等待' : 'Waiting',
      BoardColumn.done => zh ? '完成' : 'Done',
      null => '',
    };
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
                          zh ? '卡片排序值' : 'Card order value',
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
                        Text(widget.message.subject),
                        const SizedBox(height: 12),
                        Text(
                          zh ? '较小的排序值排在前面，相同值可能并列。这不是行号；只更改此卡片，不会重新编号其他卡片。' : 'Lower order values appear first; equal values may tie. This is not a row number. Only this card changes; other cards are not renumbered.',
                        ),
                        const SizedBox(height: 16),
                        if (_loading)
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              zh ? '正在读取排序值…' : 'Loading order value…',
                            ),
                          )
                        else if (_loadError) ...[
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              zh ? '无法读取排序值，请重试。' : 'Could not load the order value. Please retry.',
                            ),
                          ),
                          CupertinoButton(
                            key: const ValueKey('retry-board-position'),
                            foregroundColor: ink,
                            onPressed: _load,
                            child: Text(zh ? '重试' : 'Retry'),
                          ),
                        ] else if (_missing)
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              zh ? '此邮件已不在看板上，请关闭后刷新。' : 'This email is no longer on the board. Close and refresh.',
                            ),
                          )
                        else if (_initial != null) ...[
                          Text('${zh ? '当前列' : 'Column'}: $columnTitle'),
                          const SizedBox(height: 12),
                          Semantics(
                            label: zh ? '排序值' : 'Order value',
                            child: CupertinoTextField(
                              key: const ValueKey('board-position-text'),
                              controller: _position,
                              enabled: !_saving && !_confirming,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    signed: true,
                                  ),
                              textInputAction: TextInputAction.done,
                              autocorrect: false,
                              enableSuggestions: false,
                              onChanged: (_) => setState(() {
                                _saveError = false;
                                _badValue = false;
                              }),
                            ),
                          ),
                          if (_badValue)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                zh ? '请输入 -2147483648 到 2147483647 之间的整数。' : 'Enter an integer from -2147483648 to 2147483647.',
                              ),
                            ),
                          if (_saveError)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                zh ? '无法保存排序值。输入已保留；若卡片已更改，请关闭后重新打开。' : 'Could not save the order value. Your input is kept. If the card changed, close and reopen.',
                              ),
                            ),
                          const SizedBox(height: 20),
                          CupertinoButton.filled(
                            key: const ValueKey('save-board-position'),
                            foregroundColor: const Color(0xff1e1e1e),
                            onPressed: !_saving && !_confirming && _dirty
                                ? _save
                                : null,
                            child: Text(
                              _saving
                                  ? (zh ? '正在保存…' : 'Saving…')
                                  : (zh ? '保存排序值' : 'Save order value'),
                            ),
                          ),
                        ],
                      ],
                      CupertinoButton(
                        key: const ValueKey('cancel-board-position'),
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
