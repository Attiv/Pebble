import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';

import 'pebble_secondary.dart';
import 'mail_actions.dart';
import 'board_note_editor.dart';
import 'board_position_editor.dart';
import 'board_reorder_editor.dart';
import 'mailbox_page.dart' show AdjacentMailboxMessage;
import 'pebble_touch.dart';
import 'pebble_tokens.dart';
import 'rust_api.dart';
import 'shell_commands.dart';
import 'shortcut_bindings.dart';

enum _BoardAction { changeCard, editNote, editPosition, reorderColumn }

typedef _BoardEdit = ({BoardColumn? column, _BoardAction action});

typedef _BoardOrderDrop = ({
  List<String> visibleIds,
  bool hasMore,
  String targetId,
  bool after,
});

typedef LoadBoardMessages = Future<MessagePage> Function({
  required String? accountId,
  required BoardColumn column,
  required int offset,
});

String _title(BoardColumn column, bool chinese) => switch (column) {
  BoardColumn.todo => chinese ? '待办' : 'To do',
  BoardColumn.waiting => chinese ? '等待' : 'Waiting',
  BoardColumn.done => chinese ? '完成' : 'Done',
};

class _BoardDrag {
  _BoardDrag(this.owner, this.message, this.column, this._inScope);
  final Object owner;
  final MessagePreview message;
  final BoardColumn column;
  final bool Function() _inScope;
  var active = false;
  KeepAliveHandle? keepAlive;
  Offset anchor = Offset.zero;
  bool get current => active && _inScope();
}

class BoardPage extends StatefulWidget {
  const BoardPage({
    super.key,
    required this.accounts,
    required this.accountId,
    required this.source,
    required this.load,
    required this.onOpenMessage,
    this.profileDirectory,
    this.actions,
    this.onOpenMessageInList,
  });

  final List<AccountSummary> accounts;
  final String? accountId;
  final Object source;
  final LoadBoardMessages load;
  final ValueChanged<MessagePreview> onOpenMessage;
  final void Function(MessagePreview, AdjacentMailboxMessage)?
  onOpenMessageInList;
  final String? profileDirectory;
  final ProfileMailActions? actions;

  @override
  State<BoardPage> createState() => _BoardPageState();
}

class _BoardPageState extends State<BoardPage> {
  var _selected = BoardColumn.todo;
  var _refresh = 0;
  var _generation = 0;
  var _working = false;
  bool? _saved;
  ValueNotifier<bool>? _selection;
  _BoardDrag? _keyboardDrag;

  bool get _keyboardInteractionAllowed =>
      mounted && !_working && _keyboardDrag?.active != true;

  void _activateColumn(BoardColumn column) {
    if (_keyboardInteractionAllowed && _selected != column) {
      setState(() => _selected = column);
    }
  }

