import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart';

import 'attachment_export.dart';
import 'rust_api.dart';

enum _AttachmentAction { save, share, open }

class MessageAttachments extends StatefulWidget {
  const MessageAttachments({
    super.key,
    required this.detail,
    required this.chinese,
    required this.saveAttachment,
    required this.shareAttachment,
    required this.canSave,
    required this.canShare,
    this.openAttachment,
    this.canOpen = false,
  });

  final MessageDetail detail;
  final bool chinese;
  final ExportAttachment saveAttachment;
  final ExportAttachment shareAttachment;
  final bool canSave;
  final bool canShare;
  final ExportAttachment? openAttachment;
  final bool canOpen;

  @override
  State<MessageAttachments> createState() => _MessageAttachmentsState();
}

class _MessageAttachmentsState extends State<MessageAttachments> {
  Object? _request;
  String? _pendingId;
  String? _statusId;
  String? _status;
  var _action = _AttachmentAction.save;
  var _confirmingOpen = false;

  @override
  void didUpdateWidget(MessageAttachments oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.detail != oldWidget.detail ||
        widget.saveAttachment != oldWidget.saveAttachment ||
        widget.shareAttachment != oldWidget.shareAttachment ||
        widget.canSave != oldWidget.canSave ||
        widget.canShare != oldWidget.canShare ||
        widget.openAttachment != oldWidget.openAttachment ||
        widget.canOpen != oldWidget.canOpen) {
      _request = null;
      _pendingId = null;
      _statusId = null;
      _status = null;
      _confirmingOpen = false;
    }
  }

  Future<void> _export(
    MessageDetail detail,
    MessageAttachment attachment, {
    required _AttachmentAction action,
  }) async {
    final available = switch (action) {
      _AttachmentAction.save => widget.canSave,
      _AttachmentAction.share => widget.canShare,
      _AttachmentAction.open =>
        widget.canOpen &&
            widget.openAttachment != null &&
            canOpenAttachmentFilename(attachment.filename),
    };
    if (!mounted ||
        _pendingId != null ||
        !available ||
        !identical(detail, widget.detail) ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    final request = Object();
    bool isCurrent() =>
        mounted &&
        _request == request &&
        (ModalRoute.of(context)?.isCurrent ?? true);
    setState(() {
      _request = request;
      _pendingId = attachment.id;
      _statusId = null;
      _status = null;
      _action = action;
      _confirmingOpen = action == _AttachmentAction.open;
    });
    String status;
    try {
      if (action == _AttachmentAction.open) {
        final confirmed = await showCupertinoDialog<bool>(
          context: context,
          barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
          builder: (dialog) => CupertinoAlertDialog(
            title: Text(
              widget.chinese ? '用系统应用打开附件？' : 'Open attachment in another app?',
            ),
            content: Text(
              widget.chinese
                  ? '${attachment.filename}\n\n接收应用将能够读取此附件的临时副本。'
                  : '${attachment.filename}\n\nThe receiving app can read a temporary copy of this attachment.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(dialog, false),
                child: Text(widget.chinese ? '取消' : 'Cancel'),
              ),
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(dialog, true),
                child: Text(widget.chinese ? '打开' : 'Open'),
              ),
            ],
          ),
        );
        if (confirmed != true || !isCurrent()) {
          if (mounted && _request == request) {
            setState(() {
              _pendingId = null;
              _confirmingOpen = false;
            });
          }
          return;
        }
        setState(() => _confirmingOpen = false);
      }
      final export = switch (action) {
        _AttachmentAction.save => widget.saveAttachment,
        _AttachmentAction.share => widget.shareAttachment,
        _AttachmentAction.open => widget.openAttachment!,
      };
      final saved = await export(
        accountId: detail.accountId,
        folderId: detail.folderId,
        messageId: detail.id,
        attachmentId: attachment.id,
        isCurrent: isCurrent,
      );
      status = saved ? 'saved' : 'cancelled';
    } catch (_) {
      status = 'failed';
    }
    if (!mounted || _request != request) return;
    setState(() {
      _pendingId = null;
      _confirmingOpen = false;
      _statusId = attachment.id;
      _status = status;
    });
  }

  @override
  Widget build(BuildContext context) {
    final detail = widget.detail;
    final chinese = widget.chinese;
    final secondary = CupertinoColors.secondaryLabel.resolveFrom(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          chinese ? '附件' : 'Attachments',
          style: TextStyle(color: secondary),
        ),
        const SizedBox(height: 4),
        Text(
          widget.canOpen && widget.openAttachment != null
              ? (chinese
                    ? '本地附件上限 25 MiB。PDF、常见图片和纯文本可交给系统应用打开；其他格式可保存或分享。'
                    : 'Local attachments are limited to 25 MiB. Open PDFs, common images and plain-text files in a system app; save or share other formats.')
              : widget.canShare
              ? (chinese
                    ? '可保存或分享不超过 25 MiB 的本地附件。分享将打开系统分享菜单。'
                    : 'Save or share local attachments up to 25 MiB. Sharing opens the system share menu.')
              : widget.canSave
              ? (chinese
                    ? '可通过系统文件选择器保存不超过 25 MiB 的本地附件。'
                    : 'Save local attachments up to 25 MiB using the system file picker.')
              : (chinese
                    ? '此平台暂不支持保存或分享附件。'
                    : 'Saving or sharing attachments is not available on this platform yet.'),
          style: TextStyle(color: secondary),
        ),
        for (final attachment in detail.attachments)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '${attachment.filename}\n${attachment.mimeType} · ${attachment.size} ${chinese ? '字节' : 'bytes'}',
                ),
                if (!attachment.isInline &&
                    (widget.canSave ||
                        widget.canShare ||
                        (widget.canOpen &&
                            widget.openAttachment != null &&
                            canOpenAttachmentFilename(attachment.filename))))
                  Wrap(
                    spacing: 20,
                    children: [
                      for (final action in [
                        if (widget.canSave) _AttachmentAction.save,
                        if (widget.canShare) _AttachmentAction.share,
                        if (widget.canOpen &&
                            widget.openAttachment != null &&
                            canOpenAttachmentFilename(attachment.filename))
                          _AttachmentAction.open,
                      ])
                        CupertinoButton(
                          key: ValueKey(
                            '${action.name}-attachment-${attachment.id}',
                          ),
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          onPressed:
                              _pendingId != null ||
                                  attachment.size < 0 ||
                                  attachment.size > maximumAttachmentExportBytes
                              ? null
                              : () =>
                                    _export(detail, attachment, action: action),
                          child:
                              _pendingId == attachment.id &&
                                  _action == action &&
                                  !_confirmingOpen
                              ? Semantics(
                                  label: chinese
                                      ? '正在准备附件'
                                      : 'Preparing attachment',
                                  child: CupertinoActivityIndicator(
                                    animating:
                                        ModalRoute.isCurrentOf(context) ?? true,
                                  ),
                                )
                              : Text(switch (action) {
                                  _AttachmentAction.share =>
                                    chinese ? '分享…' : 'Share…',
                                  _AttachmentAction.open =>
                                    chinese ? '打开…' : 'Open…',
                                  _AttachmentAction.save =>
                                    chinese ? '存储到文件…' : 'Save to Files…',
                                }),
                        ),
                    ],
                  ),
                if (_statusId == attachment.id)
                  Semantics(
                    liveRegion: true,
                    child: Text(switch (_status) {
                      'saved' when _action == _AttachmentAction.open =>
                        chinese ? '已交给系统打开；不代表接收应用已读取。' : 'Submitted to the system; the receiving app may still be opening it.',
                      'cancelled' when _action == _AttachmentAction.open =>
                        chinese ? '未打开附件' : 'Attachment was not opened',
                      _ when _action == _AttachmentAction.open =>
                        chinese ? '无法打开。请确认本地文件可用且已安装接收应用，再重试。' : 'Could not open. Check the local file and an installed receiving app, then retry.',
                      'saved' =>
                        _action == _AttachmentAction.share
                            ? (Platform.isAndroid
                                  ? (chinese
                                        ? '已打开系统分享菜单'
                                        : 'System share menu opened')
                                  : (chinese ? '已分享' : 'Shared'))
                            : (chinese ? '已保存' : 'Saved'),
                      'cancelled' =>
                        _action == _AttachmentAction.share
                            ? (chinese ? '已取消分享' : 'Sharing cancelled')
                            : (chinese ? '已取消保存' : 'Save cancelled'),
                      _ =>
                        _action == _AttachmentAction.share
                            ? (chinese
                                  ? '无法分享。附件可能不在本机或超过限制，请重试。'
                                  : 'Could not share. The local file may be unavailable or too large. Try again.')
                            : (chinese
                                  ? '无法保存。附件可能不在本机或超过限制，请重试。'
                                  : 'Could not save. The local file may be unavailable or too large. Try again.'),
                    }, style: TextStyle(color: secondary)),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
