import 'package:cupertino_ui/cupertino_ui.dart';
import 'pebble_secondary.dart';
import 'package:flutter/foundation.dart';

import 'rust_api.dart';

class MessageMoveSheet extends StatefulWidget {
  const MessageMoveSheet({
    super.key,
    required this.accountId,
    required this.folderId,
    required this.current,
    required this.loadFolders,
  });

  final String accountId;
  final String? folderId;
  final ValueListenable<bool> current;
  final Future<List<FolderSummary>> Function(String) loadFolders;

  @override
  State<MessageMoveSheet> createState() => _MessageMoveSheetState();
}

class _MessageMoveSheetState extends State<MessageMoveSheet> {
  late Future<List<FolderSummary>> _folders = _load();
  var _selected = false;

  Future<List<FolderSummary>> _load() {
    final future = Future<List<FolderSummary>>.sync(
      () => widget.loadFolders(widget.accountId),
    );
    future.ignore();
    return future;
  }

  void _finish(FolderSummary? folder) {
    if (_selected ||
        !mounted ||
        ModalRoute.of(context)?.isCurrent != true ||
        (folder != null && !widget.current.value)) {
      return;
    }
    _selected = true;
    Navigator.pop(context, folder);
  }

  @override
  Widget build(BuildContext context) {
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: 600,
        maxHeight: MediaQuery.sizeOf(context).height * .85,
      ),
      child: ValueListenableBuilder<bool>(
        valueListenable: widget.current,
        builder: (context, current, _) => FutureBuilder<List<FolderSummary>>(
          future: _folders,
          builder: (context, snapshot) {
            final seen = <String>{};
            final folders = current
                ? (snapshot.data ?? const <FolderSummary>[])
                      .where(
                        (folder) =>
                            folder.accountId == widget.accountId &&
                            folder.id.trim().isNotEmpty &&
                            folder.id != widget.folderId &&
                            seen.add(folder.id),
                      )
                      .toList()
                : const <FolderSummary>[];
            final loading = snapshot.connectionState != ConnectionState.done;
            return CupertinoActionSheet(
              title: PebbleEditorHeading(chinese ? '移动邮件' : 'Move message', icon: CupertinoIcons.folder),
              message: !current
                  ? Text(
                      chinese
                          ? '邮件已更换，请关闭后重新选择。'
                          : 'The message changed. Close and choose again.',
                    )
                  : loading
                  ? Semantics(
                      label: chinese ? '正在读取文件夹' : 'Loading folders',
                      child: CupertinoActivityIndicator(
                        animating: ModalRoute.isCurrentOf(context) ?? true,
                      ),
                    )
                  : snapshot.hasError
                  ? Text(
                      chinese ? '无法读取文件夹，请检查资料库权限后重试。' : 'Folders are unavailable. Check profile access and retry.',
                    )
                  : Text(
                      folders.isEmpty
                          ? (chinese
                                ? '此账户没有其他可用文件夹。'
                                : 'No other folders are available in this account.')
                          : (chinese
                                ? '选择此账户中的目标文件夹。'
                                : 'Choose a destination in this account.'),
                    ),
              actions: [
                if (current && snapshot.hasError)
                  CupertinoActionSheetAction(
                    key: const ValueKey('retry-move-folders'),
                    onPressed: () => setState(() {
                      _folders = _load();
                    }),
                    child: Text(chinese ? '重试' : 'Retry'),
                  ),
                if (current && !loading && !snapshot.hasError)
                  for (final folder in folders)
                    CupertinoActionSheetAction(
                      key: ValueKey('move-folder-${folder.id}'),
                      onPressed: () => _finish(folder),
                      child: Text(
                        folder.name.trim().isEmpty
                            ? (chinese ? '未命名文件夹' : 'Unnamed folder')
                            : folder.name,
                        textAlign: TextAlign.center,
                      ),
                    ),
              ],
              cancelButton: CupertinoActionSheetAction(
                onPressed: () => _finish(null),
                child: Text(chinese ? '取消' : 'Cancel'),
              ),
            );
          },
        ),
      ),
    );
  }
}
