import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';

import 'mailbox_page.dart' show AdjacentMailboxMessage, MailboxMessageRow;
import 'mobile_search_header.dart';
import 'pebble_touch.dart';
import 'pebble_tokens.dart';
import 'rust_api.dart';
import 'mail_actions.dart';
import 'profile_accounts.dart';
import 'profile_editing_consent.dart';
import 'shell_commands.dart';
import 'shortcut_bindings.dart';

part 'mail_search_mac.dart';

typedef SearchMessages = Future<MessagePage> Function({
  required String? accountId,
  required String query,
});

class MailSearchPage extends StatefulWidget {
  const MailSearchPage({
    super.key,
    required this.accounts,
    required this.accountId,
    required this.source,
    required this.searchMessages,
    required this.onSelectAccount,
    required this.onOpenMessage,
    this.profileDirectory,
    this.actions,
    this.queryFocusNode,
    this.seedQuery,
    this.searchAdvanced = searchAdvancedProfileMessages,
    this.onOpenMessageInList,
  });

  final List<AccountSummary> accounts;
  final String? accountId;
  final Object source;
  final SearchMessages searchMessages;
  final ValueChanged<String?> onSelectAccount;
  final ValueChanged<MessagePreview> onOpenMessage;
  final void Function(MessagePreview, AdjacentMailboxMessage)?
  onOpenMessageInList;
  final String? profileDirectory;
  final ProfileMailActions? actions;
  final FocusNode? queryFocusNode;
  final ValueNotifier<String?>? seedQuery;
  final Future<MessagePage> Function({
    required String? accountId,
    required AdvancedMailSearch query,
  })
  searchAdvanced;

  @override
  State<MailSearchPage> createState() => _MailSearchPageState();
}

class _MailSearchPageState extends State<MailSearchPage> {
  final _keyboardFocus = FocusNode(debugLabel: 'Search results');
  final _scroll = ScrollController();
  final _listStart = GlobalKey();
  final _rowKeys = <String, GlobalKey>{};
  String? _keyboardMessageId;
  var _keyboardGeneration = 0;
  var _keyboardActive = false;
  var _openingMessage = false;
  final _query = TextEditingController();
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _subject = TextEditingController();
  final _dateFrom = TextEditingController();
  final _dateTo = TextEditingController();
  bool? _attachment;
  FolderSummary? _folder;
  var _advanced = false;
  var _rebuilding = false;
  String? _indexStatus;
  MessagePage? _page;
  var _revision = 0;
  var _loading = false;
  var _failed = false;
  var _choosing = false;

  AccountSummary? get _selected => widget.accounts
      .where((account) => account.id == widget.accountId)
      .firstOrNull;

  bool get _canSearch =>
      widget.accounts.isNotEmpty &&
      (widget.accountId == null || _selected != null);

  bool _canOpen(MessagePreview message) =>
      message.readerFolderId != null &&
      (widget.accountId == null || message.accountId == widget.accountId) &&
      widget.accounts.any((account) => account.id == message.accountId);

  bool get _keyboardCurrent =>
      mounted &&
      _canSearch &&
      !_loading &&
      !_rebuilding &&
      !_choosing &&
      TickerMode.valuesOf(context).enabled &&
      desktopShortcutContextAllowed(context);

