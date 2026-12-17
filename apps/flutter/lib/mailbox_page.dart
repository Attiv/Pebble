import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';

import 'pebble_secondary.dart';
import 'drafts_page.dart';
import 'rust_api.dart';
import 'mail_threads_page.dart';
import 'trash_cleanup_page.dart';
import 'mail_actions.dart';
import 'profile_editing_consent.dart';
import 'profile_accounts.dart' show FirstIosProfileRequired;
import 'account_colors.dart';
import 'shell_commands.dart';
import 'shortcut_bindings.dart';
import 'pebble_swipe_actions.dart';
import 'pebble_touch.dart';
import 'pebble_tokens.dart';
import 'pebble_toast.dart';

typedef LoadFolders = Future<List<FolderSummary>> Function(String accountId);
typedef LoadMailboxUnreadCounts = Future<MailboxUnreadCounts> Function({
  required String directory,
  required String? accountId,
});
typedef LoadMessageLabels = Future<List<MessageLabels>> Function({
  required String directory,
  required List<MailSelection> selection,
});
typedef LoadMessages = Future<MessagePage> Function({
  String? accountId,
  String? folderId,
  required int offset,
});
typedef LoadSavedMessages = Future<MessagePage> Function({
  required String? accountId,
  required int offset,
});
typedef AdjacentMailboxMessage =
    ({MessagePreview message, String? folderId})? Function(
      MessagePreview message,
      int offset,
    );

enum MailboxView { folders, starred, snoozed }

class MailboxPage extends StatefulWidget {
  const MailboxPage({
    super.key,
    required this.accounts,
    required this.selectedAccountId,
    required this.selectedFolderId,
    required this.view,
    required this.onSelectAccount,
    required this.onSelectFolder,
    required this.onSelectView,
    required this.onReload,
    required this.loadFolders,
    required this.loadMessages,
    required this.loadStarredMessages,
    required this.loadSnoozedMessages,
    required this.onOpenMessage,
    required this.locale,
    this.revision = 0,
    this.onSync,
    this.onCompose,
    this.onDrafts,
    this.syncing = false,
    this.syncSucceeded,
    this.gmailReconnect=false,
    this.syncProgress,
    this.profileDirectory,
    this.actions,
    this.loadUnreadCounts,
    this.onOpenThreadMessage,
    this.onOpenThreadMessageInList,
    this.mailtoNotice,
    this.loadMessageLabels,
    this.onOpenMessageInList,
    this.onSearchSubmit,
  });

  final AsyncSnapshot<List<AccountSummary>> accounts;
  final String? selectedAccountId;
  final String? selectedFolderId;
  final MailboxView view;
  final ValueChanged<String?> onSelectAccount;
  final ValueChanged<String?> onSelectFolder;
  final ValueChanged<MailboxView> onSelectView;
  final VoidCallback onReload;
  final LoadFolders loadFolders;
  final LoadMessages loadMessages;
  final LoadSavedMessages loadStarredMessages;
  final LoadSavedMessages loadSnoozedMessages;
  final ValueChanged<MessagePreview> onOpenMessage;
  final void Function(MessagePreview, AdjacentMailboxMessage)?
  onOpenMessageInList;
  final ValueChanged<MessagePreview>? onOpenThreadMessage;
  final void Function(MessagePreview, AdjacentMailboxMessage)?
  onOpenThreadMessageInList;
  final Locale locale;
  final int revision;
  final VoidCallback? onSync;
  final VoidCallback? onCompose;
  final VoidCallback? onDrafts;
  final bool syncing;
  final bool? syncSucceeded;
  final bool gmailReconnect;
  final MailboxSyncEvent? syncProgress;
  final String? profileDirectory;
  final ProfileMailActions? actions;
  final LoadMailboxUnreadCounts? loadUnreadCounts;
  final Widget? mailtoNotice;
  final LoadMessageLabels? loadMessageLabels;
  final ValueChanged<String>? onSearchSubmit;

  @override
  State<MailboxPage> createState() => _MailboxPageState();
}

class _MailboxPageState extends State<MailboxPage> with WidgetsBindingObserver {
  final _keyboardFocus = FocusNode(debugLabel: 'Mailbox messages');
  final _searchFieldController = TextEditingController();
  final _searchFieldFocus = FocusNode(debugLabel: 'Inbox search');
  var _searchFieldFocused = false;
  final _scroll = ScrollController();
  final _listStart = GlobalKey();
  final _rowKeys = <String, GlobalKey>{};
  String? _keyboardMessageId;
  var _keyboardGeneration = 0;
  var _keyboardActive = false;
  var _openingMessage = false;
  bool _creatingFirstProfile = false;
  bool _setupFailed = false;

  Future<void> _createFirstProfile(FirstIosProfileRequired setup) async {
    if (_creatingFirstProfile) return;
    setState(() {
      _creatingFirstProfile = true;
      _setupFailed = false;
    });
    try {
      await setup.create();
      if (mounted) widget.onReload();
    } catch (_) {
      if (mounted) {
        setState(() => _setupFailed = true);
        widget.onReload(); // Reflect races, e.g. a now-present existing profile.
      }
    } finally {
      if (mounted) setState(() => _creatingFirstProfile = false);
    }
  }

  ValueNotifier<bool>? _threadCurrent;
  ValueNotifier<bool>? _trashCurrent;
  var _openingThreads = false;
  List<FolderSummary> _folders = [];
  MailboxUnreadCounts? _unreadCounts;
  final List<MessagePreview> _messages = [];
  final _labels = <String, List<MailLabel>>{};
  final _labelFailures = <String>{};
  final _loadingLabels = <String>{};
  var _request = 0;
  var _offset = 0;
  var _busy = false;
  var _error = false;
  var _hasMore = false;
  var _choosingFolder = false;
  var _selecting = false;
  var _batchBusy = false;
  final _selected = <String>{};
  String? _batchStatus;

  /// 左滑操作只在触屏平台启用；桌面端保留 hover 操作条。
  bool get _swipeEnabled => Platform.isIOS || Platform.isAndroid;

  bool get _hasAccounts =>
      !widget.accounts.hasError && (widget.accounts.data?.isNotEmpty ?? false);

  /// 日期分桶：0 今天、1 昨天、2 更早。
  int _dateBucket(int seconds) {
    if (seconds < -8640000000000 || seconds > 8640000000000) return 2;
    final date = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(date.year, date.month, date.day);
    final diff = today.difference(day).inDays;
    if (diff == 0) return 0;
    if (diff == 1) return 1;
    return 2;
  }

  /// 列表项：分组头与邮件行交替，按邮件日期切段（2026-12-08 新增）。
  bool get _sentView => Platform.isMacOS && widget.view == MailboxView.folders &&
      _folders.any((f) => f.id == widget.selectedFolderId && f.role == 'sent');
  List<Object> _groupedItems() {
    final counts = <int, int>{};
    for (final message in _messages) {
      if (_sentView || message.isRead) continue;
      final bucket = _dateBucket(message.dateSeconds.toInt());
      counts[bucket] = (counts[bucket] ?? 0) + 1;
    }
    final items = <Object>[];
    int? last;
    for (final message in _messages) {
      final bucket = _dateBucket(message.dateSeconds.toInt());
      if (last == null || bucket != last) {
        items.add(
          _MailboxGroupHeader(bucket: bucket, unread: counts[bucket] ?? 0),
        );
        last = bucket;
      }
      items.add(message);
    }
    return items;
  }

  bool get _keyboardCurrent =>
      mounted &&
      _hasAccounts &&
      !_selecting &&
      !_batchBusy &&
      !_busy &&
      TickerMode.valuesOf(context).enabled &&
      desktopShortcutContextAllowed(context);

  // Authorizing and recovering can notify the shell and refresh the list.
  // A different mailbox must invalidate the handoff; a refresh must not.
  int _draftScope = 0;

  bool get _draftView => widget.view == MailboxView.folders &&
      _folders.any((f) => f.accountId == widget.selectedAccountId &&
          f.id == widget.selectedFolderId && f.role == 'drafts');

