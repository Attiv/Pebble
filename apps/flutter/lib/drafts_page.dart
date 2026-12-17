import 'package:cupertino_ui/cupertino_ui.dart';

import 'draft_list.dart';
import 'pebble_secondary.dart';
import 'pebble_touch.dart';

import 'compose_navigation.dart';
import 'compose_page.dart' show emptyComposeDraft;
import 'mail_actions.dart';
import 'rust_api.dart';
import 'remote_drafts_page.dart';

/// A folder preview is not a provider draft handle. Only an exact, scoped
/// local match may skip the provider's draft picker and recovery consent.
Future<bool> resumeFolderDraft({
  required BuildContext context,
  required String directory,
  required AccountSummary account,
  required MessagePreview message,
  required ProfileMailActions actions,
  required bool Function() isCurrent,
}) async {
  if (message.accountId != account.id || !isCurrent()) return true;
  if (!await authorizeCompose(context, directory, actions) ||
      !context.mounted ||
      !isCurrent()) {
    return true;
  }
  final local = await actions.listCompose(
    directory: directory,
    accountId: account.id,
    isCurrent: isCurrent,
  );
  if (!context.mounted || !isCurrent() || !actions.authorized) return true;
  var draft = local.where((d) => d.draftId == message.id).firstOrNull;
  if (draft == null) {
    if (!hasServerDrafts(account.provider)) return false;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final recover = await showCupertinoModalPopup<bool>(
      context: context,
      builder: (sheet) => CupertinoActionSheet(
        title: Text(message.subject.isEmpty ? account.email : message.subject),
        message: Text(
          zh ? '这封邮件没有可直接编辑的本机草稿。请在服务器草稿中选择原稿，恢复后继续写。' : 'No editable local draft was found. Select the original in Server drafts to recover and edit it.',
        ),
        actions: [
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(sheet, true),
            child: Text(zh ? '查找服务器草稿' : 'Find server draft'),
          ),
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(sheet, false),
            child: Text(zh ? '预览邮件' : 'Preview message'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(sheet),
          child: Text(zh ? '取消' : 'Cancel'),
        ),
      ),
    );
    if (!context.mounted || !isCurrent() || recover == null) return true;
    if (!recover) return false;
    draft = await Navigator.of(context, rootNavigator: true).push<ComposeDraft>(
      CupertinoPageRoute(
        builder: (_) => RemoteDraftsPage(
          directory: directory,
          account: account,
          actions: actions,
          isCurrent: isCurrent,
          fromFolder: true,
        ),
      ),
    );
    if (!context.mounted || !isCurrent() || draft == null) return true;
  }
  await openComposePage(
    context: context,
    directory: directory,
    account: account,
    actions: actions,
    initial: draft,
    isCurrent: isCurrent,
  );
  return true;
}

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

  Future<void> _more(ComposeDraft draft) async {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final remove = await showCupertinoModalPopup<bool>(
      context: context,
      builder: (sheet) => CupertinoActionSheet(
        title: Text(
          draft.subject.isEmpty ? (zh ? '无主题' : 'No subject') : draft.subject,
        ),
        actions: [
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(sheet, false),
            child: Text(zh ? '继续写' : 'Continue'),
          ),
          CupertinoActionSheetAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(sheet, true),
            child: Text(zh ? '删除草稿' : 'Delete draft'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(sheet),
          child: Text(zh ? '取消' : 'Cancel'),
        ),
      ),
    );
    if (!_current || remove == null || !_drafts.contains(draft)) return;
    if (remove) {
      await _delete(draft);
    } else {
      await _open(draft);
    }
  }

  Future<void> _open([ComposeDraft? draft]) async {
    if (_working || _loading || !_current) return;
    setState(() => _working = true);
    await openComposePage(
      context: context,
      directory: widget.directory,
      account: widget.account,
      actions: widget.actions,
      initial: draft ?? emptyComposeDraft,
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
      if (_current) {
        setState(
          () => _drafts = _drafts
              .where((item) => item.draftId != draft.draftId)
              .toList(),
        );
      }
    } catch (_) {
      if (_current) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ready = _current && !_working && !_loading;
    final server = hasServerDrafts(widget.account.provider);
    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _closed = true;
          _request++;
        }
      },
      child: PebbleWorkspacePage(
        area: PebbleArea.writing,
        navigationBar: CupertinoNavigationBar(
          middle: Text(zh ? '草稿箱' : 'Drafts'),
          trailing: CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: ready ? _load : null,
            child: Text(zh ? '刷新' : 'Refresh'),
          ),
        ),
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: ListView.builder(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
                itemCount: _drafts.length + 1,
                itemBuilder: (context, index) {
                  if (index == 0) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        DraftSource(
                          email: widget.account.email,
                          server: false,
                          onSwitch: server ? _browseServer : null,
                        ),
                        if (_loading || _working)
                          const Padding(
                            padding: EdgeInsets.all(12),
                            child: CupertinoActivityIndicator(),
                          ),
                        if (!_current || _failed)
                          PebbleTouchState(
                            icon: CupertinoIcons.exclamationmark_circle,
                            title: !_current
                                ? (zh
                                      ? '编辑权限已更改，请重新打开草稿箱。'
                                      : 'Access changed. Reopen drafts.')
                                : (zh ? '草稿操作未完成' : 'Draft action failed'),
                            actionLabel: ready ? (zh ? '重试' : 'Retry') : null,
                            onAction: ready ? _load : null,
                          )
                        else if (ready && _drafts.isEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 40),
                            child: PebbleTouchState(
                              icon: CupertinoIcons.doc_text,
                              title: zh ? '暂无已保存草稿。' : 'No saved drafts.',
                              actionLabel: zh ? '写邮件' : 'Compose',
                              onAction: () => _open(),
                            ),
                          ),
                      ],
                    );
                  }
                  final draft = _drafts[index - 1];
                  return DraftListRow(
                    key: ValueKey(draft.draftId),
                    to: draft.to,
                    subject: draft.subject,
                    preview: draft.bodyText,
                    attachments: draft.attachments.length,
                    onOpen: ready ? () => _open(draft) : null,
                    onMore: ready && draft.draftId != null
                        ? () => _more(draft)
                        : null,
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}
