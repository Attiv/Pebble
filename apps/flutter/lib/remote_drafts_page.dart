import 'package:cupertino_ui/cupertino_ui.dart';

import 'mail_actions.dart';
import 'pebble_form.dart';
import 'pebble_tokens.dart';
import 'rust_api.dart';

class RemoteDraftsPage extends StatefulWidget {
  const RemoteDraftsPage({
    super.key,
    required this.directory,
    required this.account,
    required this.actions,
    this.isCurrent,
  });
  final String directory;
  final AccountSummary account;
  final ProfileMailActions actions;
  final bool Function()? isCurrent;

  @override
  State<RemoteDraftsPage> createState() => _RemoteDraftsPageState();
}

class _RemoteDraftsPageState extends State<RemoteDraftsPage> {
  late final _owner = widget;
  List<RemoteComposeSummary> _drafts = [];
  Set<String> _consumed = {};
  String? _next;
  var _request = 0;
  var _pages = 0;
  var _loading = false;
  var _working = false;
  var _loaded = false;
  var _failed = false;
  var _retryReset = true;
  var _invalid = false;
  var _closed = false;
  bool get _current =>
      mounted &&
      !_invalid &&
      !_closed &&
      _owner.actions.authorized &&
      _owner.isCurrent?.call() != false;
  bool get _limited => _drafts.length >= 1000 || _pages >= 100;
  bool get _busy => _loading || _working;

  @override
  void initState() {
    super.initState();
    _owner.actions.addListener(_sessionChanged);
    _load(reset: true);
  }