  Future<void> _openMessage(MessagePreview message, int request) async {
    if (!mounted ||
        request != _request ||
        _openingMessage ||
        (widget.view != MailboxView.folders &&
            message.readerFolderId == null)) {
      return;
    }
    _keyboardGeneration++;
    _openingMessage = true;
    setState(() => _keyboardMessageId = message.id);
    try {
      final directory = widget.profileDirectory;
      final owner = widget.actions;
      if (_draftView && directory != null && owner != null) {
        final account = widget.accounts.data?.where((a) => a.id == message.accountId).firstOrNull;
        if (account == null || account.id != widget.selectedAccountId) return;
        final folder = widget.selectedFolderId;
        final scope = _draftScope;
        bool current() => mounted && scope == _draftScope && widget.actions == owner &&
            widget.accounts.data?.any((a) => a.id == account.id) == true &&
            widget.profileDirectory == directory && widget.selectedAccountId == account.id &&
            widget.selectedFolderId == folder && _draftView;
        try {
          final handled = await resumeFolderDraft(context:context, directory:directory,
            account:account,message:message,actions:owner,isCurrent:current);
          if (!current()) return;
          if (handled) {
            await _reloadMailbox(background:true);
            return;
          }
        } catch (_) {
          if (!mounted || !current()) return;
          final zh = widget.locale.languageCode == 'zh';
          await showCupertinoDialog<void>(context:context,builder:(dialog)=>CupertinoAlertDialog(
            title:Text(zh?'无法打开草稿':'Draft unavailable'),
            content:Text(zh?'请检查资料库权限并刷新草稿箱。':'Check library access and refresh Drafts.'),
            actions:[CupertinoDialogAction(onPressed:()=>Navigator.pop(dialog),child:Text(zh?'关闭':'Close'))]));
          return;
        }
      }
      final openInList = desktopCommandsSupported
          ? widget.onOpenMessageInList
          : null;
      if (openInList == null) {
        widget.onOpenMessage(message);
      } else {
        final messages = List<MessagePreview>.of(_messages);
        final actions = widget.actions;
        _keyboardFocus.requestFocus();
        openInList(message, (current, offset) {
          if (!mounted ||
              request != _request ||
              widget.actions != actions ||
              !_hasAccounts ||
              _selecting ||
              _batchBusy ||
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
          if (!(widget.accounts.data?.any((a) => a.id == target.accountId) ??
                  false) ||
              (widget.view != MailboxView.folders &&
                  target.readerFolderId == null)) {
            return null;
          }
          setState(() => _keyboardMessageId = target.id);
          return (
            message: target,
            folderId: widget.view != MailboxView.folders
                ? target.readerFolderId
                : widget.selectedAccountId == null
                ? null
                : widget.selectedFolderId,
          );
        });
      }
    } finally {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openingMessage = false;
      });
    }
  }

  KeyEventResult _mailboxKey(KeyEvent event) {
    if (!_keyboardCurrent || _messages.isEmpty) return KeyEventResult.ignored;
    bool matches(MailShortcut action) =>
        mailShortcutAccepts(context, action, event, includeRepeats: true);
    final next = matches(MailShortcut.next);
    final previous = matches(MailShortcut.previous);
    final open = matches(MailShortcut.open);
    if (!next && !previous && !open) return KeyEventResult.ignored;
    final focusedRow = FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<MailboxMessageRow>();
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
      _openMessage(message, _request);
    } else {
      setState(() => _keyboardMessageId = message.id);
      _keyboardFocus.requestFocus();
      unawaited(
        _revealKeyboardRow(message.id, ++_keyboardGeneration, _request),
      );
    }
    return KeyEventResult.handled;
  }

  Future<void> _revealKeyboardRow(String id, int generation, int request) =>
      revealLoadedMailRow(
        id: id,
        ids: _messages.map((message) => message.id).toList(),
        rowKeys: _rowKeys,
        listStart: _listStart,
        scroll: _scroll,
        isCurrent: () =>
            _keyboardCurrent &&
            _keyboardFocus.hasFocus &&
            generation == _keyboardGeneration &&
            request == _request &&
            _keyboardMessageId == id,
      );

  @override
  void initState() {
    super.initState();
    if (Platform.isIOS) WidgetsBinding.instance.addObserver(this);
    _searchFieldFocus.addListener(() {
      if (mounted) {
        setState(() => _searchFieldFocused = _searchFieldFocus.hasFocus);
      }
    });
    _reloadMailbox();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = TickerMode.valuesOf(context).enabled;
    if (active && !_keyboardActive) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        scheduleMicrotask(() {
          if (mounted &&
              TickerMode.valuesOf(context).enabled &&
              desktopShortcutContextAllowed(context)) {
            if (!_keyboardFocus.hasFocus) _keyboardFocus.requestFocus();
            final id = _keyboardMessageId;
            if (id != null) {
              unawaited(
                _revealKeyboardRow(id, ++_keyboardGeneration, _request),
              );
            }
          }
        });
      });
    }
    _keyboardActive = active;
  }

  @override
  void didUpdateWidget(MailboxPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedAccountId != oldWidget.selectedAccountId ||
        widget.profileDirectory != oldWidget.profileDirectory ||
        widget.actions != oldWidget.actions ||
        widget.accounts.data != oldWidget.accounts.data) {
      _invalidateTrash();
    }
    final identityChanged =
        widget.selectedAccountId != oldWidget.selectedAccountId ||
        widget.selectedFolderId != oldWidget.selectedFolderId ||
        widget.view != oldWidget.view ||
        widget.loadMessages != oldWidget.loadMessages ||
        widget.loadStarredMessages != oldWidget.loadStarredMessages ||
        widget.loadSnoozedMessages != oldWidget.loadSnoozedMessages ||
        widget.profileDirectory != oldWidget.profileDirectory ||
        widget.loadUnreadCounts != oldWidget.loadUnreadCounts ||
        widget.loadMessageLabels != oldWidget.loadMessageLabels ||
        widget.loadFolders != oldWidget.loadFolders;
    final dataChanged =
        widget.revision != oldWidget.revision ||
        (widget.accounts != oldWidget.accounts &&
            widget.accounts.connectionState == ConnectionState.done &&
            widget.accounts.data != oldWidget.accounts.data);
    if (identityChanged || widget.actions != oldWidget.actions) _draftScope++;
    if (identityChanged) {
      _reloadMailbox();
      _selected.clear();
    } else if (dataChanged) {
      // Sync-driven change: refresh in place so the visible list is
      // never blanked while the user is looking at it.
      _reloadMailbox(background: true);
    }
  }

  void _invalidateTrash() {
    final current = _trashCurrent;
    if (current != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (identical(_trashCurrent, current)) current.value = false;
      });
    }
  }

  bool get _currentFolderIsTrash =>
      widget.view == MailboxView.folders &&
      _folders
              .where((folder) => folder.id == widget.selectedFolderId)
              .firstOrNull
              ?.role ==
          'trash';

  bool get _currentFolderIsJunk =>
      widget.view == MailboxView.folders &&
      _folders
              .where((folder) => folder.id == widget.selectedFolderId)
              .firstOrNull
              ?.role ==
          'spam';

  Future<void> _openTrash({bool junk = false}) async {
    final directory = widget.profileDirectory;
    final actions = widget.actions;
    final account = widget.accounts.data
        ?.where((account) => account.id == widget.selectedAccountId)
        .firstOrNull;
    if (_batchBusy || directory == null || actions == null || account == null) {
      return;
    }
    bool isCurrent() =>
        mounted &&
        widget.profileDirectory == directory &&
        identical(widget.actions, actions) &&
        widget.selectedAccountId == account.id &&
        (widget.accounts.data?.any(
              (value) => value.id == account.id && value.email == account.email,
            ) ??
            false);
    final current = _trashCurrent = ValueNotifier(true);
    setState(() => _batchBusy = true);
    try {
      if (!await allowProfileChanges(
            context: context,
            actions: actions,
            directory: directory,
            isCurrent: isCurrent,
          ) ||
          !mounted ||
          !isCurrent()) {
        return;
      }
      await Navigator.of(context, rootNavigator: true).push<void>(
        CupertinoPageRoute(
          builder: (_) => TrashCleanupPage(
            directory: directory,
            account: account,
            actions: actions,
            current: current,
            isCurrent: isCurrent,
            junk: junk,
          ),
        ),
      );
    } finally {
      current.value = false;
      if (identical(_trashCurrent, current)) _trashCurrent = null;
      current.dispose();
      if (mounted) {
        setState(() => _batchBusy = false);
        await _reloadMailbox();
      }
    }
  }

  void _invalidateThreads() {
    final current = _threadCurrent;
    if (current != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (identical(_threadCurrent, current)) current.value = false;
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (Platform.isIOS && state==AppLifecycleState.resumed && mounted) {
      unawaited(_loadUnreadCounts(_request));
    }
  }

  @override
  void dispose() {
    if (Platform.isIOS) WidgetsBinding.instance.removeObserver(this);
    _keyboardGeneration++;
    _keyboardFocus.dispose();
    _searchFieldController.dispose();
    _searchFieldFocus.dispose();
    _scroll.dispose();
    _invalidateThreads();
    _invalidateTrash();
    super.dispose();
  }

  Future<void> _openThreads() async {
    final directory = widget.profileDirectory;
    final accountId = widget.selectedAccountId;
    final openMessage = widget.onOpenThreadMessage;
    final openInList = widget.onOpenThreadMessageInList;
    final actions = widget.actions;
    if (_openingThreads ||
        directory == null ||
        openMessage == null ||
        widget.view != MailboxView.folders) {
      return;
    }
    final request = _request;
    final current = _threadCurrent = ValueNotifier(true);
    setState(() => _openingThreads = true);
    try {
      await Navigator.of(context, rootNavigator: true).push<void>(
        CupertinoPageRoute(
          builder: (_) => MailThreadsPage(
            directory: directory,
            accountId: accountId,
            folderId: accountId == null ? null : widget.selectedFolderId,
            current: current,
            isCurrent: () =>
                mounted && request == _request && actions == widget.actions,
            onOpenMessage: (message) {
              if (mounted &&
                  request == _request &&
                  current.value &&
                  actions == widget.actions) {
                openMessage(message);
              }
            },
            onOpenMessageInList: openInList == null
                ? null
                : (message, adjacent) {
                    if (!mounted ||
                        request != _request ||
                        !current.value ||
                        actions != widget.actions) {
                      return;
                    }
                    openInList(message, (source, offset) {
                      if (!mounted ||
                          request != _request ||
                          !current.value ||
                          actions != widget.actions) {
                        return null;
                      }
                      return adjacent(source, offset);
                    });
                  },
          ),
        ),
      );
    } finally {
      current.value = false;
      if (identical(_threadCurrent, current)) _threadCurrent = null;
      current.dispose();
      if (mounted) setState(() => _openingThreads = false);
    }
  }

  Future<void> _reloadMailbox({bool background = false}) async {
    _invalidateThreads();
    final request = ++_request;
    if (_messages.isNotEmpty) {
      if (!_hasAccounts) return;
      setState(() {
        _keyboardGeneration++;
        _keyboardMessageId = null;
      });
      unawaited(_loadUnreadCounts(request));
      try {
        final accountId = widget.selectedAccountId;
        final folders = accountId == null
            ? <FolderSummary>[]
            : await widget.loadFolders(accountId);
        if (!mounted || request != _request) return;
        if (widget.view == MailboxView.folders &&
            widget.selectedFolderId != null &&
            !folders.any((folder) => folder.id == widget.selectedFolderId)) {
          widget.onSelectFolder(null);
          return;
        }
        setState(() => _folders = folders);
        await _loadPage(request, replace: true, keepLabels: background);
      } catch (_) {
        // Keep the visible data; the next change retries.
      }
      return;
    }
    setState(() {
      _keyboardGeneration++;
      _keyboardMessageId = null;
      _rowKeys.clear();
      _folders = [];
      _unreadCounts = null;
      _messages.clear();
      _labels.clear();
      _labelFailures.clear();
      _loadingLabels.clear();
      _offset = 0;
      _hasMore = false;
      _error = false;
      _busy = _hasAccounts;
    });
    if (!_hasAccounts) return;

    unawaited(_loadUnreadCounts(request));
    try {
      final accountId = widget.selectedAccountId;
      final folders = accountId == null
          ? <FolderSummary>[]
          : await widget.loadFolders(accountId);
      if (!mounted || request != _request) return;
      if (widget.view == MailboxView.folders &&
          widget.selectedFolderId != null &&
          !folders.any((folder) => folder.id == widget.selectedFolderId)) {
        widget.onSelectFolder(null);
        return;
      }
      setState(() => _folders = folders);
      await _loadPage(request);
    } catch (_) {
      if (mounted && request == _request) {
        setState(() {
          _error = true;
          _busy = false;
        });
      }
    }
  }

  Future<void> _loadUnreadCounts(int request) async {
    final load = widget.loadUnreadCounts;
    final directory = widget.profileDirectory;
    final accountId = widget.selectedAccountId;
    if (load == null || directory == null) return;
    try {
      final counts = await load(directory: directory, accountId: accountId);
      if (!mounted ||
          request != _request ||
          widget.profileDirectory != directory ||
          counts.accountId != accountId) {
        return;
      }
      setState(() => _unreadCounts = counts);
    } catch (_) {
      // Counts are optional; a failed read must not hide readable mail.
    }
  }

  Widget _accountTile({
    required Key key,
    required bool selected,
    required Color color,
    required String? initial,
    required String title,
    required String subtitle,
    required Widget? badge,
    required bool largeText,
    required VoidCallback onTap,
  }) {
    final textColor = PebbleColors.text.resolveFrom(context);
    return Semantics(
      button: true,
      selected: selected,
      child: CupertinoButton(
        key: key,
        padding: EdgeInsets.zero,
        onPressed: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: selected ? PebbleColors.sidebarActive.resolveFrom(context) : PebbleColors.sunken.resolveFrom(context),
            borderRadius: BorderRadius.circular(PebbleRadius.control),
          ),
          child: Row(
            children: [
              Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(color: PebbleTouch.ink(color, CupertinoColors.white), shape: BoxShape.circle),
                alignment: Alignment.center,
                child: initial == null
                    ? const Icon(
                        CupertinoIcons.tray_2,
                        size: 16,
                        color: CupertinoColors.white,
                      )
                    : Text(
                        initial,
                        style: const TextStyle(
                          color: CupertinoColors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      key: selected && initial == null ? const ValueKey('selected-mailbox') : null,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: PebbleType.body,
                        fontWeight: FontWeight.w600,
                        color: textColor,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: PebbleType.snippet,
                        color: PebbleColors.textSecondary.resolveFrom(context),
                      ),
                    ),
                    if (largeText && badge != null) ...[
                      const SizedBox(height: 2),
                      Align(alignment: Alignment.centerLeft, child: badge),
                    ],
                  ],
                ),
              ),
              if (badge != null && !largeText) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: PebbleColors.accent,
                    borderRadius: BorderRadius.circular(PebbleRadius.pill),
                  ),
                  child: DefaultTextStyle(
                    style: const TextStyle(
                      color: CupertinoColors.white,
                      fontSize: PebbleType.caption,
                      fontWeight: FontWeight.w700,
                    ),
                    child: badge,
                  ),
                ),
              ],
              if (selected) ...[
                const SizedBox(width: 8),
                Icon(
                  CupertinoIcons.check_mark,
                  size: 16,
                  color: PebbleColors.accent,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _toolbarChip({
    Key? key,
    IconData? icon,
    required String label,
    required VoidCallback? onPressed,
    bool active = false,
    bool destructive = false,
  }) {
    final foreground = destructive
        ? CupertinoColors.destructiveRed.resolveFrom(context)
        : active
        ? PebbleColors.accent
        : PebbleColors.text.resolveFrom(context);
    return CupertinoButton(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      minimumSize: const Size(0, 28),
      borderRadius: BorderRadius.circular(PebbleRadius.pill),
      color: active ? PebbleColors.accent.withValues(alpha: 0.16) : null,
      onPressed: onPressed,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 14, color: foreground),
            const SizedBox(width: 5),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: PebbleType.snippet, color: foreground),
            ),
          ),
        ],
      ),
    );
  }

  Widget _toolbarIcon({
    Key? key,
    required IconData icon,
    required String label,
    required VoidCallback? onPressed,
    bool active = false,
    bool showLabel = false,
  }) {
    final foreground = active
        ? PebbleColors.accent
        : PebbleColors.text.resolveFrom(context);
    return Semantics(
      button: true,
      label: showLabel ? null : label,
      child: CupertinoButton(
        key: key,
        padding: const EdgeInsets.all(8),
        minimumSize: Size.square(PebbleTouch.enabled ? PebbleTouch.target : 36),
        borderRadius: BorderRadius.circular(PebbleRadius.control),
        color: active ? PebbleColors.accent.withValues(alpha: 0.16) : null,
        onPressed: onPressed,
        child: showLabel
            ? Row(mainAxisSize:MainAxisSize.min,children:[
                Icon(icon,size:18,color:foreground),
                const SizedBox(width:5),
                Text(label,style:TextStyle(fontSize:14,fontWeight:FontWeight.w500,color:foreground)),
              ])
            : Icon(icon, size: 20, color: foreground),
      ),
    );
  }

  Widget? _unreadBadge(int? count) {
    if (count == null || count <= 0) return null;
    return Text(
      count > 999 ? '999+' : '$count',
      textDirection: TextDirection.ltr,
      semanticsLabel: widget.locale.languageCode == 'zh'
          ? '$count 封未读邮件'
          : '$count unread messages',
    );
  }

  Future<void> _selectMessages() async {
    final directory = widget.profileDirectory;
    final actions = widget.actions;
    if (directory == null || actions == null || _batchBusy) return;
    if (_selecting) {
      setState(() {
        _selecting = false;
        _selected.clear();
      });
      return;
    }
    setState(() => _batchBusy = true);
    bool current() =>
        mounted &&
        widget.profileDirectory == directory &&
        identical(actions, widget.actions);
    try {
      if (!await allowProfileChanges(
        context: context,
        actions: actions,
        directory: directory,
        isCurrent: current,
      )) {
        return;
      }
      if (current()) {
        setState(() {
          _selecting = true;
          _selected.clear();
          _batchStatus = null;
        });
      }
    } catch (_) {
      if (current()) {
        setState(
          () => _batchStatus =
              Localizations.localeOf(context).languageCode == 'zh'
              ? '无法启用批量更改，请重试。'
              : 'Batch editing could not be enabled. Retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _batchBusy = false);
    }
  }

  String _batchName(MailBatchAction action, bool zh) => switch (action) {
    MailBatchAction.read => zh ? '标为已读' : 'Mark read',
    MailBatchAction.unread => zh ? '标为未读' : 'Mark unread',
    MailBatchAction.star => zh ? '加星标' : 'Star',
    MailBatchAction.unstar => zh ? '取消星标' : 'Unstar',
    MailBatchAction.archive => zh ? '归档' : 'Archive',
    MailBatchAction.delete => zh ? '删除' : 'Delete',
  };

  Future<void> _batch({bool allRead = false}) async {
    final directory = widget.profileDirectory;
    final actions = widget.actions;
    if (directory == null ||
        actions == null ||
        _batchBusy ||
        !allRead && _selected.isEmpty) {
      return;
    }
    final accountId = widget.selectedAccountId;
    final folderId = widget.selectedFolderId;
    final view = widget.view;
    final request = _request;
    final messages = List<MessagePreview>.unmodifiable(
      _messages.where((message) => _selected.contains(message.id)),
    );
    bool current() =>
        mounted &&
        identical(widget.actions, actions) &&
        widget.profileDirectory == directory &&
        widget.selectedAccountId == accountId &&
        widget.selectedFolderId == folderId &&
        widget.view == view;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    setState(() {
      _batchBusy = true;
      _batchStatus = null;
    });
    try {
      if (!await allowProfileChanges(
        context: context,
        actions: actions,
        directory: directory,
        isCurrent: current,
        onUnavailable: () => setState(() => _batchStatus = zh
            ? '未获得编辑权限，没有更改邮件。请在设置中允许编辑后重试。'
            : 'Editing permission was not available. No mail was changed. Allow editing in Settings and retry.'),
      )) {
        return;
      }
      MailBatchAction? action;
      if (!allRead) {
        if (!mounted || _request != request) return;
        action = await showCupertinoModalPopup<MailBatchAction>(
          context: context,
          builder: (sheet) => Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 600),
              child: CupertinoActionSheet(
                title: Text(
                  '${messages.length} ${zh ? '封已选邮件' : 'selected messages'}',
                ),
                actions: [
                  for (final value in MailBatchAction.values)
                    CupertinoActionSheetAction(
                      isDestructiveAction: value == MailBatchAction.delete,
                      onPressed: () => Navigator.pop(sheet, value),
                      child: Text(_batchName(value, zh)),
                    ),
                ],
                cancelButton: CupertinoActionSheetAction(
                  onPressed: () => Navigator.pop(sheet),
                  child: Text(zh ? '取消' : 'Cancel'),
                ),
              ),
            ),
          ),
        );
        if (!mounted || action == null || !current() || request != _request) {
          return;
        }
      }
      if (!mounted) return;
      if (allRead || action == MailBatchAction.delete) {
        final allow = await showCupertinoDialog<bool>(
          context: context,
          builder: (dialog) => CupertinoAlertDialog(
            title: Text(
              allRead
                  ? (zh
                        ? '将所选范围的全部未读邮件标为已读？'
                        : 'Mark all unread mail in this scope as read?')
                  : (zh ? '删除所选邮件？' : 'Delete the selected messages?'),
            ),
            content: Text(
              allRead
                  ? (accountId == null
                        ? (zh
                              ? '会处理所有账户中已同步到本机的未读邮件，不限当前页。草稿、垃圾邮件、废纸篓和非邮件文件夹不会更改。'
                              : 'Includes locally synced unread mail across all accounts, not just this page. Excludes drafts, spam, trash, and non-mail folders.')
                        : (zh
                              ? '仅处理此账户中已同步到本机的未读邮件，不限当前文件夹。草稿、垃圾邮件、废纸篓和非邮件文件夹不会更改。'
                              : 'Includes locally synced unread mail in this account, not just this folder. Excludes drafts, spam, trash, and non-mail folders.'))
                  : (zh
                        ? '垃圾箱中的邮件将永久删除，其他邮件会移至垃圾箱。连接失败的更改会保存并重试。'
                        : 'Mail already in Trash will be deleted permanently; other mail moves to Trash. Connection failures are saved for retry.'),
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(dialog, false),
                child: Text(zh ? '取消' : 'Cancel'),
              ),
              CupertinoDialogAction(
                isDestructiveAction: !allRead,
                onPressed: () => Navigator.pop(dialog, true),
                child: Text(zh ? '确认' : 'Confirm'),
              ),
            ],
          ),
        );
        if (allow != true || !current() || !allRead && request != _request) {
          return;
        }
      }
      if (allRead && current()) {
        setState(() => _batchStatus = zh ? '正在标为已读…' : 'Marking messages as read…');
      }
      final result = allRead
          ? await actions.markAllRead(
              directory: directory,
              accountId: accountId,
              isCurrent: current,
            )
          : await actions.batchMail(
              directory: directory,
              selection: [
                for (final message in messages)
                  MailSelection(
                    accountId: message.accountId,
                    messageId: message.id,
                    folderId: view == MailboxView.folders
                        ? folderId
                        : message.readerFolderId,
                  ),
              ],
              action: action!,
              isCurrent: current,
            );
      if (current()) {
        setState(() {
          _selected.clear();
          final done = result.completed.length, queued = result.queued.length, failed = result.failed.length;
          _batchStatus = !allRead
              ? '${zh ? '已完成' : 'Completed'} $done · ${zh ? '等待重试' : 'Queued'} $queued · ${zh ? '未完成' : 'Failed'} $failed'
              : done + queued + failed == 0
                  ? (zh ? '这个范围内没有待标记的未读邮件。' : 'No unread messages in this scope.')
                  : [
                      zh ? '已标为已读 $done 封' : 'Marked $done as read',
                      if (queued > 0) zh ? '$queued 封等待邮箱服务器确认，恢复连接后重试' : '$queued awaiting the mail server; will retry',
                      if (failed > 0) zh ? '$failed 封未更改，请同步邮箱后重试' : '$failed unchanged; sync the mailbox and retry',
                    ].join(' · ');
        });
        await _reloadMailbox();
      }
    } catch (_) {
      if (current()) {
        setState(
          () => _batchStatus = zh ? '批量操作未能全部完成，请刷新后查看当前状态再重试。' : 'The batch did not fully finish. Refresh and check current state before retrying.',
        );
      }
    } finally {
      if (mounted) setState(() => _batchBusy = false);
    }
  }

  Future<void> _rowAction(
    MessagePreview message,
    MailBatchAction action,
  ) async {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final directory = widget.profileDirectory;
    final actions = widget.actions;
    if (_batchBusy || directory == null || actions == null) return;
    bool isCurrent() =>
        mounted &&
        widget.profileDirectory == directory &&
        identical(widget.actions, actions);
    setState(() => _batchBusy = true);
    try {
      if (!await allowProfileChanges(
            context: context,
            actions: actions,
            directory: directory,
            isCurrent: isCurrent,
          ) ||
          !isCurrent()) {
        return;
      }
      final result = await actions.batchMail(
        directory: directory,
        selection: [
          MailSelection(
            accountId: message.accountId,
            messageId: message.id,
            folderId: widget.view == MailboxView.folders
                ? widget.selectedFolderId
                : message.readerFolderId,
          ),
        ],
        action: action,
        isCurrent: isCurrent,
      );
      if (isCurrent()) {
        if (result.completed.isNotEmpty) {
          PebbleToast.show(switch (action) {
            MailBatchAction.archive => zh ? '已归档' : 'Archived',
            MailBatchAction.delete => zh ? '已删除' : 'Deleted',
            MailBatchAction.star => zh ? '已加星标' : 'Starred',
            MailBatchAction.unstar => zh ? '已取消星标' : 'Unstarred',
            _ => zh ? '已完成' : 'Done',
          }, kind: PebbleToastKind.success);
        } else if (result.queued.isNotEmpty) {
          PebbleToast.show(
            zh
                ? '连接失败，更改已排队等待重试'
                : 'Connection failed. The change is queued for retry.',
          );
        } else if (result.failed.isNotEmpty) {
          PebbleToast.show(
            zh ? '操作未完成' : 'The action did not complete.',
            kind: PebbleToastKind.error,
          );
        }
        await _reloadMailbox();
      }
    } catch (_) {
      // Queued/failed batch work surfaces through the batch status paths;
      // the reload on the next interaction resyncs the row.
    } finally {
      if (mounted) setState(() => _batchBusy = false);
    }
  }

  Future<void> _loadPage(
    int request, {
    bool replace = false,
    bool keepLabels = true,
  }) async {
    if (replace) _offset = 0;
    setState(() {
      _busy = !replace || _messages.isEmpty;
      _error = false;
    });
    try {
      final page = await (switch (widget.view) {
        MailboxView.starred => widget.loadStarredMessages(
          accountId: widget.selectedAccountId,
          offset: _offset,
        ),
        MailboxView.snoozed => widget.loadSnoozedMessages(
          accountId: widget.selectedAccountId,
          offset: _offset,
        ),
        MailboxView.folders => widget.loadMessages(
          accountId: widget.selectedAccountId,
          folderId: widget.selectedFolderId,
          offset: _offset,
        ),
      });
      if (!mounted || request != _request) return;
      if (replace) {
        final fresh = page.messages.toList();
        setState(() {
          if (!keepLabels) {
            _labels.clear();
            _labelFailures.clear();
            _loadingLabels.clear();
          }
          _messages
            ..clear()
            ..addAll(fresh);
          final freshIds = fresh.map((message) => message.id).toSet();
          _rowKeys.removeWhere((id, _) => !freshIds.contains(id));
          for (final message in fresh) {
            _rowKeys.putIfAbsent(message.id, () => GlobalKey());
          }
          _offset = page.messages.length;
          _hasMore = page.hasMore;
          _busy = false;
        });
        unawaited(_loadLabels(fresh, request));
        return;
      }
      final ids = _messages.map((message) => message.id).toSet();
      final added = page.messages
          .where((message) => ids.add(message.id))
          .toList();
      setState(() {
        _offset += page.messages.length;
        _messages.addAll(added);
        for (final message in added) {
          _rowKeys[message.id] = GlobalKey();
        }
        _hasMore = page.hasMore;
        _busy = false;
      });
      unawaited(_loadLabels(added, request));
    } catch (_) {
      if (mounted && request == _request) {
        setState(() {
          if (!(replace && _messages.isNotEmpty)) _error = true;
          _busy = false;
        });
      }
    }
  }

  Future<void> _loadLabels(List<MessagePreview> messages, int request) async {
    final load = widget.loadMessageLabels;
    final directory = widget.profileDirectory;
    if (load == null || directory == null || request != _request || !mounted) {
      return;
    }
    final selection = <String, MailSelection>{
      for (final message in messages)
        if (!_labels.containsKey(message.id) &&
            !_loadingLabels.contains(message.id) &&
            (widget.view == MailboxView.folders ||
                message.readerFolderId != null))
          message.id: MailSelection(
            accountId: message.accountId,
            folderId: widget.view == MailboxView.folders
                ? widget.selectedFolderId
                : message.readerFolderId,
            messageId: message.id,
          ),
    };
    if (selection.isEmpty) return;
    bool current() =>
        mounted &&
        request == _request &&
        directory == widget.profileDirectory &&
        identical(load, widget.loadMessageLabels);
    setState(() {
      _loadingLabels.addAll(selection.keys);
      _labelFailures.removeAll(selection.keys);
    });
    try {
      final result = await load(
        directory: directory,
        selection: List<MailSelection>.unmodifiable(selection.values),
      );
      if (!current()) return;
      final received = <String>{};
      final labels = <String, List<MailLabel>>{
        for (final id in selection.keys) id: const [],
      };
      for (final value in result) {
        final expected = selection[value.messageId];
        if (expected == null ||
            value.accountId != expected.accountId ||
            value.folderId != expected.folderId ||
            !received.add(value.messageId)) {
          throw StateError('The message label scope changed');
        }
        labels[value.messageId] = List<MailLabel>.unmodifiable(value.labels);
      }
      setState(() => _labels.addAll(labels));
    } catch (_) {
      if (current()) setState(() => _labelFailures.addAll(selection.keys));
    } finally {
      if (current()) setState(() => _loadingLabels.removeAll(selection.keys));
    }
  }

  Future<void> _retryLabels() async {
    final request = _request;
    final messages = _messages
        .where((message) => _labelFailures.contains(message.id))
        .toList();
    for (var offset = 0; offset < messages.length; offset += 100) {
      if (!mounted || request != _request) return;
      await _loadLabels(messages.skip(offset).take(100).toList(), request);
    }
  }

  void _chooseFolder(bool chinese) {
    if (_choosingFolder) return;
    _choosingFolder = true;
    final request = _request;
    var handled = false;
    showCupertinoModalPopup<void>(
      context: context,
      builder: (sheetContext) {
        void select(VoidCallback action) {
          if (handled ||
              !sheetContext.mounted ||
              ModalRoute.of(sheetContext)?.isCurrent != true) {
            return;
          }
          handled = true;
          Navigator.pop(sheetContext);
          if (mounted && request == _request) action();
        }

        return ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600),
          child: CupertinoActionSheet(
            title: PebbleEditorHeading(chinese ? '邮件视图' : 'Mail views',icon:CupertinoIcons.folder),
            actions: [
              CupertinoActionSheetAction(
                isDefaultAction:
                    widget.view == MailboxView.folders &&
                    widget.selectedFolderId == null,
                onPressed: () => select(() => widget.onSelectFolder(null)),
                child: Text(
                  widget.selectedAccountId == null
                      ? (chinese ? '所有收件箱' : 'All inboxes')
                      : (chinese ? '收件箱' : 'Inbox'),
                ),
              ),
              CupertinoActionSheetAction(
                key: const ValueKey('view-starred'),
                isDefaultAction: widget.view == MailboxView.starred,
                onPressed: () =>
                    select(() => widget.onSelectView(MailboxView.starred)),
                child: Text(chinese ? '星标邮件' : 'Starred'),
              ),
              CupertinoActionSheetAction(
                key: const ValueKey('view-snoozed'),
                isDefaultAction: widget.view == MailboxView.snoozed,
                onPressed: () =>
                    select(() => widget.onSelectView(MailboxView.snoozed)),
                child: Text(chinese ? '稍后处理' : 'Snoozed'),
              ),
              for (final folder in _folders)
                CupertinoActionSheetAction(
                  key: ValueKey('folder-${folder.id}'),
                  isDefaultAction:
                      widget.view == MailboxView.folders &&
                      widget.selectedFolderId == folder.id,
                  onPressed: () =>
                      select(() => widget.onSelectFolder(folder.id)),
                  child: Wrap(
                    spacing: 12,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(folder.name),
                      ?_unreadBadge(Platform.isMacOS && folder.role == 'sent' ? null : _unreadCounts?.folders[folder.id]),
                    ],
                  ),
                ),
            ],
            cancelButton: CupertinoActionSheetAction(
              onPressed: () => select(() {}),
              child: Text(chinese ? '取消' : 'Cancel'),
            ),
          ),
        );
      },
    ).whenComplete(() => _choosingFolder = false);
  }

  @override
  Widget build(BuildContext context) {
    final chinese = widget.locale.languageCode == 'zh';
    final items = _groupedItems();
    final update = widget.syncProgress;
    final progressText = switch (update?.phase) {
      MailboxSyncPhase.preparing => chinese ? '正在准备同步…' : 'Preparing to sync…',
      MailboxSyncPhase.fetching =>
        chinese ? '正在从服务器获取邮件…' : 'Fetching mail from the server…',
      MailboxSyncPhase.processing when update?.processed != null =>
        chinese
            ? '已处理 ${update!.processed} 条邮件更新。'
            : 'Processed ${update!.processed} mail updates.',
      _ => null,
    };
    final accounts = widget.accounts;
    final setup = accounts.error is FirstIosProfileRequired
        ? accounts.error as FirstIosProfileRequired : null;
    final loading =
        accounts.connectionState != ConnectionState.done && !accounts.hasData;
    final available = accounts.data ?? const <AccountSummary>[];
    final largeText = MediaQuery.textScalerOf(context).scale(1) >= 2;
    final showAccountSection = MediaQuery.sizeOf(context).width < 900;
    final showToolbar =
        (widget.view == MailboxView.folders &&
            widget.profileDirectory != null &&
            widget.onOpenThreadMessage != null) ||
        (widget.profileDirectory != null && widget.actions != null) ||
        widget.onCompose != null ||
        widget.onDrafts != null;
    final totalUnread = _unreadCounts == null
        ? null
        : available.fold<int>(
            0,
            (total, account) =>
                total + (_unreadCounts!.accounts[account.id] ?? 0),
          );
    final selected = available
        .where((account) => account.id == widget.selectedAccountId)
        .firstOrNull;
    final restoredScope = selected == null ? available : [selected];
    final restoredNeedsLogin = widget.view == MailboxView.folders &&
        restoredScope.any((account) => account.needsReconnectAfterRestore);
    final restoredNeedsSync = widget.view == MailboxView.folders &&
        restoredScope.any((account) => account.needsFirstSyncAfterRestore && !account.needsReconnectAfterRestore);
    final restoreHint = restoredNeedsLogin && restoredNeedsSync
        ? (chinese ? '设置备份不含邮件。选择已连接的邮箱同步；未恢复凭据的邮箱，请到「设置 → 账户名称与标签」重新连接原邮箱。' : 'Settings backups contain no mail. Select a connected mailbox and sync it. For accounts without credentials, reconnect the original mailbox in Settings → Account names and labels.')
        : restoredNeedsLogin
        ? (chinese ? '此设置备份不含邮件。请到「设置 → 账户名称与标签」重新连接原邮箱，然后选择该邮箱同步。' : 'This settings backup contains no mail. Reconnect the original mailbox in Settings → Account names and labels, then select it and sync.')
        : restoredNeedsSync
        ? (chinese ? '账户设置已恢复，但本机还没有邮件。选择邮箱并同步，即可下载服务器邮件。' : 'Account settings were restored, but no mail is cached here yet. Select a mailbox and sync to download messages from the server.')
        : null;
    final folder = _folders
        .where((folder) => folder.id == widget.selectedFolderId)
        .firstOrNull;
    final allMailboxes = chinese ? '所有邮箱' : 'All Mailboxes';
    final title = switch (widget.view) {
      MailboxView.starred => chinese ? '星标邮件' : 'Starred',
      MailboxView.snoozed => chinese ? '稍后处理' : 'Snoozed',
      MailboxView.folders => folder?.name ?? (chinese ? '收件箱' : 'Inbox'),
    };

    return Focus(
      focusNode: _keyboardFocus,
      onKeyEvent: (_, event) => _mailboxKey(event),
      child: CupertinoPageScaffold(
        child: NotificationListener<UserScrollNotification>(
          onNotification: (notification) {
            if (notification.direction != ScrollDirection.idle) {
              _keyboardGeneration++;
            }
            return false;
          },
          child: LayoutBuilder(
            builder: (context, constraints) {
              // 内容列限宽 880 并居中；窄窗口与阅读窗格打开时不留边。
              final side = math.max(0.0, (constraints.maxWidth - 880) / 2);
              return CustomScrollView(
                controller: _scroll,
                slivers: [
              CupertinoSliverNavigationBar(
                alwaysShowMiddle: false,
                middle: Text(title),
                largeTitle: Text(title),
                backgroundColor: CupertinoTheme.of(context).barBackgroundColor,
                trailing: Semantics(
                  button: true,
                  label: chinese ? '刷新' : 'Refresh',
                  child: CupertinoButton(
                    padding: EdgeInsets.zero,
                    foregroundColor: CupertinoColors.label.resolveFrom(context),
                    onPressed: loading || _busy || _batchBusy
                        ? null
                        : widget.onReload,
                    child: const Icon(CupertinoIcons.arrow_clockwise, size: 20),
                  ),
                ),
              ),
              SliverPadding(
                padding: EdgeInsets.symmetric(horizontal: side),
                sliver: SliverMainAxisGroup(
                  slivers: [
                    if (widget.onSearchSubmit != null)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
                          child: CupertinoTextField(
                            key: const ValueKey('inbox-search-field'),
                            controller: _searchFieldController,
                            focusNode: _searchFieldFocus,
                            placeholder: chinese ? '搜索邮件' : 'Search mail',
                            placeholderStyle: TextStyle(color: PebbleColors.textSecondary.resolveFrom(context),fontSize: PebbleTouch.enabled?16:PebbleType.body),
                            prefix: Padding(
                              padding: const EdgeInsets.only(left: 10),
                              child: Icon(
                                CupertinoIcons.search,
                                size: 16,
                                color: PebbleColors.textSecondary.resolveFrom(
                                  context,
                                ),
                              ),
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 11,
                            ),
                            style: TextStyle(fontSize: PebbleTouch.enabled ? 16 : PebbleType.body),
                            decoration: BoxDecoration(
                              color: PebbleColors.sunken.resolveFrom(context),
                              border: Border.all(
                                color: _searchFieldFocused
                                    ? PebbleColors.accent.withValues(
                                        alpha: 0.46,
                                      )
                                    : const Color(0x00000000),
                              ),
                              borderRadius: BorderRadius.circular(
                                PebbleRadius.control,
                              ),
                            ),
                            onSubmitted: (value) {
                              final query = value.trim();
                              if (query.isNotEmpty) {
                                widget.onSearchSubmit!(query);
                              }
                            },
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (_hasAccounts) ...[
                SliverPadding(
                  padding: EdgeInsets.symmetric(horizontal: side),
                  sliver: SliverMainAxisGroup(
                    slivers: [
                      if (showToolbar)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Wrap(
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  alignment: WrapAlignment.spaceBetween,
                                  children: [
                                    Wrap(crossAxisAlignment:WrapCrossAlignment.center,spacing:4,children:[
                                    if (widget.view == MailboxView.folders &&
                                        widget.profileDirectory != null &&
                                        widget.onOpenThreadMessage != null)
                                      _toolbarIcon(
                                        key: const ValueKey(
                                          'open-mail-threads',
                                        ),
                                        icon: CupertinoIcons.chat_bubble_2,
                                        label: chinese
                                            ? '查看邮件会话'
                                            : 'View conversations',
                                        onPressed:
                                            _openingThreads ||
                                                _busy ||
                                                _batchBusy
                                            ? null
                                            : _openThreads,
                                      ),
                                    if (widget.onCompose != null)
                                      _toolbarIcon(
                                        showLabel: constraints.maxWidth > 370,
                                        icon: CupertinoIcons.square_pencil,
                                        label: chinese ? '写邮件' : 'Compose',
                                        onPressed: widget.onCompose,
                                      ),
                                    if (widget.onDrafts != null)
                                      _toolbarIcon(
                                        showLabel:true,
                                        icon: CupertinoIcons.doc_text,
                                        label: chinese ? '草稿' : 'Drafts',
                                        onPressed: widget.onDrafts,
                                      ),
                                    ]),
                                    if (widget.profileDirectory != null &&
                                        widget.actions != null) Wrap(children:[
                                      _toolbarIcon(
                                        key: const ValueKey(
                                          'select-mail-messages',
                                        ),
                                        icon: CupertinoIcons.checkmark_circle,
                                        label: _selecting
                                            ? (chinese
                                                  ? '取消选择'
                                                  : 'Cancel selection')
                                            : (chinese
                                                  ? '选择邮件'
                                                  : 'Select messages'),
                                        active: _selecting,
                                        onPressed: _batchBusy
                                            ? null
                                            : _selectMessages,
                                      ),
                                      _toolbarIcon(
                                        key: const ValueKey(
                                          'mark-all-mail-read',
                                        ),
                                        icon: CupertinoIcons.envelope_open,
                                        label: chinese
                                            ? '全部标为已读'
                                            : 'Mark all read',
                                        onPressed: _batchBusy
                                            ? null
                                            : () => _batch(allRead: true),
                                      ),
                                    ]),
                                  ],
                                ),
                                if ((_selecting ||
                                        widget.selectedAccountId != null) &&
                                    widget.profileDirectory != null &&
                                    widget.actions != null)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Wrap(
                                      spacing: 14,
                                      runSpacing: 2,
                                      children: [
                                        if (_selecting) ...[
                                          _toolbarChip(
                                            label: chinese
                                                ? '选择已加载邮件'
                                                : 'Select loaded mail',
                                            onPressed: _batchBusy
                                                ? null
                                                : () => setState(() {
                                                    _selected.addAll(
                                                      _messages
                                                          .take(1000)
                                                          .map((m) => m.id),
                                                    );
                                                  }),
                                          ),
                                          _toolbarChip(
                                            key: const ValueKey(
                                              'batch-mail-actions',
                                            ),
                                            label:
                                                '${chinese ? '操作' : 'Actions'} (${_selected.length})',
                                            onPressed:
                                                _batchBusy || _selected.isEmpty
                                                ? null
                                                : _batch,
                                          ),
                                        ],
                                        if (widget.selectedAccountId != null)
                                          if (_currentFolderIsJunk)
                                            _toolbarChip(
                                              key: const ValueKey(
                                                'open-empty-junk',
                                              ),
                                              label: chinese
                                                  ? '清空垃圾邮件…'
                                                  : 'Empty Junk…',
                                              destructive: true,
                                              onPressed: _batchBusy
                                                  ? null
                                                  : () =>
                                                        _openTrash(junk: true),
                                            )
                                          else
                                            _toolbarChip(
                                              key: const ValueKey(
                                                'open-empty-trash',
                                              ),
                                              label: chinese
                                                  ? '清空废纸篓…'
                                                  : 'Empty Trash…',
                                              destructive:
                                                  _currentFolderIsTrash,
                                              onPressed: _batchBusy
                                                  ? null
                                                  : _openTrash,
                                            ),
                                      ],
                                    ),
                                  ),
                                if (_batchBusy)
                                  const Padding(
                                    padding: EdgeInsets.only(top: 8),
                                    child: Center(
                                      child: CupertinoActivityIndicator(),
                                    ),
                                  ),
                                if (_batchStatus != null)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 6),
                                    child: Semantics(
                                      liveRegion: true,
                                      child: Text(
                                        _batchStatus!,
                                        style: TextStyle(
                                          fontSize: PebbleType.snippet,
                                          color: PebbleColors.textSecondary
                                              .resolveFrom(context),
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      if (widget.mailtoNotice != null)
                        SliverToBoxAdapter(child: widget.mailtoNotice!),
                      if (showAccountSection)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                LayoutBuilder(
                                  builder: (context, constraints) {
                                    final tiles = <Widget>[
                                      _accountTile(
                                        key: const ValueKey('all-mailboxes'),
                                        selected: selected == null,
                                        color: PebbleColors.accent,
                                        initial: null,
                                        title: allMailboxes,
                                        subtitle: chinese
                                            ? '${available.length} 个账户'
                                            : '${available.length} accounts',
                                        badge: _unreadBadge(totalUnread),
                                        largeText: largeText,
                                        onTap: () =>
                                            widget.onSelectAccount(null),
                                      ),
                                      for (final account in available)
                                        _accountTile(
                                          key: ValueKey(
                                            'account-${account.id}',
                                          ),
                                          selected: selected?.id == account.id,
                                          color:
                                              savedAccountColor(
                                                account.color,
                                              ) ??
                                              PebbleColors.accent,
                                          initial: String.fromCharCode(
                                            (account.displayName
                                                        .trim()
                                                        .isNotEmpty
                                                    ? account.displayName.trim()
                                                    : account.email)
                                                .runes
                                                .first,
                                          ).toUpperCase(),
                                          title:
                                              account.accountLabel ??
                                              (account.displayName
                                                      .trim()
                                                      .isEmpty
                                                  ? account.email
                                                  : account.displayName),
                                          subtitle: account.email,
                                          badge: _unreadBadge(
                                            _unreadCounts?.accounts[account.id],
                                          ),
                                          largeText: largeText,
                                          onTap: () => widget.onSelectAccount(
                                            account.id,
                                          ),
                                        ),
                                    ];
                                    if (PebbleTouch.enabled && !largeText && constraints.maxWidth < 600 && tiles.length > 4) {
                                      final width = (constraints.maxWidth * .56).clamp(164.0, 225.0).toDouble();
                                      return SingleChildScrollView(
                                        key: const PageStorageKey('phone-mailboxes-strip'),
                                        scrollDirection: Axis.horizontal,
                                        child: Row(children: [
                                          for (final (i, tile) in tiles.indexed) ...[
                                            if (i > 0) const SizedBox(width: 8),
                                            SizedBox(width: width, child: tile),
                                          ],
                                        ]),
                                      );
                                    }
                                    if (largeText || constraints.maxWidth < 310 || (!PebbleTouch.enabled && constraints.maxWidth < 600)) {
                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          for (
                                            var i = 0;
                                            i < tiles.length;
                                            i++
                                          ) ...[
                                            if (i > 0)
                                              const SizedBox(height: 8),
                                            tiles[i],
                                          ],
                                        ],
                                      );
                                    }
                                    final tileWidth =
                                        (constraints.maxWidth - 8) / 2;
                                    return Wrap(
                                      spacing: 8,
                                      runSpacing: 8,
                                      children: [
                                        for (final tile in tiles)
                                          SizedBox(
                                            width: tileWidth,
                                            child: tile,
                                          ),
                                      ],
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (!showAccountSection || selected != null)
                              Text(
                                selected?.email ?? allMailboxes,
                                key: const ValueKey('selected-mailbox'),
                                style: TextStyle(
                                  fontSize: PebbleType.snippet,
                                  fontWeight: FontWeight.w500,
                                  color: PebbleColors.textSecondary.resolveFrom(context),
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: CupertinoButton(
                                      key: const ValueKey('choose-folder'),
                                      borderRadius: BorderRadius.circular(
                                        PebbleRadius.md,
                                      ),
                                      alignment:
                                          AlignmentDirectional.centerStart,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 0,
                                        vertical: 6,
                                      ),
                                      onPressed: () => _chooseFolder(chinese),
                                      child: Row(
                                        children: [
                                          Flexible(
                                            child: Text(
                                              widget.view ==
                                                          MailboxView.folders &&
                                                      selected != null
                                                  ? '${chinese ? '文件夹' : 'Folders'}: $title'
                                                  : '${chinese ? '邮件视图' : 'Mail view'}: $title',
                                              style: TextStyle(
                                                fontSize: PebbleType.subject,
                                                color: CupertinoColors.label
                                                    .resolveFrom(context),
                                              ),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                          const SizedBox(width: 4),
                                          Icon(
                                            CupertinoIcons.chevron_down,
                                            size: 11,
                                            color: PebbleColors.textSecondary
                                                .resolveFrom(context),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  if (widget.onSync != null) ...[
                                    const SizedBox(width: 8),
                                    CupertinoButton(
                                      key: const ValueKey(
                                        'sync-selected-mailbox',
                                      ),
                                      borderRadius: BorderRadius.circular(
                                        PebbleRadius.md,
                                      ),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 6,
                                      ),
                                      foregroundColor: CupertinoColors.label
                                          .resolveFrom(context),
                                      onPressed: widget.syncing
                                          ? null
                                          : widget.onSync,
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(
                                            CupertinoIcons.arrow_2_circlepath,
                                            size: 13,
                                          ),
                                          const SizedBox(width: 4),
                                          Text(
                                            widget.syncing
                                                ? (chinese
                                                      ? '正在同步…'
                                                      : 'Syncing…')
                                                : (chinese
                                                      ? '同步此邮箱'
                                                      : 'Sync this mailbox'),
                                            style: const TextStyle(
                                              fontSize: PebbleType.subject,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              if (widget.onSync != null) ...[
                                if (widget.syncing && progressText != null)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 6),
                                    child: Semantics(
                                      liveRegion: true,
                                      child: Text(progressText),
                                    ),
                                  ),
                                if (widget.syncSucceeded != null || widget.gmailReconnect)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 6),
                                    child: Semantics(
                                      liveRegion: true,
                                      child: Text(
                                        widget.gmailReconnect
                                          ? (chinese?'Google 登录已失效，请在“账户名称与标签”中重新授权原邮箱。':'Google sign-in expired. Reconnect this mailbox in Account names.')
                                          : widget.syncSucceeded!
                                            ? (chinese
                                                  ? '此邮箱已同步。'
                                                  : 'Mailbox synced.')
                                            : (chinese
                                                  ? '未能完成同步，请检查连接后重试。'
                                                  : 'Sync did not finish. Check the connection and retry.'),
                                      ),
                                    ),
                                  ),
                              ],
                              if (widget.view == MailboxView.snoozed) ...[
                                const SizedBox(height: 8),
                                Text(
                                  chinese
                                      ? '允许资料库更改后，应用运行时会恢复到期提醒；可在邮件整理中提前恢复。'
                                      : 'Reminders wake while the app runs with profile changes enabled. Open message organization to wake one early.',
                                  style: TextStyle(
                                    fontSize: PebbleType.snippet,
                                    color: PebbleColors.textSecondary
                                        .resolveFrom(context),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                      if (_labelFailures.isNotEmpty)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 8,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  chinese ? '部分标签未能加载，邮件仍可阅读。' : 'Some labels could not be loaded. Mail is still available.',
                                ),
                                CupertinoButton(
                                  key: const ValueKey('retry-message-labels'),
                                  onPressed: _loadingLabels.isEmpty
                                      ? _retryLabels
                                      : null,
                                  child: Text(
                                    chinese ? '重试标签' : 'Retry labels',
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                SliverPadding(
                  padding: EdgeInsets.symmetric(horizontal: side),
                  sliver: SliverMainAxisGroup(
                    slivers: [
                      SliverToBoxAdapter(child: SizedBox(key: _listStart)),
                      SliverList.builder(
                        itemCount: items.length,
                        itemBuilder: (context, index) {
                          final item = items[index];
                          if (item is _MailboxGroupHeader) return item;
                          final message = item as MessagePreview;
                          final request = _request;
                          final row = MailboxMessageRow(
                            key: ValueKey('message-${message.id}'),
                            message: message,
                            hideReadState: _sentView || _draftView,
                            resumeDraft: _draftView && !_selecting && widget.actions != null && widget.profileDirectory != null,
                            labels: _labels[message.id] ?? const [],
                            accountColor: selected == null
                                ? savedAccountColor(
                                    available
                                        .where(
                                          (account) =>
                                              account.id == message.accountId,
                                        )
                                        .firstOrNull
                                        ?.color,
                                  )
                                : null,
                            onToggleStar: () => _rowAction(
                              message,
                              message.isStarred
                                  ? MailBatchAction.unstar
                                  : MailBatchAction.star,
                            ),
                            onArchive: () =>
                                _rowAction(message, MailBatchAction.archive),
                            onDelete: () =>
                                _rowAction(message, MailBatchAction.delete),
                            keyboardSelected:
                                desktopCommandsSupported &&
                                !_selecting &&
                                _keyboardMessageId == message.id,
                            onFocusChange: (focused) {
                              if (focused &&
                                  mounted &&
                                  desktopCommandsSupported &&
                                  !_selecting &&
                                  request == _request) {
                                setState(() => _keyboardMessageId = message.id);
                              }
                            },
                            onPressed:
                                widget.view != MailboxView.folders &&
                                    message.readerFolderId == null
                                ? null
                                : () {
                                    _openMessage(message, request);
                                  },
                            chinese: chinese,
                            accountEmail: selected == null
                                ? available
                                      .where(
                                        (account) =>
                                            account.id == message.accountId,
                                      )
                                      .firstOrNull
                                      ?.email
                                : null,
                          );
                          final content = !_selecting
                              ? row
                              : Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    CupertinoButton(
                                      minimumSize: const Size(44, 44),
                                      padding: const EdgeInsets.all(12),
                                      onPressed: _batchBusy || _busy
                                          ? null
                                          : () => setState(() {
                                              if (!_selected.remove(
                                                    message.id,
                                                  ) &&
                                                  _selected.length < 1000) {
                                                _selected.add(message.id);
                                              }
                                            }),
                                      child: Icon(
                                        _selected.contains(message.id)
                                            ? CupertinoIcons
                                                  .check_mark_circled_solid
                                            : CupertinoIcons.circle,
                                        semanticLabel:
                                            '${_selected.contains(message.id) ? (chinese ? '取消选择' : 'Deselect') : (chinese ? '选择' : 'Select')} ${message.subject}',
                                      ),
                                    ),
                                    Expanded(child: row),
                                  ],
                                );
                          final swiped = _swipeEnabled && !_selecting
                              ? PebbleSwipeActions(
                                  actions: [
                                    PebbleSwipeAction(
                                      icon: CupertinoIcons.archivebox,
                                      label: chinese ? '归档' : 'Archive',
                                      onPressed: () => _rowAction(
                                        message,
                                        MailBatchAction.archive,
                                      ),
                                    ),
                                    PebbleSwipeAction(
                                      icon: message.isStarred
                                          ? CupertinoIcons.star_fill
                                          : CupertinoIcons.star,
                                      label: chinese ? '星标' : 'Star',
                                      color: PebbleColors.star,
                                      onPressed: () => _rowAction(
                                        message,
                                        message.isStarred
                                            ? MailBatchAction.unstar
                                            : MailBatchAction.star,
                                      ),
                                    ),
                                    PebbleSwipeAction(
                                      icon: CupertinoIcons.trash,
                                      label: chinese ? '删除' : 'Delete',
                                      color: PebbleColors.danger,
                                      onPressed: () => _rowAction(
                                        message,
                                        MailBatchAction.delete,
                                      ),
                                    ),
                                  ],
                                  child: content,
                                )
                              : content;
                          return KeyedSubtree(
                            key: _rowKeys[message.id],
                            child: swiped,
                          );
                        },
                      ),
                      if (_messages.isEmpty)
                        _status(
                          context,
                          busy: _busy,
                          title: _error
                              ? (chinese
                                    ? '无法读取本地邮件'
                                    : 'Local mail unavailable')
                              : switch (widget.view) {
                                  MailboxView.starred =>
                                    chinese
                                        ? '还没有本地星标邮件'
                                        : 'No local starred messages',
                                  MailboxView.snoozed =>
                                    chinese
                                        ? '没有稍后处理的邮件'
                                        : 'No snoozed messages',
                                  MailboxView.folders =>
                                    chinese
                                        ? '此文件夹没有本地邮件'
                                        : 'No local messages in this folder',
                                },
                          detail: _error
                              ? (chinese
                                    ? '请检查现有资料库的访问权限，然后重试。'
                                    : 'Check access to the existing profile, then retry.')
                              : restoreHint ?? (widget.view == MailboxView.snoozed
                              ? (chinese
                                    ? '已有的稍后处理记录会显示在这里。'
                                    : 'Existing snoozes appear here.')
                              : widget.onSync != null
                              ? (chinese
                                    ? '可以同步此邮箱来下载邮件。'
                                    : 'Sync this mailbox to download messages.')
                              : (chinese
                                    ? '选择一个邮箱后可同步。'
                                    : 'Select a mailbox to sync it.')),
                          onRetry: _error ? _reloadMailbox : selected != null && restoredNeedsSync && !restoredNeedsLogin && !widget.syncing ? widget.onSync : null,
                          actionLabel: !_error && selected != null && restoredNeedsSync && !restoredNeedsLogin && widget.onSync != null ? (chinese ? '下载服务器邮件' : 'Download server mail') : null,
                          chinese: chinese,
                        )
                      else
                        SliverToBoxAdapter(
                          child: SafeArea(
                            top: false,
                            child: Padding(
                              padding: const EdgeInsets.all(20),
                              child: _busy
                                  ? const SizedBox.shrink()
                                  : _hasMore || _error
                                  ? Column(
                                      children: [
                                        if (_error)
                                          Text(
                                            chinese ? '加载失败，已读取的邮件仍保留。' : 'Could not load more. Your loaded messages are still here.',
                                          ),
                                        CupertinoButton(
                                          onPressed: () {
                                            if (!_busy) _loadPage(_request);
                                          },
                                          child: Text(
                                            _error
                                                ? (chinese ? '重试' : 'Retry')
                                                : (chinese
                                                      ? '加载更多'
                                                      : 'Load more'),
                                          ),
                                        ),
                                      ],
                                    )
                                  : const SizedBox.shrink(),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ] else if (setup != null)
                _status(
                  context,
                  busy: loading || _creatingFirstProfile,
                  title: chinese ? '设置本机资料库' : 'Set up your local profile',
                  detail: _setupFailed
                      ? (chinese ? '资料库未能创建，请重试。' : 'Setup did not finish. You can try again.')
                      : (chinese ? '此 iPhone 上还没有邮件资料库。创建后即可添加邮箱。'
                          : 'This iPhone has no mail profile yet. Create one to add a mailbox.'),
                  actionLabel: chinese ? '创建本机资料库' : 'Create local profile',
                  onRetry: () => _createFirstProfile(setup),
                  chinese: chinese,
                )
              else
                _status(
                  context,
                  busy: loading,
                  title: accounts.hasError
                      ? (chinese ? '无法读取现有资料库' : 'Existing profile unavailable')
                      : (chinese ? '资料库中还没有账户' : 'No accounts in this profile'),
                  detail: accounts.hasError
                      ? (chinese
                            ? '请检查现有资料库及其访问权限，然后重试。'
                            : 'Check the existing profile and access permissions, then retry.')
                      : (chinese
                            ? '可在设置的「账户名称与标签」中添加邮箱。'
                            : 'Add a mailbox in Settings under Account names and labels.'),
                  onRetry: accounts.hasError ? widget.onReload : null,
                  chinese: chinese,
                ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _status(
    BuildContext context, {
    required bool busy,
    required String title,
    required String detail,
    required bool chinese,
    VoidCallback? onRetry,
    String? actionLabel,
  }) => SliverFillRemaining(
    hasScrollBody: false,
    child: SafeArea(
      top: false,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: busy
              ? Semantics(
                  label: chinese ? '正在读取' : 'Loading',
                  child: CupertinoActivityIndicator(
                    animating: ModalRoute.isCurrentOf(context) ?? true,
                  ),
                )
              : PebbleTouch.enabled
              ? PebbleTouchState(
                  icon: actionLabel != null ? CupertinoIcons.envelope_open : onRetry == null ? CupertinoIcons.tray : CupertinoIcons.exclamationmark_circle,
                  title: title, detail: detail,
                  actionLabel: onRetry == null ? null : actionLabel ?? (chinese ? '重试' : 'Retry'),
                  onAction: onRetry,
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      onRetry == null
                          ? CupertinoIcons.tray
                          : CupertinoIcons.exclamationmark_circle,
                      size: 38,
                      color: CupertinoTheme.of(context).primaryColor,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      title,
                      textAlign: TextAlign.center,
                      style: CupertinoTheme.of(context)
                          .textTheme
                          .navTitleTextStyle,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      detail,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: CupertinoColors.secondaryLabel.resolveFrom(
                          context,
                        ),
                      ),
                    ),
                    if (onRetry != null)
                      CupertinoButton(
                        onPressed: onRetry,
                        child: Text(actionLabel ?? (chinese ? '重试' : 'Retry')),
                      ),
                  ],
                ),
        ),
      ),
    ),
  );
}

/// Mail list row rebuilt to the legacy UI metrics (UI_PARITY_AUDIT.md §2.3):
/// 76px three-line layout at 13/12.5/12px, the sender always semibold, the
/// subject carrying the unread weight, a 6px accent dot after the sender
/// name, time as HH:mm today / month-day otherwise, label chips inline, a
/// 3px account colour bar in the unified inbox, and a hover action bar on
/// desktop. Extra rows (snooze wake time) may grow the height.
class MailboxMessageRow extends StatefulWidget {
  const MailboxMessageRow({
    super.key,
    required this.message,
    required this.chinese,
    required this.onPressed,
    this.accountEmail,
    this.accountColor,
    this.labels = const [],
    this.keyboardSelected = false,
    this.onFocusChange,
    this.onToggleStar,
    this.onArchive,
    this.onDelete,
    this.highlightQuery,
    this.hideReadState = false,
    this.resumeDraft = false,
  });

  final MessagePreview message;
  final bool hideReadState;
  final bool resumeDraft;
  final bool chinese;
  final VoidCallback? onPressed;
  final String? accountEmail;
  final Color? accountColor;
  final List<MailLabel> labels;
  final bool keyboardSelected;
  final ValueChanged<bool>? onFocusChange;
  final VoidCallback? onToggleStar;
  final VoidCallback? onArchive;
  final VoidCallback? onDelete;
  final String? highlightQuery;

  @override
  State<MailboxMessageRow> createState() => _MailboxMessageRowState();
}

class _MailboxMessageRowState extends State<MailboxMessageRow> {
  var _hovered = false;

  MessagePreview get message => widget.message;
  bool get chinese => widget.chinese;

  String _date(BuildContext context, int seconds, {bool includeTime = false}) {
    try {
      if (seconds < -8640000000000 || seconds > 8640000000000) return '';
      final date = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
      final language = CupertinoLocalizations.of(context);
      final day = language.datePickerMediumDate(date);
      if (!includeTime) return day;
      final year = language.datePickerYear(date.year);
      final dated = switch (language.datePickerDateOrder) {
        DatePickerDateOrder.dmy || DatePickerDateOrder.mdy => '$day $year',
        DatePickerDateOrder.ymd || DatePickerDateOrder.ydm => '$year $day',
      };
      return '$dated ${language.datePickerHour(date.hour)}:${language.datePickerMinute(date.minute)}';
    } on ArgumentError {
      return '';
    }
  }

  /// Renders [text] with the legacy search <mark> treatment (accent
  /// background, white text) on every case-insensitive occurrence of the
  /// whitespace-separated terms in [MailboxMessageRow.highlightQuery].
  Widget _rowText(String text, TextStyle style, {int maxLines = 1}) {
    final query = widget.highlightQuery?.trim() ?? '';
    if (query.isEmpty) {
      return Text(
        text,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }
    final terms = query
        .split(RegExp(r'\s+'))
        .where((term) => term.isNotEmpty)
        .toList();
    if (terms.isEmpty) {
      return Text(
        text,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }
    final pattern = RegExp(
      terms.map(RegExp.escape).join('|'),
      caseSensitive: false,
    );
    final spans = <TextSpan>[];
    var last = 0;
    for (final match in pattern.allMatches(text)) {
      if (match.start > last) {
        spans.add(TextSpan(text: text.substring(last, match.start)));
      }
      spans.add(
        TextSpan(
          text: match.group(0),
          style: TextStyle(
            backgroundColor: PebbleColors.accent,
            color: Color(0xFFFFFFFF),
          ),
        ),
      );
      last = match.end;
    }
    if (last < text.length) {
      spans.add(TextSpan(text: text.substring(last)));
    }
    return Text.rich(
      TextSpan(style: style, children: spans),
      maxLines: maxLines,
      overflow: TextOverflow.ellipsis,
    );
  }

  /// Legacy list timestamp: HH:mm for today, month + day otherwise.
  String _listDate(int seconds) {
    try {
      if (seconds < -8640000000000 || seconds > 8640000000000) return '';
      final date = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
      final now = DateTime.now();
      String two(int value) => value.toString().padLeft(2, '0');
      if (date.year == now.year &&
          date.month == now.month &&
          date.day == now.day) {
        return '${two(date.hour)}:${two(date.minute)}';
      }
      if (chinese) return '${date.month}月${date.day}日';
      const months = [
        'Jan',
        'Feb',
        'Mar',
        'Apr',
        'May',
        'Jun',
        'Jul',
        'Aug',
        'Sep',
        'Oct',
        'Nov',
        'Dec',
      ];
      return '${months[date.month - 1]} ${date.day}';
    } on ArgumentError {
      return '';
    }
  }

  /// 发件人首字母头像用字（与详情页头部同一套规则）。
  String _initials(String name, String address) {
    final source = name.trim().isNotEmpty
        ? name.trim()
        : address.split('@').first.trim();
    final words = source
        .split(RegExp(r'[\s._+\-]+'))
        .where((word) => word.isNotEmpty)
        .toList();
    if (words.isEmpty) return '?';
    final head = words.first.characters.first;
    if (RegExp(r'[\u3400-\u9fff\uf900-\ufaff\u3040-\u30ff\uac00-\ud7af]')
        .hasMatch(head)) {
      return head;
    }
    return (words.length > 1
            ? '$head${words[1].characters.first}'
            : words.first.characters.take(2).join())
        .toUpperCase();
  }

  Widget _labelChip(MailLabel label, Color fallback) {
    final color = savedAccountColor(label.color) ?? fallback;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 120),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.13),
          borderRadius: BorderRadius.circular(PebbleRadius.xs),
        ),
        child: Text(
          label.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: color,
            fontSize: 11,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final visuallyRead = widget.hideReadState || message.isRead;
    final textColor = PebbleColors.text.resolveFrom(context);
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final tertiary = PebbleColors.textTertiary.resolveFrom(context);
    final customLabels = widget.labels
        .where((label) => !label.isSystem)
        .toList();
    final until = message.snoozedUntilSeconds;
    final wakeTime = until == null
        ? ''
        : _date(context, until.toInt(), includeTime: true);
    final hasHoverActions =
        widget.onToggleStar != null ||
        widget.onArchive != null ||
        widget.onDelete != null;
    final background = widget.keyboardSelected
        ? PebbleColors.accent.withValues(alpha: 0.12)
        : _hovered
        ? PebbleColors.hover.resolveFrom(context)
        : visuallyRead
        ? null
        : PebbleColors.unreadTint.resolveFrom(context);
    final senderName = message.fromName.trim().isEmpty
        ? message.fromAddress
        : message.fromName;
    final avatarSize = PebbleTouch.enabled ? 38.0 : 32.0;
    final avatarColor =
        widget.accountColor ?? PebbleColors.accent.resolveFrom(context);
    final touch = PebbleTouch.enabled;
    final avatarPaper = PebbleTouch.wash(context, avatarColor, .09);
    final rowPaddingV = touch ? 12.0 : PebbleDensity.rowPaddingV(context);
    return MergeSemantics(
      child: Semantics(
        selected: widget.keyboardSelected ? true : null,
        liveRegion: widget.keyboardSelected,
        label: widget.hideReadState ? null : visuallyRead
            ? (chinese ? '已读' : 'Read')
            : (chinese ? '未读' : 'Unread'),
        child: CupertinoButton(
          padding: EdgeInsets.zero,
          foregroundColor: textColor,
          alignment: AlignmentDirectional.centerStart,
          onPressed: widget.onPressed,
          onFocusChange: widget.onFocusChange,
          child: MouseRegion(
            onEnter: (_) {
              if (!_hovered) setState(() => _hovered = true);
            },
            onExit: (_) {
              if (_hovered) setState(() => _hovered = false);
            },
            child: Stack(
              children: [
                Container(
                  constraints: BoxConstraints(
                    minHeight: PebbleDensity.rowMinHeight(context),
                  ),
                  decoration: BoxDecoration(
                    color: background,
                    borderRadius: widget.keyboardSelected || _hovered ? BorderRadius.circular(PebbleRadius.control) : null,
                    border: widget.keyboardSelected || _hovered ? null : Border(
                      bottom: BorderSide(
                        color: PebbleColors.border.resolveFrom(context),
                        width: 0.5,
                      ),
                    ),
                  ),
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      10,
                      rowPaddingV,
                      PebbleDensity.rowPaddingH(context),
                      rowPaddingV,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 7),
                          child: SizedBox(
                            width: 8,
                            height: 8,
                            child: visuallyRead
                                ? null
                                : DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: PebbleColors.accent,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          width: avatarSize,
                          height: avatarSize,
                          decoration: BoxDecoration(
                            color: avatarPaper,
                            shape: BoxShape.circle,
                          ),
                          child: Center(
                            child: Text(
                              _initials(
                                message.fromName,
                                message.fromAddress,
                              ),
                              textScaler: TextScaler.noScaling,
                              style: TextStyle(
                                color: PebbleTouch.ink(avatarColor, avatarPaper),
                                fontSize: avatarSize * 0.38,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    flex: 3,
                                    child: _rowText(
                                      widget.resumeDraft ? (chinese ? '继续写' : 'Continue draft') : senderName,
                                      TextStyle(
                                        color: widget.resumeDraft ? PebbleTouch.ink(avatarColor, PebbleColors.main.resolveFrom(context)) : textColor,
                                        fontSize: touch ? 16 : PebbleDensity.sender(context),
                                        fontWeight: visuallyRead
                                            ? (touch ? FontWeight.w500 : FontWeight.w400)
                                            : (touch ? FontWeight.w700 : FontWeight.w600),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    flex: 2,
                                    fit: FlexFit.tight,
                                    child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                                  if (message.hasAttachments || message.isStarred) ...[
                                    if (message.hasAttachments)
                                      Icon(
                                        CupertinoIcons.paperclip,
                                        size: 13,
                                        color: tertiary,
                                      ),
                                    if (message.isStarred)
                                      const Icon(
                                        CupertinoIcons.star_fill,
                                        size: 13,
                                        color: PebbleColors.star,
                                      ),
                                    const SizedBox(width: 6),
                                  ],
                                  Flexible(child: Text(
                                        _listDate(message.dateSeconds.toInt()),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: secondary,
                                          fontSize: PebbleDensity.meta(context),
                                          fontWeight: visuallyRead ? FontWeight.w400 : FontWeight.w500,
                                        ),
                                      )),
                                    ]),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 3),
                              _rowText(
                                message.subject.trim().isEmpty
                                    ? (chinese ? '（无主题）' : '(No subject)')
                                    : message.subject,
                                TextStyle(
                                  color: textColor,
                                  fontSize: touch ? 15 : PebbleDensity.subject(context),
                                  fontWeight: visuallyRead
                                      ? FontWeight.w400
                                      : FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 2),
                              _rowText(
                                message.snippet,
                                TextStyle(
                                  color: secondary,
                                  fontSize: touch ? 14 : PebbleDensity.snippet(context),
                                  height: 1.4,
                                ),
                                maxLines: PebbleDensity.snippetLines(context),
                              ),
                              if (customLabels.isNotEmpty ||
                                  wakeTime.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    if (customLabels.isNotEmpty)
                                      ConstrainedBox(
                                        constraints: const BoxConstraints(
                                          maxWidth: 240,
                                        ),
                                        child: Row(
                                          key: ValueKey(
                                            'message-labels-${message.id}',
                                          ),
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            for (final label in customLabels
                                                .take(2))
                                              Flexible(
                                                child: _labelChip(
                                                  label,
                                                  secondary,
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    if (wakeTime.isNotEmpty)
                                      Text(
                                        chinese
                                            ? '恢复时间：$wakeTime'
                                            : 'Snoozed until $wakeTime',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: secondary,
                                          fontSize: PebbleDensity.meta(
                                            context,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (_hovered && hasHoverActions)
                  Positioned(
                    right: 10,
                    top: 8,
                    child: Container(
                      decoration: BoxDecoration(
                        color: PebbleColors.card.resolveFrom(context),
                        border: Border.all(
                          color: PebbleColors.border.resolveFrom(context),
                        ),
                        borderRadius: BorderRadius.circular(PebbleRadius.sm),
                        boxShadow: PebbleShadows.popover,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (widget.onArchive != null)
                            _HoverAction(
                              icon: CupertinoIcons.archivebox,
                              label: chinese ? '归档' : 'Archive',
                              onTap: widget.onArchive!,
                            ),
                          if (widget.onDelete != null)
                            _HoverAction(
                              icon: CupertinoIcons.trash,
                              label: chinese ? '删除' : 'Delete',
                              onTap: widget.onDelete!,
                            ),
                          if (widget.onToggleStar != null)
                            _HoverAction(
                              icon: message.isStarred
                                  ? CupertinoIcons.star_fill
                                  : CupertinoIcons.star,
                              label: chinese ? '星标' : 'Star',
                              onTap: widget.onToggleStar!,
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
    );
  }
}

/// 列表日期分组头（2026-12-08 新增）：今天 / 昨天 / 更早 + 组内未读数。
class _MailboxGroupHeader extends StatelessWidget {
  const _MailboxGroupHeader({required this.bucket, required this.unread});

  final int bucket;
  final int unread;

  @override
  Widget build(BuildContext context) {
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    final tertiary = PebbleColors.textTertiary.resolveFrom(context);
    final label = switch (bucket) {
      0 => chinese ? '今天' : 'Today',
      1 => chinese ? '昨天' : 'Yesterday',
      _ => chinese ? '更早' : 'Earlier',
    };
    if(PebbleTouch.enabled) return Semantics(header:true,child:Padding(padding:const EdgeInsets.fromLTRB(18,15,16,6),
      child:Wrap(alignment:WrapAlignment.spaceBetween,crossAxisAlignment:WrapCrossAlignment.center,spacing:8,children:[
        Text(label,style:TextStyle(fontSize:14,fontWeight:FontWeight.w600,color:tertiary)),
        if(unread>0)Text(chinese?'$unread 封未读':'$unread unread',style:TextStyle(fontSize:13,color:PebbleColors.textSecondary.resolveFrom(context))),
      ])));
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
      child: Row(
        children: [
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: tertiary,
                fontSize: PebbleDensity.meta(context),
                fontWeight: FontWeight.w600,
                letterSpacing: 0.4,
              ),
            ),
          ),
          if (unread > 0) ...[
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                chinese ? '$unread 封未读' : '$unread unread',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: PebbleColors.accent,
                  fontSize: PebbleDensity.meta(context),
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _HoverAction extends StatelessWidget {
  const _HoverAction({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(7),
          child: Icon(
            icon,
            size: 14,
            color: PebbleColors.textSecondary.resolveFrom(context),
          ),
        ),
      ),
    );
  }
}