  void _focusResults(int revision) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scheduleMicrotask(() {
        if (!mounted ||
            !desktopCommandsSupported ||
            !_canSearch ||
            _loading ||
            _rebuilding ||
            _choosing ||
            !TickerMode.valuesOf(context).enabled ||
            ModalRoute.of(context)?.isCurrent != true ||
            revision != _revision ||
            _page == null) {
          return;
        }
        if (!_keyboardFocus.hasPrimaryFocus) _keyboardFocus.requestFocus();
        final id = _keyboardMessageId;
        if (id != null) unawaited(_revealKeyboardRow(id));
      });
    });
  }

  Future<void> _revealKeyboardRow(String id) {
    final revision = _revision;
    final generation = ++_keyboardGeneration;
    return revealLoadedMailRow(
      id: id,
      ids: _page?.messages.map((message) => message.id).toList() ?? const [],
      rowKeys: _rowKeys,
      listStart: _listStart,
      scroll: _scroll,
      isCurrent: () =>
          _keyboardCurrent &&
          _keyboardFocus.hasPrimaryFocus &&
          revision == _revision &&
          generation == _keyboardGeneration &&
          id == _keyboardMessageId,
    );
  }

  void _openResult(MessagePreview message, int revision) {
    if (!mounted ||
        revision != _revision ||
        !_canSearch ||
        _loading ||
        _rebuilding ||
        _choosing ||
        _openingMessage ||
        !_canOpen(message)) {
      return;
    }
    _keyboardGeneration++;
    _openingMessage = true;
    setState(() => _keyboardMessageId = message.id);
    try {
      final openInList = desktopCommandsSupported
          ? widget.onOpenMessageInList
          : null;
      if (openInList == null) {
        widget.onOpenMessage(message);
      } else {
        final page = _page;
        if (page == null) return;
        final messages = List<MessagePreview>.of(page.messages);
        _keyboardFocus.requestFocus();
        openInList(message, (current, offset) {
          if (!mounted ||
              revision != _revision ||
              !identical(page, _page) ||
              !_canSearch ||
              _loading ||
              _rebuilding ||
              _choosing ||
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

  KeyEventResult _resultKey(KeyEvent event) {
    final messages = _page?.messages;
    if (!_keyboardCurrent || messages == null || messages.isEmpty) {
      return KeyEventResult.ignored;
    }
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
    final current = messages.indexWhere(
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
              .clamp(0, messages.length - 1)
              .toInt();
    final message = messages[index];
    if (open) {
      _openResult(message, _revision);
    } else {
      setState(() => _keyboardMessageId = message.id);
      _keyboardFocus.requestFocus();
      unawaited(_revealKeyboardRow(message.id));
    }
    return KeyEventResult.handled;
  }

  void _discardResults() {
    _revision++;
    _keyboardGeneration++;
    _keyboardMessageId = null;
    _rowKeys.clear();
    _loading = false;
    _failed = false;
    _page = null;
  }

  @override
  void initState() {
    super.initState();
    widget.seedQuery?.addListener(_takeSeedQuery);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _takeSeedQuery();
    });
  }

  /// A query submitted from the inbox search row arrives through
  /// [MailSearchPage.seedQuery]: adopt it and run the search immediately.
  void _takeSeedQuery() {
    final seed = widget.seedQuery;
    final value = seed?.value;
    if (seed == null || value == null || value.isEmpty) return;
    seed.value = null;
    _query.text = value;
    unawaited(_search(unfocus: false));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = TickerMode.valuesOf(context).enabled;
    if (active && !_keyboardActive) _focusResults(_revision);
    _keyboardActive = active;
  }

  @override
  void didUpdateWidget(MailSearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.source != oldWidget.source ||
        widget.accountId != oldWidget.accountId ||
        widget.accounts != oldWidget.accounts ||
        widget.actions != oldWidget.actions ||
        widget.searchMessages != oldWidget.searchMessages ||
        widget.searchAdvanced != oldWidget.searchAdvanced ||
        widget.profileDirectory != oldWidget.profileDirectory ||
        !_canSearch) {
      _discardResults();
      _folder = null;
    }
  }

  @override
  void dispose() {
    widget.seedQuery?.removeListener(_takeSeedQuery);
    _keyboardGeneration++;
    _keyboardFocus.dispose();
    _scroll.dispose();
    _query.dispose();
    _from.dispose();
    _to.dispose();
    _subject.dispose();
    _dateFrom.dispose();
    _dateTo.dispose();
    super.dispose();
  }

  Future<void> _search({bool unfocus = true}) async {
    final query = _query.text.trim();
    if (!_canSearch ||
        _loading ||
        _rebuilding ||
        (!_advanced && query.isEmpty)) {
      return;
    }
    if (unfocus) FocusScope.of(context).unfocus();
    final accountId = widget.accountId;
    setState(() {
      _discardResults();
      _loading = true;
    });
    final revision = _revision;
    try {
      int? date(String value, bool end) {
        if (value.trim().isEmpty) return null;
        final raw = value.trim();
        if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(raw)) {
          throw const FormatException();
        }
        final parsed = DateTime.parse(raw);
        if (parsed.toIso8601String().substring(0, 10) != raw) {
          throw const FormatException();
        }
        final local = end
            ? DateTime(
                parsed.year,
                parsed.month,
                parsed.day + 1,
              ).subtract(const Duration(seconds: 1))
            : parsed;
        return local.millisecondsSinceEpoch ~/ 1000;
      }

      String? optional(String value) =>
          value.trim().isEmpty ? null : value.trim();
      final page = _advanced
          ? await widget.searchAdvanced(
              accountId: accountId,
              query: AdvancedMailSearch(
                text: optional(query),
                from: optional(_from.text),
                to: optional(_to.text),
                subject: optional(_subject.text),
                dateFrom: date(_dateFrom.text, false),
                dateTo: date(_dateTo.text, true),
                hasAttachment: _attachment,
                folderId: _folder?.id,
              ),
            )
          : await widget.searchMessages(accountId: accountId, query: query);
      if (!mounted || revision != _revision) return;
      setState(() {
        _loading = false;
        _page = page;
      });
      _focusResults(revision);
    } catch (_) {
      if (!mounted || revision != _revision) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  Future<void> _chooseFolder() async {
    final directory = widget.profileDirectory;
    if (directory == null || _loading || _rebuilding || _choosing) return;
    _choosing = true;
    final revision = _revision;
    try {
      final folders = <FolderSummary>[];
      for (final account in widget.accounts.where(
        (a) => widget.accountId == null || a.id == widget.accountId,
      )) {
        folders.addAll(
          await listFoldersFromProfile(
            profileDir: directory,
            accountId: account.id,
          ),
        );
      }
      if (!mounted || revision != _revision) return;
      final chosen = await showCupertinoModalPopup<({FolderSummary? folder})>(
        context: context,
        builder: (sheet) => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: CupertinoActionSheet(
              title: Text(
                Localizations.localeOf(context).languageCode == 'zh'
                    ? '搜索文件夹'
                    : 'Search folder',
              ),
              actions: [
                CupertinoActionSheetAction(
                  onPressed: () => Navigator.pop(sheet, (folder: null)),
                  child: const Text('All / 全部'),
                ),
                for (final folder in folders)
                  CupertinoActionSheetAction(
                    onPressed: () => Navigator.pop(sheet, (folder: folder)),
                    child: Text(
                      '${widget.accounts.where((a) => a.id == folder.accountId).firstOrNull?.email ?? ''} · ${folder.name}',
                    ),
                  ),
              ],
              cancelButton: CupertinoActionSheetAction(
                onPressed: () => Navigator.pop(sheet),
                child: const Text('Cancel / 取消'),
              ),
            ),
          ),
        ),
      );
      if (mounted && revision == _revision && chosen != null) {
        setState(() {
          _folder = chosen.folder;
          _discardResults();
        });
      }
    } catch (_) {
      if (mounted && revision == _revision) setState(() => _failed = true);
    } finally {
      _choosing = false;
    }
  }

  Future<void> _rebuild() async {
    final directory = widget.profileDirectory;
    final actions = widget.actions;
    if (directory == null || actions == null || _rebuilding || _loading) return;
    setState(() {
      _rebuilding = true;
      _indexStatus = null;
    });
    bool current() =>
        mounted &&
        widget.profileDirectory == directory &&
        identical(actions, widget.actions);
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    try {
      if (!await allowProfileChanges(
        context: context,
        actions: actions,
        directory: directory,
        isCurrent: current,
      )) {
        return;
      }
      final count = await actions.rebuildSearchIndex(
        directory: directory,
        isCurrent: current,
      );
      if (current()) {
        setState(
          () => _indexStatus = zh
              ? '本地索引已重建：$count 封邮件。'
              : 'Local index rebuilt: $count messages.',
        );
      }
    } catch (_) {
      if (current()) {
        setState(
          () => _indexStatus = zh
              ? '无法重建索引，邮件数据未删除。请重试。'
              : 'The index could not be rebuilt. Mail data is retained. Retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _rebuilding = false);
    }
  }

  Future<void> _chooseAccount(bool chinese) async {
    if (_choosing || widget.accounts.isEmpty) return;
    _choosing = true;
    final revision = _revision;
    var handled = false;
    try {
      final selection = await showCupertinoModalPopup<({String? id})>(
        context: context,
        builder: (context) {
          void close([({String? id})? result]) {
            if (handled || ModalRoute.of(context)?.isCurrent != true) return;
            handled = true;
            Navigator.pop(context, result);
          }

          return ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: CupertinoActionSheet(
              title: Text(chinese ? '搜索范围' : 'Search scope'),
              actions: [
                CupertinoActionSheetAction(
                  key: const ValueKey('search-all-mailboxes'),
                  onPressed: () => close((id: null)),
                  child: Text(chinese ? '所有邮箱' : 'All Mailboxes'),
                ),
                for (final account in widget.accounts)
                  CupertinoActionSheetAction(
                    key: ValueKey('search-account-${account.id}'),
                    onPressed: () => close((id: account.id)),
                    child: Text(account.email),
                  ),
              ],
              cancelButton: CupertinoActionSheetAction(
                onPressed: () => close(),
                child: Text(chinese ? '取消' : 'Cancel'),
              ),
            ),
          );
        },
      );
      if (!mounted || revision != _revision || selection == null) return;
      if (selection.id == null ||
          widget.accounts.any((a) => a.id == selection.id)) {
        widget.onSelectAccount(selection.id);
      }
    } finally {
      _choosing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    final ink = CupertinoColors.label.resolveFrom(context);
    final secondary = CupertinoColors.secondaryLabel.resolveFrom(context);
    final page = _page;
    final revision = _revision;
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    final scopeName =
        _selected?.email ??
        (widget.accountId != null
            ? (chinese ? '请选择邮箱' : 'Choose mailbox')
            : (chinese ? '所有邮箱' : 'All Mailboxes'));
    final field = CupertinoSearchTextField(
      key: const ValueKey('mail-search-query'),
      controller: _query,
      padding: EdgeInsetsDirectional.fromSTEB(8, PebbleTouch.enabled ? 13 : 10, 10, PebbleTouch.enabled ? 13 : 10),
      decoration: BoxDecoration(
        color:PebbleColors.sunken.resolveFrom(context),
        borderRadius:BorderRadius.circular(PebbleRadius.control),
      ),
      focusNode: widget.queryFocusNode,
      enabled: _canSearch && !_rebuilding,
      placeholder: chinese ? '搜索主题、正文或发件人' : 'Subject, body, or sender',
      onChanged: (_) => setState(_discardResults),
      onSubmitted: (_) => _search(),
    );
    final scope = CupertinoButton(
      key: const ValueKey('mail-search-scope'),
      foregroundColor: ink,
      sizeStyle: mac ? CupertinoButtonSize.small : CupertinoButtonSize.large,
      color: mac ? PebbleColors.sunken.resolveFrom(context) : null,
      borderRadius: mac ? BorderRadius.circular(PebbleRadius.md) : null,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      onPressed: widget.accounts.isEmpty ? null : () => _chooseAccount(chinese),
      child: mac
          ? _MacToolLabel(
              icon: CupertinoIcons.tray,
              disclosure: true,
              label: scopeName,
            )
          : Text(
              _selected?.email ??
                  (widget.accountId != null
                      ? (chinese ? '请选择邮箱' : 'Choose mailbox')
                      : (chinese ? '所有邮箱' : 'All Mailboxes')),
            ),
    );
    final submit = CupertinoButton(
      key: const ValueKey('mail-search-submit'),
      foregroundColor: mac ? _MacSearchStyle.primaryInk(context) : ink,
      color: mac ? _MacSearchStyle.primaryFill(context) : null,
      sizeStyle: mac ? CupertinoButtonSize.small : CupertinoButtonSize.large,
      minimumSize: mac ? const Size(0, 38) : null,
      borderRadius: mac ? BorderRadius.circular(PebbleRadius.lg) : null,
      padding: EdgeInsets.symmetric(horizontal: mac ? 17 : 8),
      onPressed:
          _canSearch &&
              !_loading &&
              !_rebuilding &&
              (_advanced || _query.text.trim().isNotEmpty)
          ? _search
          : null,
      child: Text(chinese ? '搜索' : 'Search'),
    );
    final toggle = CupertinoButton(
      key: const ValueKey('toggle-advanced-search'),
      foregroundColor: ink,
      color: mac
          ? (_advanced ? PebbleColors.sidebarActive : PebbleColors.sunken)
                .resolveFrom(context)
          : null,
      padding: mac
          ? const EdgeInsets.symmetric(horizontal: 10, vertical: 5)
          : null,
      sizeStyle: mac ? CupertinoButtonSize.small : CupertinoButtonSize.large,
      borderRadius: mac ? BorderRadius.circular(PebbleRadius.md) : null,
      onPressed: _loading || _rebuilding
          ? null
          : () => setState(() {
              _advanced = !_advanced;
              _discardResults();
            }),
      child: mac
          ? _MacToolLabel(
              icon: CupertinoIcons.slider_horizontal_3,
              label: _advanced
                  ? (chinese ? '收起筛选' : 'Hide filters')
                  : (chinese ? '筛选条件' : 'Filters'),
            )
          : Text(
              _advanced
                  ? (chinese ? '收起高级筛选' : 'Hide advanced filters')
                  : (chinese ? '高级筛选' : 'Advanced filters'),
            ),
    );
    Widget advancedFields() => LayoutBuilder(
      builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final columns = mac
            ? ((constraints.maxWidth + 12) / (195 * scale + 12))
                  .floor()
                  .clamp(1, 4)
                  .toInt()
            : (constraints.maxWidth >= 700 ? 4 : 2);
        final cellWidth = (constraints.maxWidth - (columns - 1) * 12) / columns;
        Widget cell(Widget child) => SizedBox(width: cellWidth, child: child);
        Widget choice(IconData icon, String text) => mac
            ? _MacToolLabel(icon: icon, label: text)
            : Text(text, maxLines: 1, overflow: TextOverflow.ellipsis);
        final optionFill = mac ? PebbleColors.card.resolveFrom(context) : null;
        final optionInk = mac ? PebbleColors.text.resolveFrom(context) : null;
        return Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            for (final field in <(String, TextEditingController)>[
              (chinese ? '发件人' : 'From', _from),
              (chinese ? '收件人' : 'To', _to),
              (chinese ? '主题' : 'Subject', _subject),
              (
                chinese ? '起始日期 YYYY-MM-DD' : 'Start date YYYY-MM-DD',
                _dateFrom,
              ),
              (chinese ? '截止日期 YYYY-MM-DD' : 'End date YYYY-MM-DD', _dateTo),
            ])
              cell(
                CupertinoTextField(
                  controller: field.$2,
                  placeholder: field.$1,
                  placeholderStyle: TextStyle(
                    fontWeight: FontWeight.w400,
                    color: mac
                        ? PebbleColors.textSecondary.resolveFrom(context)
                        : CupertinoColors.placeholderText,
                  ),
                  enabled: !_loading && !_rebuilding,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: PebbleColors.card.resolveFrom(context),
                    border: Border.all(
                      color: PebbleColors.border.resolveFrom(context),
                    ),
                    borderRadius: BorderRadius.circular(PebbleRadius.md),
                  ),
                  style: const TextStyle(fontSize: PebbleType.body),
                  onChanged: (_) => setState(_discardResults),
                ),
              ),
            cell(
              CupertinoButton(
                color: optionFill,
                foregroundColor: optionInk,
                sizeStyle: mac
                    ? CupertinoButtonSize.small
                    : CupertinoButtonSize.large,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                onPressed: _loading || _rebuilding
                    ? null
                    : () => setState(() {
                        _attachment = _attachment == null
                            ? true
                            : _attachment == true
                            ? false
                            : null;
                        _discardResults();
                      }),
                child: choice(
                  CupertinoIcons.paperclip,
                  _attachment == null
                      ? (chinese ? '附件：不限' : 'Attachments: any')
                      : _attachment!
                      ? (chinese ? '仅有附件' : 'With attachments')
                      : (chinese ? '仅无附件' : 'Without attachments'),
                ),
              ),
            ),
            if (widget.profileDirectory != null)
              cell(
                CupertinoButton(
                  color: optionFill,
                  foregroundColor: optionInk,
                  sizeStyle: mac
                      ? CupertinoButtonSize.small
                      : CupertinoButtonSize.large,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  onPressed: _loading || _rebuilding ? null : _chooseFolder,
                  child: choice(
                    CupertinoIcons.folder,
                    _folder?.name ?? (chinese ? '文件夹：不限' : 'Folder: any'),
                  ),
                ),
              ),
          ],
        );
      },
    );
    return Focus(
      focusNode: _keyboardFocus,
      onKeyEvent: (_, event) => _resultKey(event),
      onFocusChange: (focused) {
        if (!focused) _keyboardGeneration++;
      },
      child: CupertinoPageScaffold(
        child: NotificationListener<UserScrollNotification>(
          onNotification: (notification) {
            if (notification.direction != ScrollDirection.idle) {
              _keyboardGeneration++;
            }
            return false;
          },
          child: CustomScrollView(
            controller: _scroll,
            slivers: [
              if (mac)
                SliverToBoxAdapter(
                  child: _MacSearchHeader(
                    chinese: chinese,
                    field: field,
                    scope: scope,
                    submit: submit,
                    toggle: toggle,
                    advanced: _advanced,
                    filters: _advanced ? advancedFields() : null,
                    onRebuild:
                        widget.profileDirectory != null &&
                            widget.actions != null
                        ? _rebuild
                        : null,
                    controlsBusy: _loading || _rebuilding,
                    rebuilding: _rebuilding,
                    indexStatus: _indexStatus,
                    hasAccounts: widget.accounts.isNotEmpty,
                    validScope: _canSearch,
                    loading: _loading,
                    failed: _failed,
                    resultCount: page?.messages.length,
                    hasMore: page?.hasMore ?? false,
                  ),
                )
              else ...[
                CupertinoSliverNavigationBar(
                  largeTitle: Text(chinese ? '搜索' : 'Search'),
                  backgroundColor: CupertinoTheme.of(context)
                      .barBackgroundColor,
                ),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (PebbleTouch.enabled)
                          PebbleMobileSearchHeader(
                            field: field,
                            scope: scope,
                            submit: submit,
                            filters: toggle,
                          )
                        else ...[
                          field,
                          OverflowBar(
                            overflowAlignment: OverflowBarAlignment.start,
                            children: [scope, submit],
                          ),
                          toggle,
                        ],
                        if (_advanced) advancedFields(),
                        if (widget.profileDirectory != null &&
                            widget.actions != null)
                          CupertinoButton(
                            key: const ValueKey('rebuild-search-index'),
                            onPressed: _loading || _rebuilding
                                ? null
                                : _rebuild,
                            child: Text(
                              _rebuilding
                                  ? (chinese
                                        ? '正在重建本地索引…'
                                        : 'Rebuilding local index…')
                                  : (chinese
                                        ? '重建本地搜索索引'
                                        : 'Rebuild local search index'),
                            ),
                          ),
                        if (_indexStatus != null)
                          Semantics(
                            liveRegion: true,
                            child: Text(_indexStatus!),
                          ),
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            _loading
                                ? (chinese
                                      ? '正在搜索本地索引…'
                                      : 'Searching the local index…')
                                : _failed
                                ? (chinese
                                      ? '无法搜索。请检查筛选值和日期格式，或重建本地索引后重试。'
                                      : 'Search unavailable. Check filters and date format, or rebuild the local index and retry.')
                                : page == null
                                ? (chinese
                                      ? '搜索已有邮件索引。'
                                      : 'Search the existing mail index.')
                                : page.messages.isEmpty
                                ? (chinese ? '没有找到邮件。' : 'No messages found.')
                                : (chinese ? '按相关性排序' : 'Sorted by relevance'),
                            style: TextStyle(color: secondary),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              SliverToBoxAdapter(child: SizedBox(key: _listStart)),
              if (page != null)
                SliverList.builder(
                  itemCount: page.messages.length,
                  itemBuilder: (context, index) {
                    final message = page.messages[index];
                    return SizedBox(
                      key: _rowKeys.putIfAbsent(message.id, () => GlobalKey()),
                      child: MailboxMessageRow(
                        key: ValueKey('search-message-${message.id}'),
                        message: message,
                        highlightQuery: _query.text,
                        keyboardSelected:
                            desktopCommandsSupported &&
                            _keyboardMessageId == message.id,
                        onFocusChange: (focused) {
                          if (focused &&
                              mounted &&
                              desktopCommandsSupported &&
                              revision == _revision) {
                            setState(() => _keyboardMessageId = message.id);
                          }
                        },
                        chinese: chinese,
                        accountEmail: widget.accountId != null
                            ? null
                            : widget.accounts
                                  .where((a) => a.id == message.accountId)
                                  .firstOrNull
                                  ?.email,
                        onPressed: _canOpen(message)
                            ? () => _openResult(message, revision)
                            : null,
                      ),
                    );
                  },
                ),
              if (page?.hasMore == true)
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                  sliver: SliverToBoxAdapter(
                    child: Text(
                      chinese ? '仅显示靠前结果，请缩小搜索范围。' : 'Only top results are shown. Narrow your search for more specific matches.',
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