  @override
  void didUpdateWidget(covariant RemoteDraftsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.directory != _owner.directory ||
        widget.account.id != _owner.account.id ||
        !identical(widget.actions, _owner.actions)) {
      _invalidate();
    }
  }

  void _sessionChanged() {
    if (!_owner.actions.authorized) _invalidate();
  }

  void _invalidate() {
    if (_invalid) return;
    setState(() {
      _invalid = true;
      _request++;
      _drafts = [];
      _consumed = {};
      _next = null;
      _loading = false;
      _working = false;
    });
  }

  @override
  void dispose() {
    _closed = true;
    _request++;
    _owner.actions.removeListener(_sessionChanged);
    super.dispose();
  }

  Future<void> _load({required bool reset}) async {
    if (!_current || _busy || (!reset && (_next == null || _limited))) return;
    final request = ++_request;
    final cursor = reset ? null : _next;
    setState(() {
      _loading = true;
      _failed = false;
      _retryReset = reset;
    });
    try {
      final page = await _owner.actions.listRemoteCompose(
        directory: _owner.directory,
        accountId: _owner.account.id,
        cursor: cursor,
        isCurrent: () => _current && request == _request,
      );
      if (!mounted || !_current || request != _request) return;
      final consumed = reset ? <String>{} : {..._consumed};
      if (cursor != null) consumed.add(cursor);
      final next = page.nextPage;
      if (page.drafts.length > 20 ||
          (next != null &&
              (next.isEmpty ||
                  next.length > 8192 ||
                  consumed.contains(next)))) {
        throw StateError('Invalid draft page');
      }
      final ids = <String>{};
      for (final draft in page.drafts) {
        if (draft.id.isEmpty || !ids.add(draft.id)) {
          throw StateError('Invalid draft page');
        }
      }
      final drafts = reset ? <RemoteComposeSummary>[] : [..._drafts];
      final existing = drafts.map((draft) => draft.id).toSet();
      drafts.addAll(page.drafts.where((draft) => existing.add(draft.id)));
      setState(() {
        _drafts = List.unmodifiable(drafts);
        _consumed = consumed;
        _next = next;
        _pages = reset ? 1 : _pages + 1;
        _loaded = true;
      });
    } catch (_) {
      if (_current && request == _request) setState(() => _failed = true);
    } finally {
      if (mounted && request == _request) setState(() => _loading = false);
    }
  }

  Future<void> _recover(RemoteComposeSummary draft) async {
    if (!_current || _busy) return;
    final request = ++_request;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    setState(() {
      _working = true;
      _failed = false;
      _retryReset = true;
    });
    try {
      final allow = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(zh ? '恢复为新的本地草稿？' : 'Recover a new local draft?'),
          content: Text(
            '${_owner.account.email}\n${draft.subject}\n\n${zh ? '将下载邮件和附件并保存一份新副本。服务器原稿和已有本地草稿会保留。重复恢复会创建多个副本；恢复后可编辑正文。' : 'Download the message and attachments into a new copy. The server original and existing local drafts are kept. Repeating recovery creates additional copies. You can edit the recovered body.'}',
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              isDefaultAction: true,
              onPressed: () => Navigator.pop(context, true),
              child: Text(zh ? '恢复副本' : 'Recover copy'),
            ),
          ],
        ),
      );
      if (allow != true || !_current || request != _request) return;
      final restored = await _owner.actions.recoverRemoteCompose(
        directory: _owner.directory,
        accountId: _owner.account.id,
        remoteId: draft.id,
        isCurrent: () => _current && request == _request,
      );
      if (!mounted || !_current || request != _request) return;
      _closed = true;
      Navigator.pop(context, restored);
    } catch (_) {
      if (_current && request == _request) setState(() => _failed = true);
    } finally {
      if (mounted && request == _request) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = PebbleColors.text.resolveFrom(context);
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final tertiary = PebbleColors.textTertiary.resolveFrom(context);
    final drafts = _current ? _drafts : const <RemoteComposeSummary>[];
    return PopScope<ComposeDraft>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _closed = true;
          _request++;
        }
      },
      child: CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          middle: Text(zh ? '服务器草稿' : 'Server drafts'),
          trailing: CupertinoButton(
            foregroundColor: CupertinoColors.label.resolveFrom(context),
            padding: EdgeInsets.zero,
            onPressed: !_current || _busy ? null : () => _load(reset: true),
            child: Text(zh ? '刷新' : 'Refresh'),
          ),
        ),
        child: PebbleFormBody(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 8, 6, 0),
              child: Text(
                _owner.account.email,
                textDirection: TextDirection.ltr,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: ink,
                ),
              ),
            ),
            PebbleFormNote(
              zh
                  ? '按页浏览 Gmail / Outlook / IMAP 草稿；列表显示内容预览，恢复时读取完整邮件。邮件源文件最大 64 MiB，单附件最大 25 MiB。'
                  : 'Browse Gmail / Outlook / IMAP draft previews one page at a time. Recovery reads the complete message. Message source limit: 64 MiB; each attachment: 25 MiB.',
            ),
            if (_owner.account.provider == 'imap')
              PebbleFormNote(
                zh
                    ? 'IMAP 需要已同步的草稿文件夹。邮件头过大时无法显示预览，请使用服务器客户端。分页期间文件夹新增或删除邮件时，请刷新列表。'
                    : 'IMAP requires a synced Drafts folder. Oversized message headers cannot be previewed here; use the provider client. Refresh if messages are added or removed while paging.',
              ),
            if (!_current)
              PebbleFormStatus(
                zh
                    ? '账户或编辑权限已更改，请关闭后重新打开。'
                    : 'Account or editing access changed. Close and reopen this page.',
                error: true,
              ),
            if (_busy)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Center(
                  child: CupertinoActivityIndicator(
                    animating: ModalRoute.isCurrentOf(context) ?? true,
                  ),
                ),
              ),
            if (_failed)
              PebbleFormStatus(
                zh
                    ? '草稿操作未完成。请刷新列表，并检查账户权限、草稿文件夹和文件大小；恢复中断时先检查本地草稿，避免重复副本。'
                    : 'The draft action did not finish. Refresh the list and check account access, the Drafts folder and size limits. After interrupted recovery, check local drafts before creating another copy.',
                error: true,
              ),
            if (_failed && _current && !_busy) ...[
              const SizedBox(height: 12),
              PebbleFormButton(
                label: zh ? '重新加载列表' : 'Reload list',
                onPressed: () => _load(reset: _retryReset),
              ),
            ],
            if (_loaded &&
                !_busy &&
                !_failed &&
                _drafts.isEmpty &&
                _next == null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 40),
                child: Column(
                  children: [
                    Icon(CupertinoIcons.doc_text, size: 36, color: tertiary),
                    const SizedBox(height: 10),
                    Text(
                      zh ? '服务器暂无草稿。' : 'No server drafts.',
                      style: TextStyle(fontSize: 14, color: secondary),
                    ),
                  ],
                ),
              ),
            if (drafts.isNotEmpty)
              PebbleFormGroup(
                children: [
                  for (final draft in drafts)
                    CupertinoButton(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      minimumSize: const Size(0, 52),
                      alignment: AlignmentDirectional.centerStart,
                      onPressed: !_current || _busy
                          ? null
                          : () => _recover(draft),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  draft.subject.isEmpty
                                      ? zh
                                            ? '无主题'
                                            : 'No subject'
                                      : draft.subject,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 15, color: ink),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  draft.to.join(', '),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: secondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Icon(
                            CupertinoIcons.chevron_forward,
                            size: 15,
                            color: tertiary,
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            if (_next != null && !_limited) ...[
              const SizedBox(height: 16),
              PebbleFormButton(
                label: zh ? '加载更多' : 'Load more',
                onPressed: !_current || _busy
                    ? null
                    : () => _load(reset: false),
              ),
            ],
            if (_limited && _next != null)
              PebbleFormNote(
                zh
                    ? '已达到浏览上限，尚未展示全部草稿。请在服务器客户端查找其余草稿。'
                    : 'Browsing limit reached; more drafts remain. Use the provider client to find the remaining drafts.',
              ),
          ],
        ),
      ),
    );
  }
}
