import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'mail_actions.dart';
import 'rust_api.dart';

class TrashCleanupPage extends StatefulWidget {
  const TrashCleanupPage({
    super.key,
    required this.directory,
    required this.account,
    required this.actions,
    required this.current,
    required this.isCurrent,
    this.junk = false,
  });
  final String directory;
  final AccountSummary account;
  final ProfileMailActions actions;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;

  /// True empties the account's Junk (spam) folder instead of Trash.
  final bool junk;

  @override
  State<TrashCleanupPage> createState() => _TrashCleanupPageState();
}

class _TrashCleanupPageState extends State<TrashCleanupPage> {
  late final _identity = (
    widget.directory,
    widget.account.id,
    widget.account.email,
    widget.actions,
    widget.current,
  );
  var _invalid = false;
  var _busy = false;
  bool _confirming = false;
  String? _error;
  TrashCleanupPreview? _preview;
  TrashCleanupResult? _result;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  String get _folderZh => widget.junk ? '垃圾邮件' : '废纸篓';
  String get _folderEn => widget.junk ? 'Junk' : 'Trash';
  bool get _current =>
      mounted &&
      !_invalid &&
      widget.current.value &&
      widget.isCurrent() &&
      widget.actions.authorized &&
      _identity ==
          (
            widget.directory,
            widget.account.id,
            widget.account.email,
            widget.actions,
            widget.current,
          );

  @override
  void initState() {
    super.initState();
    widget.actions.addListener(_sessionChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _prepare());
  }

  @override
  void dispose() {
    widget.actions.removeListener(_sessionChanged);
    super.dispose();
  }

  void _sessionChanged() {
    if (!mounted || _invalid || widget.actions.authorized) return;
    setState(() {
      _invalid = true;
      _preview = null;
      _result = null;
      _error = null;
    });
  }

  Future<void> _prepare() async {
    if (_busy || _confirming || !_current) return;
    setState(() {
      _busy = true;
      _preview = null;
      _error = null;
    });
    try {
      final preview = await (widget.junk
          ? widget.actions.prepareEmptyJunk(
              directory: widget.directory,
              accountId: widget.account.id,
              expectedEmail: widget.account.email,
              isCurrent: () => _current,
            )
          : widget.actions.prepareEmptyTrash(
              directory: widget.directory,
              accountId: widget.account.id,
              expectedEmail: widget.account.email,
              isCurrent: () => _current,
            ));
      if (_current) setState(() => _preview = preview);
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh
              ? '无法读取$_folderZh，请检查账户或重新授权后重试。'
              : 'Could not read $_folderEn. Check the account or authorize again, then retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _empty() async {
    final preview = _preview;
    if (_busy ||
        _confirming ||
        !_current ||
        preview == null ||
        preview.messageCount == 0) {
      return;
    }
    _confirming = true;
    try {
      final accepted = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(
            _zh
                ? '永久删除 ${preview.messageCount} 封邮件？'
                : 'Permanently delete ${preview.messageCount} messages?',
          ),
          content: Text(
            _zh
                ? '${widget.account.email}\n\n此操作不可撤销。远程$_folderZh中的邮件也会从服务器删除；POP3/本地$_folderZh仅清理本机副本。之后新到达的邮件不会被此次操作删除。'
                : '${widget.account.email}\n\nThis cannot be undone. Remote $_folderEn messages are also deleted from the server. POP3/local $_folderEn removes only local copies. Messages arriving afterward are retained.',
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(_zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(context, true),
              child: Text(_zh ? '永久删除' : 'Delete permanently'),
            ),
          ],
        ),
      );
      if (accepted != true || !_current || !identical(preview, _preview)) {
        return;
      }
    } finally {
      _confirming = false;
    }
    setState(() {
      _busy = true;
      _preview = null;
      _error = null;
    });
    try {
      final result = await widget.actions.emptyTrash(
        directory: widget.directory,
        snapshot: preview.snapshot,
        isCurrent: () => _current,
      );
      if (_current) setState(() => _result = result);
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh
              ? '操作未能全部完成，请刷新$_folderZh并重新确认剩余邮件。'
              : 'The operation did not fully finish. Reload $_folderEn and confirm the remaining messages.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: widget.current,
    builder: (context, valid, _) {
      final current = valid && _current;
      final preview = _preview;
      final result = _result;
      final ink = CupertinoColors.label.resolveFrom(context);
      return PopScope(
        canPop: !_busy && !_confirming,
        child: CupertinoPageScaffold(
          navigationBar: CupertinoNavigationBar(
            middle: Text(_zh ? '清空$_folderZh' : 'Empty $_folderEn'),
          ),
          child: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 600),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!current)
                        Text(
                          _zh ? '原账户或编辑会话已不可用，请返回后重新打开。' : 'The original account or editing session is unavailable. Go back and reopen.',
                        )
                      else ...[
                        Text(
                          widget.account.email,
                          textDirection: TextDirection.ltr,
                        ),
                        const SizedBox(height: 16),
                        Text(
                          _zh
                              ? '永久删除此账户$_folderZh中的已确认邮件。服务器失败的操作会保留邮件并排队重试，状态会分别显示。'
                              : 'Permanently delete the confirmed messages in this account’s $_folderEn. Server failures retain the messages and queue retries; each outcome is reported separately.',
                        ),
                        if (_busy)
                          const Padding(
                            padding: EdgeInsets.all(20),
                            child: Center(child: CupertinoActivityIndicator()),
                          ),
                        if (preview != null) ...[
                          const SizedBox(height: 20),
                          Text(
                            _zh
                                ? '本次快照：${preview.messageCount} 封邮件。'
                                : 'Current snapshot: ${preview.messageCount} messages.',
                          ),
                          CupertinoButton(
                            key: const ValueKey('confirm-empty-trash'),
                            foregroundColor: CupertinoColors.destructiveRed
                                .resolveFrom(context),
                            onPressed: _busy || preview.messageCount == 0
                                ? null
                                : _empty,
                            child: Text(
                              _zh
                                  ? '清空已确认的$_folderZh邮件…'
                                  : 'Empty the confirmed $_folderEn messages…',
                            ),
                          ),
                        ],
                        if (result != null)
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              _zh
                                  ? '已删除 ${result.deleted}；待重试 ${result.queued}；未完成 ${result.failed}；范围变化已跳过 ${result.skipped}。'
                                  : 'Deleted ${result.deleted}; queued ${result.queued}; failed ${result.failed}; skipped changed targets ${result.skipped}.',
                            ),
                          ),
                        if (_error != null)
                          Semantics(liveRegion: true, child: Text(_error!)),
                        const SizedBox(height: 16),
                        CupertinoButton(
                          key: const ValueKey('reload-trash-snapshot'),
                          foregroundColor: ink,
                          onPressed: _busy || _confirming ? null : _prepare,
                          child: Text(
                            _zh
                                ? '刷新$_folderZh快照'
                                : 'Reload $_folderEn snapshot',
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