  void _invalidateSelection() {
    _generation++;
    final selection = _selection;
    if (selection == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(_selection, selection)) selection.value = false;
    });
  }

  @override
  void didUpdateWidget(BoardPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.accountId != oldWidget.accountId ||
        widget.accounts != oldWidget.accounts ||
        widget.profileDirectory != oldWidget.profileDirectory ||
        widget.actions != oldWidget.actions ||
        widget.source != oldWidget.source ||
        widget.load != oldWidget.load) {
      _invalidateSelection();
      _saved = null;
    }
  }

  @override
  void dispose() {
    _invalidateSelection();
    super.dispose();
  }

  bool get _dragEnabled =>
      mounted &&
      !_working &&
      widget.profileDirectory != null &&
      MediaQuery.textScalerOf(context).scale(16) <= 24 &&
      !MediaQuery.disableAnimationsOf(context) &&
      !MediaQuery.accessibleNavigationOf(context);

  bool _canUseDrag(_BoardDrag drag) =>
      _dragEnabled &&
      identical(drag.owner, this) &&
      drag.current &&
      drag.message.readerFolderId != null &&
      widget.accounts.any((account) => account.id == drag.message.accountId) &&
      (widget.accountId == null || widget.accountId == drag.message.accountId);

  bool _canDrop(_BoardDrag drag, BoardColumn column) =>
      _canUseDrag(drag) && drag.column != column;

  void _drop(_BoardDrag drag, BoardColumn column) {
    if (!_canDrop(drag, column)) return;
    drag.active = false;
    _edit(drag.message, drag.column, droppedColumn: column);
  }

  void _dropOrder(_BoardDrag drag, _BoardOrderDrop order) {
    if (!_canUseDrag(drag)) return;
    drag.active = false;
    _edit(drag.message, drag.column, inlineOrder: order);
  }

  Future<void> _edit(
    MessagePreview message,
    BoardColumn column, {
    BoardColumn? droppedColumn,
    _BoardOrderDrop? inlineOrder,
  }) async {
    final directory = widget.profileDirectory;
    final folder = message.readerFolderId;
    if (_working ||
        directory == null ||
        folder == null ||
        !widget.accounts.any((a) => a.id == message.accountId)) {
      return;
    }
    final generation = _generation;
    final selection = ValueNotifier(true);
    final actions = widget.actions ?? profileMailActions;
    _selection = selection;
    bool current() =>
        mounted &&
        generation == _generation &&
        selection.value &&
        widget.accounts.any((account) => account.id == message.accountId) &&
        (widget.accountId == null || widget.accountId == message.accountId);
    if (!current()) {
      _selection = null;
      selection.dispose();
      return;
    }
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    setState(() {
      _working = true;
      _saved = null;
    });
    try {
      var selected = false;
      final _BoardEdit? edit = droppedColumn != null || inlineOrder != null
          ? (column: droppedColumn, action: _BoardAction.changeCard)
          : await showCupertinoModalPopup<_BoardEdit>(
              context: context,
              builder: (sheetContext) => ValueListenableBuilder<bool>(
                valueListenable: selection,
                builder: (context, valid, _) {
                  void finish(_BoardEdit? value) {
                    if (selected ||
                        !sheetContext.mounted ||
                        (value != null && !current()) ||
                        ModalRoute.of(sheetContext)?.isCurrent != true) {
                      return;
                    }
                    selected = true;
                    Navigator.pop(sheetContext, value);
                  }

                  return ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: 600,
                      maxHeight: MediaQuery.sizeOf(context).height * .85,
                    ),
                    child: CupertinoActionSheet(
                      title: PebbleEditorHeading(chinese ? '卡片操作' : 'Card actions',icon:CupertinoIcons.square_grid_2x2),
                      message: Text(
                        !valid
                            ? (chinese
                                  ? '邮箱已更换，请关闭后重新选择。'
                                  : 'The mailbox changed. Close and choose again.')
                            : (chinese
                                  ? '仅整理本地看板。移除卡片不会删除邮件或备注。'
                                  : 'Organizes the local board only. Removing a card does not delete its email or notes.'),
                      ),
                      actions: [
                        if (valid) ...[
                          CupertinoActionSheetAction(
                            key: const ValueKey('board-note'),
                            onPressed: () => finish((
                              column: null,
                              action: _BoardAction.editNote,
                            )),
                            child: Text(chinese ? '编辑备注' : 'Edit note'),
                          ),
                          CupertinoActionSheetAction(
                            key: const ValueKey('board-position'),
                            onPressed: () => finish((
                              column: null,
                              action: _BoardAction.editPosition,
                            )),
                            child: Text(
                              chinese ? '调整排序值' : 'Change order value',
                            ),
                          ),
                          CupertinoActionSheetAction(
                            key: const ValueKey('board-reorder'),
                            onPressed: () => finish((
                              column: column,
                              action: _BoardAction.reorderColumn,
                            )),
                            child: Text(
                              chinese ? '重新排列此列' : 'Reorder this column',
                            ),
                          ),
                          for (final target in BoardColumn.values)
                            if (target != column)
                              CupertinoActionSheetAction(
                                key: ValueKey('board-move-${target.name}'),
                                onPressed: () => finish((
                                  column: target,
                                  action: _BoardAction.changeCard,
                                )),
                                child: Text(
                                  chinese
                                      ? '移至${_title(target, true)}'
                                      : 'Move to ${_title(target, false)}',
                                ),
                              ),
                          CupertinoActionSheetAction(
                            key: const ValueKey('board-remove'),
                            isDestructiveAction: true,
                            onPressed: () => finish((
                              column: null,
                              action: _BoardAction.changeCard,
                            )),
                            child: Text(
                              chinese
                                  ? '移除卡片（不删除邮件）'
                                  : 'Remove card (keep email)',
                            ),
                          ),
                        ],
                      ],
                      cancelButton: CupertinoActionSheetAction(
                        onPressed: () => finish(null),
                        child: Text(chinese ? '取消' : 'Cancel'),
                      ),
                    ),
                  );
                },
              ),
            );
      if (!mounted || !current() || edit == null) return;
      if (!actions.authorized) {
        final allowed = await showCupertinoDialog<bool>(
          context: context,
          builder: (dialogContext) => ValueListenableBuilder<bool>(
            valueListenable: selection,
            builder: (context, valid, _) => CupertinoAlertDialog(
              title: Text(
                chinese ? '允许更改当前资料库？' : 'Allow changes to this profile?',
              ),
              content: Text(
                chinese ? '请先关闭使用同一资料库的旧客户端。此操作会开启当前资料库编辑；已保存的邮件更改也会按现有设置重试。' : 'Close the other client using this profile first. This enables profile editing and retries saved mail changes.',
              ),
              actions: [
                CupertinoDialogAction(
                  textStyle: TextStyle(
                    color: CupertinoColors.label.resolveFrom(context),
                  ),
                  onPressed: () {
                    if (dialogContext.mounted &&
                        ModalRoute.of(dialogContext)?.isCurrent == true) {
                      Navigator.pop(dialogContext, false);
                    }
                  },
                  child: Text(chinese ? '取消' : 'Cancel'),
                ),
                if (valid)
                  CupertinoDialogAction(
                    textStyle: TextStyle(
                      color: CupertinoColors.label.resolveFrom(context),
                    ),
                    onPressed: () {
                      if (dialogContext.mounted &&
                          current() &&
                          ModalRoute.of(dialogContext)?.isCurrent == true) {
                        Navigator.pop(dialogContext, true);
                      }
                    },
                    child: Text(chinese ? '允许更改' : 'Allow changes'),
                  ),
              ],
            ),
          ),
        );
        if (!current() || allowed != true) return;
      }
      if (!await actions.authorize(expectedDirectory: directory)) {
        throw StateError('Profile editing was not authorized');
      }
      if (!mounted || !current()) return;
      if (edit.action != _BoardAction.changeCard) {
        final saved = await showCupertinoModalPopup<bool>(
          context: context,
          barrierDismissible: false,
          builder: (context) => edit.action == _BoardAction.editNote
              ? BoardNoteEditor(
                  directory: directory,
                  accountId: message.accountId,
                  folderId: folder,
                  messageId: message.id,
                  subject: message.subject,
                  current: selection,
                  isCurrent: current,
                  actions: actions,
                )
              : edit.action == _BoardAction.editPosition
              ? BoardPositionEditor(
                  directory: directory,
                  message: message,
                  current: selection,
                  isCurrent: current,
                  actions: actions,
                )
              : BoardReorderEditor(
                  directory: directory,
                  accountId: widget.accountId,
                  column: column,
                  accountEmails: Map.unmodifiable({
                    for (final account in widget.accounts)
                      account.id: account.email,
                  }),
                  load: widget.load,
                  current: selection,
                  isCurrent: current,
                  actions: actions,
                ),
        );
        if (current() && saved == true) {
          setState(() {
            _saved = true;
            if (edit.action != _BoardAction.editNote) {
              _refresh++;
            }
          });
        }
        return;
      }
      if (inlineOrder != null) {
        final snapshot = await actions.getBoardReorderSnapshot(
          profileDirectory: directory,
          accountId: widget.accountId,
          column: column,
        );
        if (!current()) return;
        final ids = snapshot.cards.map((card) => card.messageId).toList();
        final visible = inlineOrder.visibleIds;
        // Validate the visible prefix, but always submit the entire column.
        if (ids.any((id) => id.isEmpty) ||
            ids.toSet().length != ids.length ||
            visible.length > ids.length ||
            inlineOrder.hasMore != (visible.length < ids.length) ||
            !Iterable.generate(visible.length)
                .every((i) => ids[i] == visible[i]) ||
            !visible.contains(message.id) ||
            !visible.contains(inlineOrder.targetId)) {
          throw StateError('The displayed board order changed');
        }
        final from = ids.indexOf(message.id);
        ids.removeAt(from);
        final to =
            ids.indexOf(inlineOrder.targetId) + (inlineOrder.after ? 1 : 0);
        if (to == from) return;
        ids.insert(to, message.id);
        await actions.reorderBoardCards(
          profileDirectory: directory,
          expected: snapshot,
          orderedIds: ids,
          isCurrent: current,
        );
      } else if (droppedColumn != null) {
        final expected = await actions.getBoardPosition(
          profileDirectory: directory,
          accountId: message.accountId,
          folderId: folder,
          messageId: message.id,
        );
        if (!current()) return;
        if (expected == null || expected.column != column) {
          throw StateError('The dragged card changed');
        }
        await actions.moveExistingBoardCard(
          profileDirectory: directory,
          accountId: message.accountId,
          folderId: folder,
          messageId: message.id,
          expected: expected,
          column: droppedColumn,
          isCurrent: current,
        );
      } else {
        await actions.updateBoardCard(
          profileDirectory: directory,
          accountId: message.accountId,
          folderId: folder,
          messageId: message.id,
          column: edit.column,
        );
      }
      if (current()) {
        setState(() {
          _saved = true;
          _refresh++;
          if (droppedColumn != null) _selected = droppedColumn;
        });
      }
    } catch (_) {
      if (current()) setState(() => _saved = false);
    } finally {
      if (identical(_selection, selection)) _selection = null;
      selection.dispose();
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    final account = widget.accounts
        .where((a) => a.id == widget.accountId)
        .firstOrNull;
    final ready =
        widget.accounts.isNotEmpty &&
        (widget.accountId == null || account != null);
    final label = CupertinoColors.label.resolveFrom(context);
    final accountEmails = {
      for (final value in widget.accounts) value.id: value.email,
    };

    Widget lane(BoardColumn column, {required bool showTitle}) => _BoardLane(
      key: ValueKey(column),
      column: column,
      source: (widget.source, widget.accountId, _refresh, _generation),
      accountId: widget.accountId,
      accountEmails: accountEmails,
      load: widget.load,
      onOpenMessage: widget.onOpenMessage,
      onOpenMessageInList: widget.onOpenMessageInList,
      canInteract: () => _keyboardInteractionAllowed,
      isActiveColumn: () => _selected == column,
      onActivate: () => _activateColumn(column),
      onDragStarted: (drag) => _keyboardDrag = drag,
      dragOwner: _dragEnabled ? this : null,
      dragGeneration: _generation,
      canReorder: (drag) => _canUseDrag(drag) && drag.column == column,
      onReorder: _dropOrder,
      onEditMessage: _working || widget.profileDirectory == null
          ? null
          : (message) => _edit(message, column),
      chinese: chinese,
      showTitle: showTitle,
    );

    Widget target(BoardColumn column, Widget child) => DragTarget<_BoardDrag>(
      key: ValueKey('board-drop-${column.name}'),
      onWillAcceptWithDetails: (details) => _canDrop(details.data, column),
      onAcceptWithDetails: (details) => _drop(details.data, column),
      builder: (context, candidates, _) => DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(
            color: candidates.isEmpty
                ? const Color(0x00000000)
                : CupertinoTheme.of(context).primaryColor,
          ),
        ),
        child: child,
      ),
    );

    return CupertinoPageScaffold(
      backgroundColor: CupertinoTheme.of(context).scaffoldBackgroundColor.a == 0 ? null : PebbleColors.sidebar.resolveFrom(context),
      navigationBar: CupertinoNavigationBar(
        middle: Text(chinese ? '看板' : 'Board'),
        backgroundColor: CupertinoTheme.of(context).barBackgroundColor,
        trailing: CupertinoButton(
          key: const ValueKey('board-refresh'),
          padding: EdgeInsets.zero,
          foregroundColor: label,
          onPressed: ready && !_working
              ? () => setState(() {
                  _saved = null;
                  _refresh++;
                })
              : null,
          child: Text(chinese ? '刷新' : 'Refresh'),
        ),
      ),
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (ready || !PebbleTouch.enabled)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text(
                ready
                    ? (account?.email ?? (chinese ? '所有邮箱' : 'All Mailboxes'))
                    : (chinese
                          ? '请在收件箱选择可用邮箱'
                          : 'Choose an available mailbox in Inbox'),
                style: TextStyle(
                  color: label,
                  fontSize: PebbleTouch.enabled ? 16 : 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (ready && _dragEnabled)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text(
                  chinese ? '长按手柄，拖到卡片上半部或下半部可前后排序；拖到另一列可移列。' : 'Hold a handle. Drop on a card’s top or bottom half to reorder, or on another column to move.',
                  style: TextStyle(
                    color: PebbleColors.textSecondary.resolveFrom(context),
                    fontSize: PebbleType.snippet,
                  ),
                ),
              ),
            if (_working || _saved != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    _working
                        ? (chinese ? '正在处理卡片操作…' : 'Card action in progress…')
                        : _saved == true
                        ? (chinese ? '看板已更新。' : 'Board updated.')
                        : (chinese
                              ? '无法更新看板。请刷新后重试。'
                              : 'Could not update the board. Refresh and retry.'),
                    style: TextStyle(
                      color: PebbleColors.textSecondary.resolveFrom(context),
                      fontSize: PebbleType.snippet,
                    ),
                  ),
                ),
              ),
            if (!ready && PebbleTouch.enabled)
              Expanded(child: Center(child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: PebbleTouchState(icon: CupertinoIcons.square_grid_2x2, title: chinese ? '还没有可用的看板' : 'Your board is waiting', detail: chinese ? '请在收件箱选择可用邮箱' : 'Choose an available mailbox in Inbox'),
              ))),
            if (ready)
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth >= 760 &&
                        MediaQuery.textScalerOf(context).scale(16) <= 24) {
                      return Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (final column in BoardColumn.values) ...[
                              if (column != BoardColumn.todo)
                                const SizedBox(width: 8),
                              Expanded(
                                child: target(
                                  column,
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 380,
                                    ),
                                    child: lane(column, showTitle: true),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      );
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                          child: CupertinoSlidingSegmentedControl<BoardColumn>(
                            groupValue: _selected,
                            children: {
                              for (final column in BoardColumn.values)
                                column: target(
                                  column,
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      minHeight: 44,
                                    ),
                                    child: Center(
                                      heightFactor: 1,
                                      child: Text(
                                        _title(column, chinese),
                                        key: ValueKey(
                                          'board-column-${column.name}',
                                        ),
                                        textAlign: TextAlign.center,
                                      ),
                                    ),
                                  ),
                                ),
                            },
                            onValueChanged: (column) {
                              if (column != null) _activateColumn(column);
                            },
                          ),
                        ),
                        Expanded(child: lane(_selected, showTitle: false)),
                      ],
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _BoardLane extends StatefulWidget {
  const _BoardLane({
    super.key,
    required this.column,
    required this.source,
    required this.accountId,
    required this.accountEmails,
    required this.load,
    required this.onOpenMessage,
    required this.onOpenMessageInList,
    required this.canInteract,
    required this.isActiveColumn,
    required this.onActivate,
    required this.onDragStarted,
    required this.onEditMessage,
    this.dragOwner,
    required this.dragGeneration,
    required this.canReorder,
    required this.onReorder,
    required this.chinese,
    required this.showTitle,
  });

  final BoardColumn column;
  final Object source;
  final String? accountId;
  final Map<String, String> accountEmails;
  final LoadBoardMessages load;
  final ValueChanged<MessagePreview> onOpenMessage;
  final void Function(MessagePreview, AdjacentMailboxMessage)?
  onOpenMessageInList;
  final bool Function() canInteract;
  final bool Function() isActiveColumn;
  final VoidCallback onActivate;
  final ValueChanged<_BoardDrag> onDragStarted;
  final ValueChanged<MessagePreview>? onEditMessage;
  final Object? dragOwner;
  final int dragGeneration;
  final bool Function(_BoardDrag) canReorder;
  final void Function(_BoardDrag, _BoardOrderDrop) onReorder;
  final bool chinese;
  final bool showTitle;

  @override
  State<_BoardLane> createState() => _BoardLaneState();
}

