import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_tokens.dart';

import 'compose_navigation.dart';
import 'mail_actions.dart';
import 'rust_api.dart';
import 'remote_drafts_page.dart';

class DraftsPage extends StatefulWidget {
  const DraftsPage({
    super.key,
    required this.directory,
    required this.account,
    required this.actions,
  });
  final String directory;
  final AccountSummary account;
  final ProfileMailActions actions;
  @override
  State<DraftsPage> createState() => _DraftsPageState();
}

class _DraftsPageState extends State<DraftsPage> {
  late final _owner = widget;
  var _invalid = false;
  var _closed = false;
  List<ComposeDraft> _drafts = [];
  var _loading = false;
  var _working = false;
  var _failed = false;
  var _request = 0;
  bool get _current =>
      mounted && !_invalid && !_closed && widget.actions.authorized;

  @override
  void initState() {
    super.initState();
    _owner.actions.addListener(_sessionChanged);
    _load();
  }

  @override
  void didUpdateWidget(covariant DraftsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.directory != _owner.directory ||
        widget.account.id != _owner.account.id ||
        !identical(widget.actions, _owner.actions)) {
      setState(() {
        _invalid = true;
        _request++;
        _drafts = [];
        _failed = true;
        _loading = false;
        _working = false;
      });
    }
  }

  void _sessionChanged() {
    if (!_current && mounted) {
      setState(() {
        _request++;
        _drafts = [];
        _failed = true;
        _loading = false;
        _working = false;
      });
    }
  }

  @override
  void dispose() {
    _closed = true;
    _owner.actions.removeListener(_sessionChanged);
    super.dispose();
  }

  Future<void> _load() async {
    if (!_current || _loading || _working) return;
    final request = ++_request;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final drafts = await widget.actions.listCompose(
        directory: widget.directory,
        accountId: widget.account.id,
        isCurrent: () => _current && request == _request,
      );
      if (_current && request == _request) setState(() => _drafts = drafts);
    } catch (_) {
      if (mounted && request == _request) setState(() => _failed = true);
    } finally {
      if (mounted && request == _request) setState(() => _loading = false);
    }
  }

  Future<void> _browseServer() async {
    if (!_current || _loading || _working) return;
    setState(() => _working = true);
    try {
      final draft = await Navigator.of(context).push<ComposeDraft>(
        CupertinoPageRoute(
          builder: (_) => RemoteDraftsPage(
            directory: _owner.directory,
            account: _owner.account,
            actions: _owner.actions,
            isCurrent: () => _current,
          ),
        ),
      );
      if (!mounted || !_current || draft == null) return;
      await openComposePage(
        context: context,
        directory: _owner.directory,
        account: _owner.account,
        actions: _owner.actions,
        initial: draft,
        isCurrent: () => _current,
      );
    } finally {
      if (mounted) setState(() => _working = false);
      if (_current) await _load();
    }
  }

  Future<void> _open(ComposeDraft draft) async {
    if (_working || _loading || !_current) return;
    setState(() => _working = true);
    await openComposePage(
      context: context,
      directory: widget.directory,
      account: widget.account,
      actions: widget.actions,
      initial: draft,
      isCurrent: () => _current,
    );
    if (!mounted) return;
    setState(() => _working = false);
    if (_current) await _load();
  }

  Future<void> _delete(ComposeDraft draft) async {
    if (_working || _loading || !_current || draft.draftId == null) return;
    setState(() => _working = true);
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    try {
      final allow = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(zh ? '删除这份草稿？' : 'Delete this draft?'),
          content: Text(draft.subject),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(context, true),
              child: Text(zh ? '删除' : 'Delete'),
            ),
          ],
        ),
      );
      if (allow != true || !_current) return;
      await widget.actions.deleteCompose(
        directory: widget.directory,
        accountId: widget.account.id,
        draftId: draft.draftId!,
        isCurrent: () => _current,
      );
      if (_current) setState(() => _drafts.remove(draft));
    } catch (_) {
      if (_current) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _closed = true;
          _request++;
        }
      },
      child: CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          middle: Text(zh ? '草稿' : 'Drafts'),
          trailing: CupertinoButton(
            padding: EdgeInsets.zero,
            foregroundColor: CupertinoColors.label.resolveFrom(context),
            onPressed: _loading || _working || !_current ? null : _load,
            child: Text(zh ? '刷新' : 'Refresh'),
          ),
        ),
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.symmetric(vertical: 16),
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Text(
                  widget.account.email,
                  style: const TextStyle(
                    fontSize: PebbleType.titleLarge,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 6, 20, 4),
                child: Text(
                  zh ? '显示此资料库已保存的草稿，远端尚未同步的草稿不会出现在这里。' : 'Shows drafts saved in this profile. Remote drafts that have not synced are not included.',
                  style: TextStyle(
                    fontSize: PebbleType.snippet,
                    color: PebbleColors.textSecondary.resolveFrom(context),
                  ),
                ),
              ),
              if (widget.account.provider == 'gmail' ||
                  widget.account.provider == 'outlook' ||
                  widget.account.provider == 'imap')
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: CupertinoButton(
                      key: const ValueKey('browse-server-drafts'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      minimumSize: const Size(0, 30),
                      borderRadius: BorderRadius.circular(PebbleRadius.pill),
                      onPressed: !_current || _working || _loading
                          ? null
                          : _browseServer,
                      child: Text(
                        zh ? '浏览服务器草稿' : 'Browse server drafts',
                        style: TextStyle(
                          fontSize: PebbleType.body,
                          color: PebbleColors.text.resolveFrom(context),
                        ),
                      ),
                    ),
                  ),
                ),
              if (_loading || _working)
                const Center(child: CupertinoActivityIndicator()),
              if (_failed)
                Padding(
                  padding: const EdgeInsets.all(20),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      zh ? '草稿操作失败，请检查权限后刷新重试。' : 'The draft action failed. Check access, then refresh and retry.',
                    ),
                  ),
                ),
              if (!_loading && !_failed && _drafts.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(20),
                  child: Text(zh ? '暂无已保存草稿。' : 'No saved drafts.'),
                ),
              if (_drafts.isNotEmpty)
                CupertinoListSection.insetGrouped(
                  children: [
                    for (final draft in _drafts)
                      CupertinoListTile(
                        title: Text(
                          draft.subject.isEmpty
                              ? (zh ? '无主题' : 'No subject')
                              : draft.subject,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: PebbleType.body,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        subtitle: Text(
                          draft.to.join(', '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: PebbleType.snippet),
                        ),
                        trailing: CupertinoButton(
                          padding: EdgeInsets.zero,
                          minimumSize: const Size(36, 36),
                          onPressed: _working || _loading || !_current
                              ? null
                              : () => _delete(draft),
                          child: Icon(
                            CupertinoIcons.trash,
                            size: 16,
                            color: CupertinoColors.secondaryLabel.resolveFrom(
                              context,
                            ),
                            semanticLabel: zh ? '删除草稿' : 'Delete draft',
                          ),
                        ),
                        onTap: _working || _loading || !_current
                            ? null
                            : () => _open(draft),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}
