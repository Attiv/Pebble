import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'mail_actions.dart';
import 'rust_api.dart';

class BoardReorderEditor extends StatefulWidget {
  const BoardReorderEditor({
    super.key,
    required this.directory,
    required this.accountId,
    required this.column,
    required this.accountEmails,
    required this.load,
    required this.current,
    required this.isCurrent,
    required this.actions,
  });

  final String directory;
  final String? accountId;
  final BoardColumn column;
  final Map<String, String> accountEmails;
  final Future<MessagePage> Function({
    required String? accountId,
    required BoardColumn column,
    required int offset,
  })
  load;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final ProfileMailActions actions;

  @override
  State<BoardReorderEditor> createState() => _BoardReorderEditorState();
}

class _BoardReorderEditorState extends State<BoardReorderEditor> {
  final _reorderKey = GlobalKey<SliverReorderableListState>();
  var _dragGeneration = 0;
  BoardReorderSnapshot? _snapshot;
  final _messages = <MessagePreview>[];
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
  bool get _dirty =>
      _snapshot != null &&
      !listEquals(
        _messages.map((message) => message.id).toList(),
        _snapshot!.cards.map((card) => card.messageId).toList(),
      );

  @override
  void initState() {
    super.initState();
    widget.current.addListener(_invalidateIfNeeded);
    widget.actions.addListener(_invalidateIfNeeded);
    _load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.accessibleNavigationOf(context)) {
      _cancelDrag();
    }
  }

  void _cancelDrag() {
    // A cancelled drag must not apply its captured indices after another action.
    _dragGeneration++;
    _reorderKey.currentState?.cancelReorder();
  }

  void _invalidateIfNeeded() {
    if (_invalid || _current) return;
    _cancelDrag();
    setState(() {
      _invalid = true;
      _snapshot = null;
      _messages.clear();
    });
  }

  @override
  void dispose() {
    widget.current.removeListener(_invalidateIfNeeded);
    widget.actions.removeListener(_invalidateIfNeeded);
    super.dispose();
  }

  Future<void> _load() async {
    if (!mounted || !_current || _loading || _saving) return;
    _cancelDrag();
    setState(() {
      _loading = true;
      _loadError = false;
      _snapshot = null;
      _messages.clear();
    });
    try {
      final snapshot = await widget.actions.getBoardReorderSnapshot(
        profileDirectory: widget.directory,
        accountId: widget.accountId,
        column: widget.column,
      );
      if (!mounted || !_current) return;
      final ids = snapshot.cards.map((card) => card.messageId).toList();
      if (snapshot.accountId != widget.accountId ||
          snapshot.column != widget.column ||
          ids.any((id) => id.isEmpty) ||
          ids.toSet().length != ids.length) {
        throw StateError('Invalid board snapshot');
      }
      final messages = <MessagePreview>[];
      // Every page must match the complete snapshot; a partial column cannot save.
      while (true) {
        final page = await widget.load(
          accountId: widget.accountId,
          column: widget.column,
          offset: messages.length,
        );
        if (!mounted || !_current) return;
        for (final message in page.messages) {
          if (messages.length >= ids.length ||
              message.id != ids[messages.length] ||
              !widget.accountEmails.containsKey(message.accountId) ||
              (widget.accountId != null &&
                  message.accountId != widget.accountId)) {
            throw StateError('Board previews changed');
          }
          messages.add(message);
        }
        if (!page.hasMore) {
          if (messages.length != ids.length) {
            throw StateError('Incomplete board previews');
          }
          break;
        }
        if (page.messages.isEmpty || messages.length >= ids.length) {
          throw StateError('Incomplete board previews');
        }
      }
      _snapshot = snapshot;
      _messages.addAll(messages);
    } catch (_) {
      if (mounted && _current) setState(() => _loadError = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _move(String id, int direction) {
    final from = _messages.indexWhere((message) => message.id == id);
    if (from < 0) return;
    _reorder(id, from + direction, cancelDrag: true);
  }

  void _reorder(String id, int to, {bool cancelDrag = false}) {
    if (!mounted ||
        !_current ||
        _loading ||
        _saving ||
        _confirming ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final from = _messages.indexWhere((message) => message.id == id);
    if (from < 0 || to < 0 || to >= _messages.length || from == to) return;
    if (cancelDrag) _reorderKey.currentState?.cancelReorder();
    setState(() {
      _dragGeneration++;
      final message = _messages.removeAt(from);
      _messages.insert(to, message);
      _saveError = false;
    });
  }

  Future<void> _cancel() async {
    if (!mounted || _closed || _saving || _confirming) return;
    _cancelDrag();
    setState(() => _confirming = true);
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    try {
      if (_dirty && _current) {
        final discard = await showCupertinoDialog<bool>(
          context: context,
          builder: (context) => CupertinoAlertDialog(
            title: Text(zh ? '放弃排序更改？' : 'Discard order changes?'),
            content: Text(
              zh
                  ? '未保存的列顺序将被丢弃。'
                  : 'The unsaved column order will be discarded.',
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
        if (discard != true) return;
      }
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        _closed = true;
        Navigator.pop(context, false);
      }
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _save() async {
    if (!mounted ||
        !_current ||
        _loading ||
        _saving ||
        _confirming ||
        !_dirty ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    _cancelDrag();
    setState(() {
      _saving = true;
      _saveError = false;
    });
    try {
      await widget.actions.reorderBoardCards(
        profileDirectory: widget.directory,
        expected: _snapshot!,
        orderedIds: _messages.map((message) => message.id).toList(),
        isCurrent: () => mounted && _current,
      );
      if (mounted && _current && ModalRoute.of(context)?.isCurrent == true) {
        _closed = true;
        Navigator.pop(context, true);
      }
    } catch (_) {
      if (mounted && _current) setState(() => _saveError = true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = CupertinoColors.label.resolveFrom(context);
    final current = _current;
    final title = switch (widget.column) {
      BoardColumn.todo => zh ? '待办' : 'To do',
      BoardColumn.waiting => zh ? '等待' : 'Waiting',
      BoardColumn.done => zh ? '完成' : 'Done',
    };
    final editable = current && !_loading && !_saving && !_confirming;
    final dragGeneration = _dragGeneration;
    final showDragHandles =
        !MediaQuery.disableAnimationsOf(context) &&
        !MediaQuery.accessibleNavigationOf(context) &&
        _messages.length > 1;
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
                child: CustomScrollView(
                  key: const ValueKey('board-reorder-list'),
                  shrinkWrap: true,
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
                      sliver: SliverToBoxAdapter(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Semantics(
                              header: true,
                              child: Text(
                                zh ? '重新排列此列' : 'Reorder this column',
                                style: CupertinoTheme.of(context)
                                    .textTheme
                                    .navTitleTextStyle,
                              ),
                            ),
                            const SizedBox(height: 16),
                            if (!current)
                              Text(
                                zh ? '原邮箱或编辑会话已不可用，请关闭后重新打开。' : 'The original mailbox or editing session is unavailable. Close and reopen.',
                              )
                            else ...[
                              Text(
                                '${widget.accountId == null ? (zh ? '所有邮箱' : 'All Mailboxes') : widget.accountEmails[widget.accountId]} · $title',
                              ),
                              const SizedBox(height: 12),
                              Text(
                                showDragHandles
                                    ? (zh
                                          ? '拖动手柄或使用上移、下移调整此列的全部卡片，保存后一次生效。邮件和备注不会更改。'
                                          : 'Drag the handles or move cards up or down, then save the complete column together. Emails and notes stay unchanged.')
                                    : (zh
                                          ? '使用上移、下移调整此列的全部卡片，保存后一次生效。邮件和备注不会更改。'
                                          : 'Move cards up or down, then save the complete column together. Emails and notes stay unchanged.'),
                              ),
                              const SizedBox(height: 16),
                              if (_loading || _loadError || _snapshot != null)
                                Semantics(
                                  liveRegion: true,
                                  child: Text(
                                    _loading
                                        ? (zh
                                              ? '正在读取完整列…'
                                              : 'Loading the complete column…')
                                        : _loadError
                                        ? (zh
                                              ? '无法读取完整列，请重试。'
                                              : 'Could not load the complete column. Please retry.')
                                        : (zh
                                              ? '此列共 ${_messages.length} 张卡片。'
                                              : '${_messages.length} cards in this column.'),
                                  ),
                                ),
                              if (_loadError)
                                CupertinoButton(
                                  key: const ValueKey('retry-board-reorder'),
                                  foregroundColor: ink,
                                  onPressed: _load,
                                  child: Text(zh ? '重试' : 'Retry'),
                                ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (current)
                      SliverPadding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        sliver: SliverReorderableList(
                          key: _reorderKey,
                          itemCount: _messages.length,
                          onReorderItem: (from, to) {
                            if (dragGeneration != _dragGeneration ||
                                from < 0 ||
                                from >= _messages.length) {
                              return;
                            }
                            _reorder(_messages[from].id, to);
                          },
                          proxyDecorator: (child, _, _) => ColoredBox(
                            color: CupertinoColors.systemBackground.resolveFrom(
                              context,
                            ),
                            child: child,
                          ),
                          itemBuilder: (context, index) {
                            final message = _messages[index];
                            return Column(
                              key: ValueKey('reorder-card-${message.id}'),
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                const SizedBox(height: 16),
                                Text(
                                  message.subject,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                Text(
                                  message.fromName.isEmpty
                                      ? message.fromAddress
                                      : message.fromName,
                                ),
                                if (widget.accountId == null)
                                  Text(
                                    widget.accountEmails[message.accountId]!,
                                  ),
                                Wrap(
                                  alignment: WrapAlignment.end,
                                  children: [
                                    if (showDragHandles)
                                      Semantics(
                                        label:
                                            '${message.subject}: ${zh ? '拖动排序' : 'Drag to reorder'}',
                                        hint: zh ? '也可使用上移、下移按钮。' : 'You can also use Move up and Move down.',
                                        child: ReorderableDragStartListener(
                                          key: ValueKey(
                                            'drag-reorder-${message.id}',
                                          ),
                                          index: index,
                                          enabled: editable,
                                          child: const SizedBox(
                                            width: 44,
                                            height: 44,
                                            child: Icon(
                                              CupertinoIcons.line_horizontal_3,
                                            ),
                                          ),
                                        ),
                                      ),
                                    for (final direction in [-1, 1])
                                      CupertinoButton(
                                        key: ValueKey(
                                          'reorder-${message.id}-$direction',
                                        ),
                                        foregroundColor: ink,
                                        onPressed:
                                            editable &&
                                                index + direction >= 0 &&
                                                index + direction <
                                                    _messages.length
                                            ? () => _move(message.id, direction)
                                            : null,
                                        child: Text(
                                          direction < 0
                                              ? (zh ? '上移' : 'Move up')
                                              : (zh ? '下移' : 'Move down'),
                                          semanticsLabel:
                                              '${message.subject}: ${direction < 0 ? (zh ? '上移' : 'Move up') : (zh ? '下移' : 'Move down')}',
                                        ),
                                      ),
                                  ],
                                ),
                                Container(
                                  height: 1,
                                  color: CupertinoColors.separator.resolveFrom(
                                    context,
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                      sliver: SliverToBoxAdapter(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (current && _snapshot != null) ...[
                              if (_saveError)
                                Semantics(
                                  liveRegion: true,
                                  child: Text(
                                    zh ? '无法保存列顺序。更改已保留；若列已更改，请关闭后重新打开。' : 'Could not save the column order. Changes are kept. If the column changed, close and reopen.',
                                  ),
                                ),
                              const SizedBox(height: 20),
                              CupertinoButton.filled(
                                key: const ValueKey('save-board-reorder'),
                                foregroundColor: const Color(0xff1e1e1e),
                                onPressed: editable && _dirty ? _save : null,
                                child: Text(
                                  _saving
                                      ? (zh ? '正在保存…' : 'Saving…')
                                      : (zh ? '保存列顺序' : 'Save column order'),
                                ),
                              ),
                            ],
                            CupertinoButton(
                              key: const ValueKey('cancel-board-reorder'),
                              foregroundColor: ink,
                              onPressed: _saving || _confirming
                                  ? null
                                  : _cancel,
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
