import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;

import 'pebble_secondary.dart';
import 'mailbox_page.dart' show AdjacentMailboxMessage, MailboxMessageRow;
import 'message_html_view.dart';
import 'pebble_touch.dart';
import 'pebble_tokens.dart';
import 'profile_accounts.dart';
import 'rust_api.dart';
import 'shell_commands.dart';
import 'shortcut_bindings.dart';

typedef LoadThreads = Future<MailThreadPage> Function({
  required String profileDir,
  required String? accountId,
  required String? folderId,
  required int limit,
  required int offset,
});
typedef LoadThreadMessages = Future<MessagePage> Function({
  required String profileDir,
  required String accountId,
  required String? folderId,
  required String threadId,
  required int limit,
  required int offset,
});
typedef LoadFullThreadMessages = Future<MessagePage> Function({
  required String profileDir,
  required String accountId,
  required String threadId,
  required int limit,
  required int offset,
});
typedef LoadInlineMessageDetail = Future<MessageDetail?> Function({
  required String accountId,
  String? folderId,
  required String messageId,
  required MessagePrivacyMode privacyMode,
});

class MailThreadsPage extends StatefulWidget {
  const MailThreadsPage({
    super.key,
    required this.directory,
    required this.accountId,
    required this.folderId,
    required this.current,
    required this.isCurrent,
    required this.onOpenMessage,
    this.thread,
    this.loadThreads = listThreadsFromProfile,
    this.loadMessages = listThreadMessagesFromProfile,
    this.loadFullMessages = listFullThreadMessagesFromProfile,
    this.fullThread = false,
    this.loadInlineDetail = loadProfileMessageDetail,
    this.loadDirectory = loadProfileDirectory,
    this.onOpenMessageInList,
  });

  final String directory;
  final String? accountId;
  final String? folderId;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final ValueChanged<MessagePreview> onOpenMessage;
  final void Function(MessagePreview, AdjacentMailboxMessage)?
  onOpenMessageInList;
  final MailThread? thread;
  final LoadThreads loadThreads;
  final LoadThreadMessages loadMessages;
  final LoadFullThreadMessages loadFullMessages;
  final bool fullThread;
  final LoadInlineMessageDetail loadInlineDetail;
  final Future<String> Function() loadDirectory;

  @override
  State<MailThreadsPage> createState() => _MailThreadsPageState();
}

class _MailThreadsPageState extends State<MailThreadsPage> {
  final _keyboardFocus = FocusNode(debugLabel: 'Conversation rows');
  final _scroll = ScrollController();
  final _listStart = GlobalKey();
  final _rowKeys = <String, GlobalKey>{};
  String? _keyboardId;
  var _keyboardGeneration = 0;
  var _keyboardActive = false;
  var _opening = false;
  var _generation = 0;
  late final _identity = (
    widget.directory,
    widget.accountId,
    widget.folderId,
    widget.thread?.threadId,
    widget.current,
  );
  bool _scopeValid = true;
  bool get _current =>
      _scopeValid &&
      widget.current.value &&
      widget.isCurrent() &&
      _identity ==
          (
            widget.directory,
            widget.accountId,
            widget.folderId,
            widget.thread?.threadId,
            widget.current,
          );
  final _threads = <MailThread>[];
  final _messages = <MessagePreview>[];
  final _expandedInline = <String>{};
  final _inlineDetails = <String, MessageDetail>{};
  final _inlinePending = <String>{};
  var _inlineTouched = false;
  var _offset = 0;
  var _request = 0;
  var _loading = false;
  var _failed = false;
  var _hasMore = true;

  List<String> get _rowIds => widget.thread == null
      ? _threads.map((thread) => thread.threadId).toList()
      : _messages.map((message) => message.id).toList();

  bool get _keyboardCurrent =>
      mounted &&
      _current &&
      !_loading &&
      !_opening &&
      TickerMode.valuesOf(context).enabled &&
      desktopShortcutContextAllowed(context);

