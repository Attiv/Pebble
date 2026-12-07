import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'mail_actions.dart';
import 'rust_api.dart';

class AccountSyncFoldersEditor extends StatefulWidget {
  const AccountSyncFoldersEditor({
    super.key,
    required this.account,
    required this.directory,
    required this.current,
    required this.isCurrent,
    required this.actions,
  });

  final AccountSummary account;
  final String directory;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final ProfileMailActions actions;

  @override
  State<AccountSyncFoldersEditor> createState() =>
      _AccountSyncFoldersEditorState();
}

class _AccountSyncFoldersEditorState extends State<AccountSyncFoldersEditor> {
  late final _identity = (
    widget.account.id,
    widget.account.email,
    widget.directory,
    widget.actions,
    widget.current,
  );
  bool get _current =>
      _identity ==
          (
            widget.account.id,
            widget.account.email,
            widget.directory,
            widget.actions,
            widget.current,
          ) &&
      widget.current.value &&
      widget.isCurrent();
  AccountSyncFolders? _initial;
  var _selected = <String>{};
  var _loading = false;
  var _loadError = false;
  var _saving = false;
  var _saveError = false;
  var _confirming = false;
  bool get _dirty =>
      _initial != null &&
      !setEquals(_selected, _initial!.selectedRemoteIds.toSet());

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_loading || _saving || !_current) return;
    setState(() {
      _loading = true;
      _loadError = false;
    });
    try {
      final settings = await widget.actions.getImapSyncFolders(
        profileDirectory: widget.directory,
        accountId: widget.account.id,
        expectedEmail: widget.account.email,
        isCurrent: () => mounted && _current,
      );
      if (!mounted || !_current) return;
      final ids = settings.folders.map((folder) => folder.remoteId).toSet();
      if (settings.accountId != widget.account.id ||
          ids.length != settings.folders.length ||
          !settings.folders.any((folder) => folder.isInbox) ||
          !settings.selectedRemoteIds.every(ids.contains)) {
        throw StateError('Invalid folder scope');
      }
      setState(() {
        _initial = settings;
        _selected = {
          ...settings.selectedRemoteIds,
          ...settings.folders
              .where((folder) => folder.isInbox)
              .map((folder) => folder.remoteId),
        };
      });
    } catch (_) {
      if (mounted && _current) setState(() => _loadError = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<bool> _confirm(String title, String message, String action) async {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    return await showCupertinoDialog<bool>(
          context: context,
          builder: (context) => CupertinoAlertDialog(
            title: Text(title),
            content: Text(message),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context, false),
                child: Text(zh ? '取消' : 'Cancel'),
              ),
              CupertinoDialogAction(
                isDestructiveAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(action),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _cancel() async {
    if (_saving || _confirming) return;
    _confirming = true;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    try {
      if (_dirty &&
          _current &&
          !await _confirm(
            zh ? '放弃文件夹更改？' : 'Discard folder changes?',
            zh ? '未保存的选择将被丢弃。' : 'Unsaved folder choices will be discarded.',
            zh ? '放弃' : 'Discard',
          )) {
        return;
      }
      if (mounted) Navigator.pop(context, false);
    } finally {
      _confirming = false;
    }
  }

  Future<void> _save() async {
    if (_loading || _saving || _confirming || !_dirty || !_current) return;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ids = List<String>.unmodifiable(_selected);
    final removing = _initial!.selectedRemoteIds.any(
      (id) => !_selected.contains(id),
    );
    if (removing) {
      _confirming = true;
      try {
        final accepted = await _confirm(
          zh ? '停止同步所选文件夹？' : 'Stop syncing these folders?',
          zh ? '取消勾选的文件夹将从本机移除，仅属于这些文件夹的本机邮件和附件也会被清理。服务器邮件不会删除。' : 'Deselected folders are removed from this device. Local mail and attachments belonging only to them are also removed. Server mail is retained.',
          zh ? '保存并清理本机副本' : 'Save and remove local copies',
        );
        if (!accepted || !mounted || !_current) return;
      } finally {
        _confirming = false;
      }
    }
    setState(() {
      _saving = true;
      _saveError = false;
    });
    try {
      await widget.actions.updateImapSyncFolders(
        profileDirectory: widget.directory,
        accountId: widget.account.id,
        expectedEmail: widget.account.email,
        selectedRemoteIds: ids,
        isCurrent: () => mounted && _current,
      );
      if (mounted && _current) Navigator.pop(context, true);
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
    return ValueListenableBuilder<bool>(
      valueListenable: widget.current,
      builder: (context, valid, _) {
        final current = valid && _current;
        return PopScope(
          canPop: !_saving && !_confirming && (!_dirty || !current),
          onPopInvokedWithResult: (popped, _) {
            if (!popped) _cancel();
          },
          child: SafeArea(
            child: Center(
              heightFactor: 1,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 600,
                  maxHeight: MediaQuery.sizeOf(context).height * .85,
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
                            zh ? '同步文件夹' : 'Sync folders',
                            style: CupertinoTheme.of(context)
                                .textTheme
                                .navTitleTextStyle,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          widget.account.email,
                          textDirection: TextDirection.ltr,
                        ),
                        const SizedBox(height: 16),
                        if (!current)
                          Text(
                            zh ? '原账户已不可用，请关闭后重新打开。' : 'The original account is unavailable. Close and reopen this page.',
                          )
                        else if (_loading)
                          const Center(child: CupertinoActivityIndicator())
                        else if (_loadError) ...[
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              zh ? '无法读取服务器文件夹，请检查连接后重试。' : 'Could not read server folders. Check the connection and retry.',
                            ),
                          ),
                          CupertinoButton(
                            key: const ValueKey('retry-sync-folders'),
                            foregroundColor: ink,
                            onPressed: _load,
                            child: Text(zh ? '重试' : 'Retry'),
                          ),
                        ] else if (_initial != null) ...[
                          Text(
                            zh ? '选择需要保存在本机并同步的文件夹。收件箱始终同步；新增文件夹将在下次同步时下载邮件。' : 'Choose folders to keep and sync on this device. Inbox is always included. Newly selected folders download mail on the next sync.',
                          ),
                          const SizedBox(height: 12),
                          for (final folder in _initial!.folders)
                            Semantics(
                              checked: _selected.contains(folder.remoteId),
                              child: CupertinoButton(
                                key: ValueKey('sync-folder-${folder.remoteId}'),
                                foregroundColor: ink,
                                alignment: AlignmentDirectional.centerStart,
                                onPressed: _saving || folder.isInbox
                                    ? null
                                    : () => setState(() {
                                        if (!_selected.remove(
                                          folder.remoteId,
                                        )) {
                                          _selected.add(folder.remoteId);
                                        }
                                      }),
                                child: Row(
                                  children: [
                                    ExcludeSemantics(
                                      child: Icon(
                                        _selected.contains(folder.remoteId)
                                            ? CupertinoIcons
                                                  .checkmark_circle_fill
                                            : CupertinoIcons.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Text(
                                        folder.isInbox
                                            ? '${folder.name} (${zh ? '始终同步' : 'always synced'})'
                                            : folder.name,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          if (_saveError)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                zh ? '无法完成保存。请检查连接，或关闭后重新读取服务器文件夹。' : 'Could not finish saving. Check the connection, or close and reload the server folders.',
                              ),
                            ),
                          const SizedBox(height: 16),
                          CupertinoButton.filled(
                            key: const ValueKey('save-sync-folders'),
                            foregroundColor: const Color(0xff1e1e1e),
                            onPressed: _saving || !_dirty ? null : _save,
                            child: Text(
                              _saving
                                  ? (zh ? '正在保存…' : 'Saving…')
                                  : (zh ? '保存同步文件夹' : 'Save sync folders'),
                            ),
                          ),
                        ],
                        CupertinoButton(
                          key: const ValueKey('cancel-sync-folders'),
                          foregroundColor: ink,
                          onPressed: _saving ? null : _cancel,
                          child: Text(zh ? '关闭' : 'Close'),
                        ),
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
}