class _BoardLaneState extends State<_BoardLane> {
  final _keyboardFocus = FocusNode(debugLabel: 'Board column');
  final _scroll = ScrollController();
  final _listStart = GlobalKey();
  final _rowKeys = <String, GlobalKey>{};
  String? _keyboardMessageId;
  var _keyboardGeneration = 0;
  var _keyboardActive = false;
  var _openingMessage = false;
  final _messages = <MessagePreview>[];
  final _drags = <String, _BoardDrag>{};
  final _cardContexts = <String, BuildContext>{};
  EdgeDraggingAutoScroller? _edgeScroller;
  Rect? _edgeDragTarget;
  _BoardDrag? _edgeDrag;
  String? _dropTarget;
  var _dropAfter = false;

  bool get _keyboardCurrent =>
      mounted &&
      !_busy &&
      widget.canInteract() &&
      widget.isActiveColumn() &&
      TickerMode.valuesOf(context).enabled &&
      desktopShortcutContextAllowed(context);

  bool _canOpen(MessagePreview message) =>
      message.readerFolderId != null &&
      widget.accountEmails.containsKey(message.accountId) &&
      (widget.accountId == null || widget.accountId == message.accountId);

  void _focusRows() {
    final revision = _revision;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scheduleMicrotask(() {
        if (!_keyboardCurrent || revision != _revision) return;
        if (!_keyboardFocus.hasPrimaryFocus) _keyboardFocus.requestFocus();
        final id = _keyboardMessageId;
        if (id != null) unawaited(_revealRow(id));
      });
    });
  }

  Future<void> _revealRow(String id) {
    final generation = ++_keyboardGeneration;
    final revision = _revision;
    return revealLoadedMailRow(
      id: id,
      ids: _messages.map((message) => message.id).toList(),
      rowKeys: _rowKeys,
      listStart: _listStart,
      scroll: _scroll,
      isCurrent: () =>
          _keyboardCurrent &&
          _keyboardFocus.hasPrimaryFocus &&
          generation == _keyboardGeneration &&
          revision == _revision &&
          id == _keyboardMessageId,
    );
  }

  void _openMessage(MessagePreview message, int revision) {
    if (!mounted ||
        revision != _revision ||
        _busy ||
        _openingMessage ||
        !widget.canInteract() ||
        !_canOpen(message) ||
        ModalRoute.of(context)?.isCurrent != true ||
        (WidgetsBinding.instance.lifecycleState != null &&
            WidgetsBinding.instance.lifecycleState !=
                AppLifecycleState.resumed)) {
      return;
    }
    widget.onActivate();
    _keyboardGeneration++;
    _openingMessage = true;
    setState(() => _keyboardMessageId = message.id);
    try {
      final open = desktopCommandsSupported ? widget.onOpenMessageInList : null;
      if (open == null) {
        widget.onOpenMessage(message);
      } else {
        final messages = List<MessagePreview>.of(_messages);
        _keyboardFocus.requestFocus();
        open(message, (current, offset) {
          if (!mounted ||
              revision != _revision ||
              !widget.canInteract() ||
              !widget.isActiveColumn() ||
              (offset != -1 && offset != 1)) {
            return null;
          }
          final index = messages.indexWhere(
            (item) =>
                item.accountId == current.accountId && item.id == current.id,
          );
          final targetIndex = index + offset;
          if (index < 0 || targetIndex < 0 || targetIndex >= messages.length) {
            return null;
          }
          final target = messages[targetIndex];
          if (!_canOpen(target)) return null;
          setState(() => _keyboardMessageId = target.id);
          return (message: target, folderId: target.readerFolderId);
        });
      }
    } finally {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openingMessage = false;
      });
    }
  }

  KeyEventResult _rowKey(KeyEvent event) {
    if (!_keyboardCurrent || _messages.isEmpty) return KeyEventResult.ignored;
    bool matches(MailShortcut action) =>
        mailShortcutAccepts(context, action, event, includeRepeats: true);
    final next = matches(MailShortcut.next);
    final previous = matches(MailShortcut.previous);
    final open = matches(MailShortcut.open);
    if (!next && !previous && !open) return KeyEventResult.ignored;
    final focusedRow = FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<BoardCard>();
    if (open && !_keyboardFocus.hasPrimaryFocus && focusedRow == null) {
      return KeyEventResult.ignored;
    }
    if (event is KeyRepeatEvent) return KeyEventResult.handled;
    if (!desktopKeyEventAllowed(context, event)) return KeyEventResult.ignored;
    final current = _messages.indexWhere(
      (message) => message.id == (focusedRow?.message.id ?? _keyboardMessageId),
    );
    final index = current < 0
        ? 0
        : (current +
                  (next
                      ? 1
                      : previous
                      ? -1
                      : 0))
              .clamp(0, _messages.length - 1)
              .toInt();
    final message = _messages[index];
    if (open) {
      _openMessage(message, _revision);
    } else {
      setState(() => _keyboardMessageId = message.id);
      _keyboardFocus.requestFocus();
      unawaited(_revealRow(message.id));
    }
    return KeyEventResult.handled;
  }

  bool _insideLane(Offset pointer) {
    final box = context.findRenderObject()! as RenderBox;
    return (Offset.zero & box.size).contains(box.globalToLocal(pointer));
  }

  (String, bool)? _insertionAt(_BoardDrag drag, Offset pointer) {
    if (_busy ||
        !widget.canReorder(drag) ||
        !_insideLane(pointer) ||
        !_messages.every(
          (message) =>
              widget.accountEmails.containsKey(message.accountId) &&
              (widget.accountId == null ||
                  message.accountId == widget.accountId),
        )) {
      return null;
    }
    for (final message in _messages) {
      if (message.id == drag.message.id || message.readerFolderId == null) {
        continue;
      }
      final cardContext = _cardContexts[message.id];
      if (cardContext == null || !cardContext.mounted) continue;
      final box = cardContext.findRenderObject()! as RenderBox;
      if (!box.attached || !box.hasSize) continue;
      final local = box.globalToLocal(pointer);
      if ((Offset.zero & box.size).contains(local)) {
        return (message.id, local.dy >= box.size.height / 2);
      }
    }
    return null;
  }

  void _showInsertion(_BoardDrag drag, Offset pointer) {
    final target = _insertionAt(drag, pointer);
    if (_dropTarget != target?.$1 || _dropAfter != (target?.$2 ?? false)) {
      setState(() {
        _dropTarget = target?.$1;
        _dropAfter = target?.$2 ?? false;
      });
    }
  }

  void _updateEdgeScroll(
    BuildContext context,
    _BoardDrag drag,
    Offset pointer,
  ) {
    if (!mounted || !drag.current || !widget.canReorder(drag)) {
      _stopEdgeScroll(drag);
      return;
    }
    final scrollable = Scrollable.of(context);
    final viewport = scrollable.context.findRenderObject()! as RenderBox;
    final local = viewport.globalToLocal(pointer);
    if (!(Offset.zero & viewport.size).contains(local)) {
      _stopEdgeScroll(drag);
      return;
    }
    final scroller = _edgeScroller;
    if (scroller == null || scroller.scrollable != scrollable) {
      _stopEdgeScroll();
      late final EdgeDraggingAutoScroller next;
      next = EdgeDraggingAutoScroller(
        scrollable,
        velocityScalar: 20,
        onScrollViewScrolled: () {
          if (identical(_edgeScroller, next)) _continueEdgeScroll(next);
        },
      );
      _edgeScroller = next;
    }
    _edgeDrag = drag;
    _edgeDragTarget = Rect.fromCenter(center: pointer, width: 48, height: 48);
    _edgeScroller!.startAutoScrollIfNecessary(_edgeDragTarget!);
  }

  void _continueEdgeScroll(EdgeDraggingAutoScroller scroller) {
    final drag = _edgeDrag;
    final target = _edgeDragTarget;
    if (!mounted ||
        drag == null ||
        target == null ||
        !drag.current ||
        !widget.canReorder(drag)) {
      _stopEdgeScroll();
      return;
    }
    final viewport =
        scroller.scrollable.context.findRenderObject()! as RenderBox;
    final local = viewport.globalToLocal(target.center);
    if (!(Offset.zero & viewport.size).contains(local)) {
      _stopEdgeScroll(drag);
      return;
    }
    _showInsertion(drag, target.center);
    scroller.startAutoScrollIfNecessary(target);
  }

  void _stopEdgeScroll([_BoardDrag? drag]) {
    if (drag != null && !identical(_edgeDrag, drag)) return;
    _edgeScroller?.stopAutoScroll();
    _edgeScroller = null;
    _edgeDragTarget = null;
    _edgeDrag = null;
  }

  void _clearDrags() {
    _stopEdgeScroll();
    _dropTarget = null;
    for (final drag in _drags.values) {
      drag.active = false;
      drag.keepAlive?.dispose();
      drag.keepAlive = null;
    }
    _drags.clear();
  }

  @override
  void dispose() {
    _clearDrags();
    _keyboardGeneration++;
    _keyboardFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  var _revision = 0;
  var _offset = 0;
  var _busy = false;
  var _hasMore = false;
  var _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = TickerMode.valuesOf(context).enabled;
    if (active && !_keyboardActive) _focusRows();
    _keyboardActive = active;
  }

  @override
  void didUpdateWidget(_BoardLane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.dragOwner != oldWidget.dragOwner ||
        widget.dragGeneration != oldWidget.dragGeneration) {
      _clearDrags();
    }
    if (widget.source != oldWidget.source || widget.load != oldWidget.load) {
      _clearDrags();
      _revision++;
      _keyboardGeneration++;
      _keyboardMessageId = null;
      _rowKeys.clear();
      _messages.clear();
      _cardContexts.clear();
      _offset = 0;
      _hasMore = false;
      _busy = false;
      _load();
    }
  }

  Future<void> _load() async {
    if (_busy) return;
    final revision = _revision;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final page = await widget.load(
        column: widget.column,
        accountId: widget.accountId,
        offset: _offset,
      );
      if (!mounted || revision != _revision) return;
      setState(() {
        final ids = _messages.map((m) => m.id).toSet();
        _messages.addAll(page.messages.where((m) => ids.add(m.id)));
        _offset += page.messages.length;
        _hasMore = page.hasMore;
        _busy = false;
      });
      _focusRows();
    } catch (_) {
      if (!mounted || revision != _revision) return;
      setState(() {
        _failed = true;
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final chinese = widget.chinese;
    final revision = _revision;
    final ink = CupertinoColors.label.resolveFrom(context);
    final secondary = CupertinoColors.secondaryLabel.resolveFrom(context);
    final list = CustomScrollView(
      key: ValueKey('board-lane-${widget.column.name}'),
      controller: _scroll,
      primary: false,
      slivers: [
        if (widget.showTitle)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            sliver: SliverToBoxAdapter(
              child: Row(
                children: [
                  Semantics(
                    header: true,
                    child: Text(
                      _title(widget.column, chinese),
                      style: TextStyle(
                        fontSize: PebbleType.title,
                        fontWeight: FontWeight.w600,
                        color: PebbleColors.text.resolveFrom(context),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: PebbleColors.hover.resolveFrom(context),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '${_messages.length}',
                      style: TextStyle(
                        fontSize: 12,
                        color: PebbleColors.textSecondary.resolveFrom(context),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        SliverToBoxAdapter(child: SizedBox(key: _listStart)),
        SliverList.builder(
          itemCount: _messages.length,
          itemBuilder: (context, index) {
            final message = _messages[index];
            final drag =
                widget.dragOwner == null ||
                    message.readerFolderId == null ||
                    !widget.accountEmails.containsKey(message.accountId)
                ? null
                : _drags.putIfAbsent(
                    message.id,
                    () => _BoardDrag(
                      widget.dragOwner!,
                      message,
                      widget.column,
                      () =>
                          mounted &&
                          revision == _revision &&
                          widget.dragOwner != null &&
                          widget.onEditMessage != null,
                    ),
                  );
            final row = Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                  child: BoardCard(
                    key: ValueKey('board-card-${message.id}'),
                    message: message,
                    chinese: chinese,
                    keyboardSelected:
                        desktopCommandsSupported &&
                        widget.isActiveColumn() &&
                        _keyboardMessageId == message.id,
                    onFocusChange: (focused) {
                      if (focused &&
                          mounted &&
                          revision == _revision &&
                          desktopCommandsSupported &&
                          widget.canInteract()) {
                        widget.onActivate();
                        setState(() => _keyboardMessageId = message.id);
                      }
                    },
                    onPressed: _canOpen(message)
                        ? () => _openMessage(message, revision)
                        : null,
                  ),
                ),
                if (message.readerFolderId != null)
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (drag != null)
                          Semantics(
                            label:
                                '${message.subject}: ${chinese ? '排序或移列' : 'Reorder or move to another column'}',
                            hint: chinese
                                ? '长按手柄，或使用卡片操作按钮。'
                                : 'Hold the handle, or use Card actions.',
                            child: Builder(
                              builder: (dragContext) =>
                                  LongPressDraggable<_BoardDrag>(
                                    key: ValueKey('board-drag-${message.id}'),
                                    data: drag,
                                    maxSimultaneousDrags: 1,
                                    dragAnchorStrategy:
                                        (draggable, context, position) =>
                                            drag.anchor =
                                                childDragAnchorStrategy(
                                                  draggable,
                                                  context,
                                                  position,
                                                ),
                                    onDragStarted: () {
                                      drag.active = true;
                                      _keyboardGeneration++;
                                      widget.onDragStarted(drag);
                                      // Keep the source mounted while edge scrolling passes it.
                                      drag.keepAlive = KeepAliveHandle();
                                      KeepAliveNotification(drag.keepAlive!)
                                          .dispatch(dragContext);
                                    },
                                    onDragUpdate: (details) =>
                                        _updateEdgeScroll(
                                          context,
                                          drag,
                                          details.globalPosition,
                                        ),
                                    onDragEnd: (_) {
                                      drag.active = false;
                                      _stopEdgeScroll(drag);
                                      drag.keepAlive?.dispose();
                                      drag.keepAlive = null;
                                    },
                                    feedback: DefaultTextStyle(
                                      style: CupertinoTheme.of(context)
                                          .textTheme
                                          .textStyle,
                                      child: PebbleEditorSurface(
                                        child: ConstrainedBox(
                                          constraints: const BoxConstraints(
                                            maxWidth: 280,
                                          ),
                                          child: Padding(
                                            padding: const EdgeInsets.all(12),
                                            child: Text(
                                              message.subject,
                                              maxLines: 3,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    child: const SizedBox(
                                      width: 44,
                                      height: 44,
                                      child: Icon(
                                        CupertinoIcons.line_horizontal_3,
                                      ),
                                    ),
                                  ),
                            ),
                          ),
                        CupertinoButton(
                          key: ValueKey('board-actions-${message.id}'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 8,
                          ),
                          foregroundColor: ink,
                          onPressed: widget.onEditMessage == null
                              ? null
                              : () {
                                  if (mounted && revision == _revision) {
                                    widget.onEditMessage?.call(message);
                                  }
                                },
                          child: Text(
                            chinese ? '卡片操作' : 'Card actions',
                            semanticsLabel:
                                '${chinese ? '卡片操作' : 'Card actions'}: ${message.subject}',
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            );
            return SizedBox(
              key: _rowKeys.putIfAbsent(message.id, () => GlobalKey()),
              child: Builder(
                builder: (targetContext) {
                  _cardContexts[message.id] = targetContext;
                  return DecoratedBox(
                    key: ValueKey('board-order-target-${message.id}'),
                    decoration: BoxDecoration(
                      border: Border(
                        top: BorderSide(
                          color: _dropTarget == message.id && !_dropAfter
                              ? CupertinoTheme.of(context).primaryColor
                              : const Color(0x00000000),
                        ),
                        bottom: BorderSide(
                          color: _dropTarget == message.id && _dropAfter
                              ? CupertinoTheme.of(context).primaryColor
                              : const Color(0x00000000),
                        ),
                      ),
                    ),
                    child: row,
                  );
                },
              ),
            );
          },
        ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (PebbleTouch.enabled && !_busy && !_failed && _messages.isEmpty)
                  Center(child: Padding(padding: const EdgeInsets.symmetric(vertical: 28),
                    child: PebbleTouchState(icon: CupertinoIcons.rectangle_on_rectangle, title: chinese ? '此列没有卡片。' : 'No cards in this column.')))
                else if (_busy || _failed || _messages.isEmpty)
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      _busy
                          ? (chinese ? '正在读取看板…' : 'Loading board…')
                          : _failed
                          ? (chinese
                                ? '无法读取本地看板。'
                                : 'Could not read the local board.')
                          : (chinese ? '此列没有卡片。' : 'No cards in this column.'),
                      style: TextStyle(color: secondary),
                    ),
                  ),
                if (!_busy && (_hasMore || _failed))
                  CupertinoButton(
                    padding: EdgeInsets.zero,
                    foregroundColor: ink,
                    onPressed: _load,
                    child: Text(
                      _failed
                          ? (chinese ? '重试' : 'Retry')
                          : (chinese ? '加载更多' : 'Load more'),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
    // The lane stays mounted while lazy cards scroll beneath a stationary pointer.
    final content = DragTarget<_BoardDrag>(
      // Flutter enters the source target before calling onDragStarted.
      onWillAcceptWithDetails: (details) =>
          widget.dragOwner != null &&
          identical(details.data.owner, widget.dragOwner) &&
          details.data.column == widget.column,
      onMove: (details) =>
          _showInsertion(details.data, details.offset + details.data.anchor),
      onLeave: (_) {
        if (mounted && _dropTarget != null) setState(() => _dropTarget = null);
      },
      onAcceptWithDetails: (details) {
        final target = _insertionAt(
          details.data,
          details.offset + details.data.anchor,
        );
        if (target == null) return;
        widget.onReorder(details.data, (
          visibleIds: List.unmodifiable(_messages.map((m) => m.id)),
          hasMore: _hasMore,
          targetId: target.$1,
          after: target.$2,
        ));
      },
      builder: (context, _, _) => list,
    );
    return Focus(
      focusNode: _keyboardFocus,
      onKeyEvent: (_, event) => _rowKey(event),
      onFocusChange: (focused) {
        if (focused && desktopCommandsSupported && widget.canInteract()) {
          widget.onActivate();
          final id = _keyboardMessageId;
          if (_keyboardFocus.hasPrimaryFocus && id != null) {
            unawaited(_revealRow(id));
          }
        } else if (!focused) {
          _keyboardGeneration++;
        }
      },
      child: NotificationListener<UserScrollNotification>(
        onNotification: (notification) {
          if (notification.direction != ScrollDirection.idle) {
            _keyboardGeneration++;
          }
          return false;
        },
        child: content,
      ),
    );
  }
}

/// Board card in the legacy KanbanCard metrics (UI_PARITY_AUDIT.md §2.6):
/// a real card surface (radius 8, 1px border, padding 10/12) with a 13px
/// w600 single-line subject, a 12px sender and an 11px date. Keeps the
/// focus/semantics contract the lane keyboard navigation relies on.
class BoardCard extends StatelessWidget {
  const BoardCard({
    super.key,
    required this.message,
    required this.chinese,
    this.keyboardSelected = false,
    this.onFocusChange,
    this.onPressed,
  });

  final MessagePreview message;
  final bool chinese;
  final bool keyboardSelected;
  final ValueChanged<bool>? onFocusChange;
  final VoidCallback? onPressed;

  String _date(BuildContext context) {
    try {
      final seconds = message.dateSeconds.toInt();
      if (seconds < -8640000000000 || seconds > 8640000000000) return '';
      final date = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
      return CupertinoLocalizations.of(context).datePickerMediumDate(date);
    } on ArgumentError {
      return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final touch = PebbleTouch.enabled;
    final sender = message.fromName.trim().isEmpty
        ? message.fromAddress
        : message.fromName;
    final subject = message.subject.trim().isEmpty
        ? (chinese ? '（无主题）' : '(No subject)')
        : message.subject;
    return MergeSemantics(
      child: Semantics(
        selected: keyboardSelected ? true : null,
        liveRegion: keyboardSelected,
        label: message.isRead
            ? (chinese ? '已读' : 'Read')
            : (chinese ? '未读' : 'Unread'),
        child: CupertinoButton(
          padding: EdgeInsets.zero,
          foregroundColor: PebbleColors.text.resolveFrom(context),
          alignment: AlignmentDirectional.centerStart,
          onPressed: onPressed,
          onFocusChange: onFocusChange,
          child: Container(
            width: double.infinity,
            padding: EdgeInsets.symmetric(horizontal: touch ? 15 : 12, vertical: touch ? 14 : 10),
            decoration: BoxDecoration(
              color: keyboardSelected
                  ? PebbleColors.sidebarActive.resolveFrom(context)
                  : PebbleColors.card.resolveFrom(context),
              borderRadius: BorderRadius.circular(PebbleRadius.card),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(crossAxisAlignment: CrossAxisAlignment.start, children:[
                  if(!message.isRead) Padding(padding:const EdgeInsetsDirectional.only(end:8,top:6),
                    child:DecoratedBox(decoration: BoxDecoration(shape:BoxShape.circle,color:PebbleColors.accent.resolveFrom(context)),child:const SizedBox.square(dimension:7))),
                  Expanded(child: Text(
                  subject,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: touch ? 16 : PebbleType.body,
                    fontWeight: message.isRead ? FontWeight.w500 : FontWeight.w600,
                  ),
                ))]),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        sender,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: touch ? 14 : PebbleType.snippet,
                          color: secondary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _date(context),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: TextStyle(fontSize: touch ? 13 : 12, color: secondary),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