  void _focusRows() {
    final generation = _generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scheduleMicrotask(() {
        if (!_keyboardCurrent || generation != _generation) return;
        if (!_keyboardFocus.hasPrimaryFocus) _keyboardFocus.requestFocus();
        final id = _keyboardId;
        if (id != null) unawaited(_revealRow(id));
      });
    });
  }

  Future<void> _revealRow(String id) {
    final generation = ++_keyboardGeneration;
    return revealLoadedMailRow(
      id: id,
      ids: _rowIds,
      rowKeys: _rowKeys,
      listStart: _listStart,
      scroll: _scroll,
      isCurrent: () =>
          _keyboardCurrent &&
          _keyboardFocus.hasPrimaryFocus &&
          generation == _keyboardGeneration &&
          id == _keyboardId,
    );
  }

  KeyEventResult _rowKey(KeyEvent event) {
    if (!desktopKeyEventAllowed(context, event)) return KeyEventResult.ignored;
    bool matches(MailShortcut action) =>
        mailShortcutAccepts(context, action, event, includeRepeats: false);
    if (shortcutAccepts('Escape', event) || matches(MailShortcut.close)) {
      unawaited(Navigator.of(context).maybePop());
      return KeyEventResult.handled;
    }
    if (!_keyboardCurrent) return KeyEventResult.ignored;
    final next = matches(MailShortcut.next);
    final previous = matches(MailShortcut.previous);
    final open = matches(MailShortcut.open);
    if (!next && !previous && !open) return KeyEventResult.ignored;
    final focusedRow = FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<MailboxMessageRow>();
    if (open && !_keyboardFocus.hasPrimaryFocus && focusedRow == null) {
      return KeyEventResult.ignored;
    }
    final ids = _rowIds;
    if (ids.isEmpty) return KeyEventResult.ignored;
    final current = ids.indexOf(focusedRow?.message.id ?? _keyboardId ?? '');
    final index = current < 0
        ? 0
        : (current +
                  (next
                      ? 1
                      : previous
                      ? -1
                      : 0))
              .clamp(0, ids.length - 1)
              .toInt();
    if (open) {
      if (widget.thread == null) {
        _open(_threads[index]);
      } else {
        _openMessage(_messages[index]);
      }
    } else {
      setState(() => _keyboardId = ids[index]);
      _keyboardFocus.requestFocus();
      unawaited(_revealRow(ids[index]));
    }
    return KeyEventResult.handled;
  }

  void _beginOpen(String id, VoidCallback open) {
    if (!mounted ||
        !_current ||
        _loading ||
        _opening ||
        ModalRoute.of(context)?.isCurrent != true ||
        (WidgetsBinding.instance.lifecycleState != null &&
            WidgetsBinding.instance.lifecycleState !=
                AppLifecycleState.resumed)) {
      return;
    }
    _keyboardGeneration++;
    _opening = true;
    setState(() => _keyboardId = id);
    if (desktopCommandsSupported) _keyboardFocus.requestFocus();
    try {
      open();
    } finally {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _opening = false;
      });
    }
  }

  void _toggleInline(MessagePreview message) {
    if (!mounted || !_current) return;
    _inlineTouched = true;
    setState(() {
      if (!_expandedInline.remove(message.id)) {
        _expandedInline.add(message.id);
      }
    });
    if (_expandedInline.contains(message.id)) unawaited(_loadInline(message));
  }

  Future<void> _loadInline(MessagePreview message) async {
    final accountId = widget.accountId;
    if (accountId == null ||
        message.accountId != accountId ||
        message.readerFolderId == null ||
        _inlineDetails.containsKey(message.id) ||
        !_inlinePending.add(message.id)) {
      return;
    }
    final generation = _generation;
    try {
      final detail = await widget.loadInlineDetail(
        accountId: accountId,
        folderId: message.readerFolderId,
        messageId: message.id,
        privacyMode: MessagePrivacyMode.strict,
      );
      if (!mounted || !_current || generation != _generation) return;
      setState(() {
        _inlinePending.remove(message.id);
        if (detail != null) _inlineDetails[message.id] = detail;
      });
    } catch (_) {
      if (!mounted || !_current || generation != _generation) return;
      setState(() => _inlinePending.remove(message.id));
    }
  }

  Widget _inlineBody(MessagePreview message, bool zh) {
    if (_inlinePending.contains(message.id)) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: Center(child: CupertinoActivityIndicator()),
      );
    }
    final detail = _inlineDetails[message.id];
    if (detail == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: CupertinoButton(
          key: ValueKey('thread-inline-retry-${message.id}'),
          padding: EdgeInsets.zero,
          onPressed: () => unawaited(_loadInline(message)),
          child: Text(
            zh ? '正文未加载，点按重试。' : 'Message did not load. Tap to retry.',
          ),
        ),
      );
    }
    return SizedBox(
      height: 320,
      child: MessageHtmlView(
        key: ValueKey('thread-inline-body-${message.id}'),
        sanitizedHtml: detail.bodyHtml,
      ),
    );
  }

  void _openMessage(MessagePreview message) {
    if (message.accountId != widget.accountId ||
        message.readerFolderId == null) {
      return;
    }
    _beginOpen(message.id, () {
      final open = desktopCommandsSupported ? widget.onOpenMessageInList : null;
      if (open == null) {
        widget.onOpenMessage(message);
        return;
      }
      final messages = List<MessagePreview>.of(_messages);
      final generation = _generation;
      open(message, (current, offset) {
        if (!mounted ||
            !_current ||
            generation != _generation ||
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
        if (target.accountId != widget.accountId ||
            target.readerFolderId == null) {
          return null;
        }
        setState(() => _keyboardId = target.id);
        return (message: target, folderId: target.readerFolderId);
      });
    });
  }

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
  void didUpdateWidget(MailThreadsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.loadThreads != oldWidget.loadThreads ||
        widget.loadMessages != oldWidget.loadMessages ||
        widget.loadFullMessages != oldWidget.loadFullMessages ||
        widget.loadInlineDetail != oldWidget.loadInlineDetail ||
        widget.loadDirectory != oldWidget.loadDirectory) {
      _reset();
      if (_current) unawaited(_load());
    } else if (widget.onOpenMessage != oldWidget.onOpenMessage ||
        widget.onOpenMessageInList != oldWidget.onOpenMessageInList) {
      _generation++;
      _keyboardGeneration++;
    }
  }

  @override
  void dispose() {
    _request++;
    _keyboardGeneration++;
    _keyboardFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loading || !_hasMore || !_current) return;
    final request = ++_request;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final initialDirectory = await widget.loadDirectory();
      if (!mounted || request != _request || !_current) return;
      if (initialDirectory != widget.directory) {
        _scopeValid = false;
        return;
      }
      if (!mounted || request != _request || !_current) return;
      final thread = widget.thread;
      if (thread == null) {
        final page = await widget.loadThreads(
          profileDir: widget.directory,
          accountId: widget.accountId,
          folderId: widget.folderId,
          limit: 50,
          offset: _offset,
        );
        if (!mounted || request != _request || !_current) return;
        if (page.accountId != widget.accountId ||
            page.folderId != widget.folderId ||
            (widget.accountId != null &&
                page.threads.any(
                  (thread) => thread.accountId != widget.accountId,
                )) ||
            (page.hasMore && page.threads.isEmpty)) {
          throw StateError('Conversation scope changed');
        }
        final directory = await widget.loadDirectory();
        if (!mounted || request != _request || !_current) return;
        if (directory != widget.directory) {
          _scopeValid = false;
          return;
        }
        if (!mounted || request != _request || !_current) return;
        final ids = _threads.map((thread) => thread.threadId).toSet();
        setState(() {
          _offset += page.threads.length;
          _threads.addAll(
            page.threads.where((thread) => ids.add(thread.threadId)),
          );
          _hasMore = page.hasMore;
        });
      } else {
        final accountId = widget.accountId;
        if (accountId == null || thread.accountId != accountId) {
          throw StateError('Conversation scope changed');
        }
        final page = widget.fullThread
            ? await widget.loadFullMessages(
                profileDir: widget.directory,
                accountId: accountId,
                threadId: thread.threadId,
                limit: 50,
                offset: _offset,
              )
            : await widget.loadMessages(
                profileDir: widget.directory,
                accountId: accountId,
                folderId: widget.folderId,
                threadId: thread.threadId,
                limit: 50,
                offset: _offset,
              );
        if (!mounted || request != _request || !_current) return;
        if (page.messages.any(
              (message) =>
                  message.accountId != widget.accountId ||
                  message.readerFolderId == null,
            ) ||
            (page.hasMore && page.messages.isEmpty)) {
          throw StateError('Conversation scope changed');
        }
        final directory = await widget.loadDirectory();
        if (!mounted || request != _request || !_current) return;
        if (directory != widget.directory) {
          _scopeValid = false;
          return;
        }
        if (!mounted || request != _request || !_current) return;
        final ids = _messages.map((message) => message.id).toSet();
        setState(() {
          _offset += page.messages.length;
          _messages.addAll(
            page.messages.where((message) => ids.add(message.id)),
          );
          _hasMore = page.hasMore;
        });
        if (!_inlineTouched && _messages.isNotEmpty) {
          // Like the legacy thread view, the latest message starts
          // expanded; earlier messages stay collapsed until chosen.
          final latest = _messages.last;
          setState(() => _expandedInline.add(latest.id));
          unawaited(_loadInline(latest));
        }
      }
    } catch (_) {
      if (mounted && request == _request && _current) {
        setState(() => _failed = true);
      }
    } finally {
      if (mounted && request == _request) {
        setState(() => _loading = false);
        _focusRows();
      }
    }
  }

  void _reset() {
    _generation++;
    _keyboardGeneration++;
    _keyboardId = null;
    _rowKeys.clear();
    _request++;
    _offset = 0;
    _threads.clear();
    _messages.clear();
    _expandedInline.clear();
    _inlineDetails.clear();
    _inlinePending.clear();
    _inlineTouched = false;
    _hasMore = true;
    _loading = false;
    _failed = false;
  }

  void _refresh() {
    if (_loading || !_current) return;
    setState(_reset);
    unawaited(_load());
  }

  void _open(MailThread thread) {
    final scopedAccount = widget.accountId;
    if (scopedAccount != null && thread.accountId != scopedAccount) return;
    final generation = _generation;
    _beginOpen(thread.threadId, () {
      Navigator.of(context, rootNavigator: true).push<void>(
        CupertinoPageRoute(
          builder: (_) => MailThreadsPage(
            directory: widget.directory,
            accountId: thread.accountId,
            folderId: scopedAccount == null ? null : widget.folderId,
            current: widget.current,
            isCurrent: () => mounted && _current && generation == _generation,
            onOpenMessage: widget.onOpenMessage,
            onOpenMessageInList: widget.onOpenMessageInList,
            thread: thread,
            loadThreads: widget.loadThreads,
            loadMessages: widget.loadMessages,
            loadFullMessages: widget.loadFullMessages,
            fullThread: scopedAccount == null,
            loadInlineDetail: widget.loadInlineDetail,
            loadDirectory: widget.loadDirectory,
          ),
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = CupertinoColors.label.resolveFrom(context);
    return ValueListenableBuilder<bool>(
      valueListenable: widget.current,
      builder: (context, valid, _) {
        final current = valid && _current;
        return Focus(
          focusNode: _keyboardFocus,
          autofocus: desktopCommandsSupported,
          onKeyEvent: (_, event) => _rowKey(event),
          onFocusChange: (focused) {
            if (!focused) _keyboardGeneration++;
          },
          child: PebbleWorkspacePage(
      area: PebbleArea.mail,
            navigationBar: CupertinoNavigationBar(
              middle: Text(
                widget.thread?.subject ?? (zh ? '邮件会话' : 'Conversations'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: CupertinoButton(
                key: const ValueKey('refresh-mail-threads'),
                padding: EdgeInsets.zero,
                foregroundColor: ink,
                onPressed: current && !_loading ? _refresh : null,
                child: Text(zh ? '刷新' : 'Refresh'),
              ),
            ),
            child: SafeArea(
              child: current
                  ? NotificationListener<UserScrollNotification>(
                      onNotification: (notification) {
                        if (notification.direction != ScrollDirection.idle) {
                          _keyboardGeneration++;
                        }
                        return false;
                      },
                      child: CustomScrollView(
                        controller: _scroll,
                        slivers: [
                const SliverToBoxAdapter(child: PebbleRouteIntro('按照对话浏览相关邮件。', 'Browse related messages as a conversation.', inset: true)),
                          SliverToBoxAdapter(child: SizedBox(key: _listStart)),
                          if (widget.thread == null)
                            SliverList.builder(
                              itemCount: _threads.length,
                              itemBuilder: (context, index) {
                                final thread = _threads[index];
                                final selected =
                                    desktopCommandsSupported &&
                                    _keyboardId == thread.threadId;
                                return SizedBox(
                                  key: _rowKeys.putIfAbsent(
                                    thread.threadId,
                                    () => GlobalKey(),
                                  ),
                                  child: MergeSemantics(
                                    child: Semantics(
                                      selected: selected ? true : null,
                                      liveRegion: selected,
                                      child: ColoredBox(
                                        color: selected
                                            ? PebbleColors.sidebarActive
                                                  .resolveFrom(context)
                                            : CupertinoColors.transparent,
                                        child: CupertinoButton(
                                          key: ValueKey(
                                            'thread-${thread.threadId}',
                                          ),
                                          foregroundColor: ink,
                                          padding: const EdgeInsets.fromLTRB(
                                            20,
                                            10,
                                            20,
                                            10,
                                          ),
                                          alignment:
                                              AlignmentDirectional.centerStart,
                                          onPressed: () => _open(thread),
                                          onFocusChange: (focused) {
                                            if (focused &&
                                                mounted &&
                                                _current &&
                                                desktopCommandsSupported) {
                                              setState(
                                                () => _keyboardId =
                                                    thread.threadId,
                                              );
                                            }
                                          },
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.stretch,
                                            children: [
                                              Text(
                                                thread.subject.isEmpty
                                                    ? (zh
                                                          ? '（无主题）'
                                                          : '(No subject)')
                                                    : thread.subject,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: PebbleTouch.enabled ? 16 : PebbleType.body,
                                                  fontWeight:
                                                      thread.unreadCount > 0
                                                      ? FontWeight.w600
                                                      : FontWeight.normal,
                                                ),
                                              ),
                                              const SizedBox(height: 3),
                                              Text(
                                                thread.participants.join(', '),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: PebbleTouch.enabled ? 14 : PebbleType.snippet,
                                                ),
                                              ),
                                              Text(
                                                thread.snippet,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  color: CupertinoColors
                                                      .secondaryLabel
                                                      .resolveFrom(context),
                                                ),
                                              ),
                                              const SizedBox(height: 6),
                                              Wrap(
                                                spacing: 10,
                                                runSpacing: 6,
                                                children: [
                                                  Text(
                                                    zh
                                                        ? '${thread.messageCount} 封邮件 · ${thread.unreadCount} 封未读'
                                                        : '${thread.messageCount} messages · ${thread.unreadCount} unread',
                                                    style: TextStyle(
                                                      fontSize:
                                                          PebbleType.caption,
                                                      color: PebbleColors
                                                          .textSecondary
                                                          .resolveFrom(context),
                                                    ),
                                                  ),
                                                  if (thread.isStarred)
                                                    Icon(
                                                      CupertinoIcons.star_fill,
                                                      size: 18,
                                                      semanticLabel: zh
                                                          ? '含星标邮件'
                                                          : 'Contains starred mail',
                                                    ),
                                                  if (thread.hasAttachments)
                                                    Icon(
                                                      CupertinoIcons.paperclip,
                                                      size: 18,
                                                      semanticLabel: zh
                                                          ? '含附件'
                                                          : 'Contains attachments',
                                                    ),
                                                ],
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                );
                              },
                            )
                          else
                            SliverList.builder(
                              itemCount: _messages.length,
                              itemBuilder: (context, index) {
                                final message = _messages[index];
                                final expanded = _expandedInline.contains(
                                  message.id,
                                );
                                return SizedBox(
                                  key: _rowKeys.putIfAbsent(
                                    message.id,
                                    () => GlobalKey(),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      MailboxMessageRow(
                                        key: ValueKey(
                                          'thread-message-${message.id}',
                                        ),
                                        message: message,
                                        chinese: zh,
                                        keyboardSelected:
                                            desktopCommandsSupported &&
                                            _keyboardId == message.id,
                                        onFocusChange: (focused) {
                                          if (focused &&
                                              mounted &&
                                              _current &&
                                              desktopCommandsSupported) {
                                            setState(
                                              () => _keyboardId = message.id,
                                            );
                                          }
                                        },
                                        onPressed: () => _openMessage(message),
                                      ),
                                      CupertinoButton(
                                        key: ValueKey(
                                          'thread-inline-${message.id}',
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 16,
                                          vertical: 6,
                                        ),
                                        alignment:
                                            AlignmentDirectional.centerStart,
                                        onPressed: () => _toggleInline(message),
                                        child: Text(
                                          expanded
                                              ? (zh ? '收起正文' : 'Hide message')
                                              : (zh ? '展开正文' : 'Show message'),
                                        ),
                                      ),
                                      if (expanded) _inlineBody(message, zh),
                                    ],
                                  ),
                                );
                              },
                            ),
                          SliverToBoxAdapter(
                            child: Padding(
                              padding: const EdgeInsets.all(20),
                              child: Column(
                                children: [
                                  if (_failed)
                                    Semantics(
                                      liveRegion: true,
                                      child: Text(
                                        zh ? '无法读取会话，请重试。' : 'Could not read conversations. Please retry.',
                                      ),
                                    ),
                                  if (_loading)
                                    CupertinoActivityIndicator(
                                      animating:
                                          ModalRoute.isCurrentOf(context) ??
                                          true,
                                    )
                                  else if (_hasMore || _failed)
                                    CupertinoButton(
                                      key: const ValueKey('load-more-threads'),
                                      foregroundColor: ink,
                                      onPressed: _load,
                                      child: Text(
                                        _failed
                                            ? (zh ? '重试' : 'Retry')
                                            : (zh ? '加载更多' : 'Load more'),
                                      ),
                                    ),
                                  if (!_loading &&
                                      !_failed &&
                                      _threads.isEmpty &&
                                      _messages.isEmpty)
                                    Text(
                                      zh ? '此文件夹没有可用会话。' : 'No conversations are available in this folder.',
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  : Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text(
                          zh ? '原邮箱范围已变化，请返回后重新打开。' : 'The original mailbox scope changed. Go back and reopen.',
                        ),
                      ),
                    ),
            ),
          ),
        );
      },
    );
  }
}
