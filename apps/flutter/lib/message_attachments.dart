import 'dart:typed_data';
import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart';

import 'attachment_export.dart';
import 'pebble_tokens.dart';
import 'rust_api.dart';

enum _AttachmentAction { save, share, open }

class MessageAttachments extends StatefulWidget {
  const MessageAttachments({
    super.key,
    required this.detail,
    required this.chinese,
    required this.saveAttachment,
    this.loadAttachmentBytes,
    required this.shareAttachment,
    required this.canSave,
    required this.canShare,
    this.openAttachment,
    this.canOpen = false,
  });

  final MessageDetail detail;
  final bool chinese;
  final ExportAttachment saveAttachment;
  final LoadAttachmentBytes? loadAttachmentBytes;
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
  final _previewFutures = <String, Future<Uint8List?>>{};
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
      _previewFutures.clear();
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

  bool _isImage(MessageAttachment attachment) =>
      attachment.mimeType.toLowerCase().startsWith('image/');

  Future<Uint8List?>? _previewFuture(MessageAttachment attachment) {
    final loader = widget.loadAttachmentBytes;
    if (loader == null ||
        !_isImage(attachment) ||
        attachment.size < 0 ||
        attachment.size > 10 * 1024 * 1024) {
      return null;
    }
    final detail = widget.detail;
    return _previewFutures.putIfAbsent(
      attachment.id,
      () => loader(
        accountId: detail.accountId,
        folderId: detail.folderId,
        messageId: detail.id,
        attachmentId: attachment.id,
      ).catchError((Object _) => null),
    );
  }

  Widget _galleryThumb(MessageAttachment attachment) {
    final future = _previewFuture(attachment);
    if (future == null) return const SizedBox.shrink();
    return FutureBuilder<Uint8List?>(
      future: future,
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null) {
          return DecoratedBox(
            decoration: BoxDecoration(
              color: PebbleColors.secondaryFill.resolveFrom(context),
              borderRadius: BorderRadius.circular(PebbleRadius.control),
            ),
            child: const SizedBox(
              width: 76,
              height: 76,
              child: Icon(CupertinoIcons.photo, size: 22),
            ),
          );
        }
        return ClipRRect(
          borderRadius: BorderRadius.circular(PebbleRadius.control),
          child: Image.memory(bytes, height: 76, fit: BoxFit.cover),
        );
      },
    );
  }

  Widget _tileThumb(BuildContext context, MessageAttachment attachment) {
    final future = _previewFuture(attachment);
    if (future == null) {
      return Icon(
        _iconFor(attachment),
        size: 20,
        color: PebbleColors.accent.resolveFrom(context),
      );
    }
    return FutureBuilder<Uint8List?>(
      future: future,
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null) {
          return Icon(
            _iconFor(attachment),
            size: 20,
            color: PebbleColors.accent.resolveFrom(context),
          );
        }
        return ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: Image.memory(bytes, width: 40, height: 40, fit: BoxFit.cover),
        );
      },
    );
  }

  String _typeLabel(MessageAttachment attachment) {
    final name = attachment.filename;
    final dot = name.lastIndexOf('.');
    if (dot > 0 && dot < name.length - 1 && name.length - dot <= 6) {
      return name.substring(dot + 1).toUpperCase();
    }
    final parts = attachment.mimeType.split('/');
    return (parts.length == 2 ? parts[1] : attachment.mimeType).toUpperCase();
  }

  String _sizeLabel(int size) {
    if (size < 0) return '';
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) {
      return '${(size / 1024).toStringAsFixed(1)} KB';
    }
    return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  IconData _iconFor(MessageAttachment attachment) {
    final mime = attachment.mimeType.toLowerCase();
    if (mime.startsWith('image/')) return CupertinoIcons.photo;
    if (mime.startsWith('audio/')) return CupertinoIcons.music_note;
    if (mime.startsWith('video/')) return CupertinoIcons.film;
    if (mime.contains('zip') || mime.contains('archive')) {
      return CupertinoIcons.archivebox;
    }
    if (mime.startsWith('text/') || mime == 'application/pdf') {
      return CupertinoIcons.doc_text;
    }
    return CupertinoIcons.doc;
  }

  @override
  Widget build(BuildContext context) {
    final detail = widget.detail;
    final chinese = widget.chinese;
    final secondary = CupertinoColors.secondaryLabel.resolveFrom(context);
    final visible = [
      for (final attachment in detail.attachments)
        if (!attachment.isInline) attachment,
    ];
    final inlineImages = [
      for (final attachment in detail.attachments)
        if (attachment.isInline && _previewFuture(attachment) != null)
          attachment,
    ];
    if (visible.isEmpty && inlineImages.isEmpty) {
      return const SizedBox.shrink();
    }
    final canAct =
        widget.canSave ||
        widget.canShare ||
        (widget.canOpen && widget.openAttachment != null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          chinese ? '附件' : 'Attachments',
          style: TextStyle(color: secondary),
        ),
        if (inlineImages.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final attachment in inlineImages)
                  _galleryThumb(attachment),
              ],
            ),
          ),
        if (!canAct) ...[
          const SizedBox(height: 4),
          Text(
            chinese ? '此平台暂不支持保存或分享附件。' : 'Saving or sharing attachments is not available on this platform yet.',
            style: TextStyle(color: secondary),
          ),
        ],
        for (final attachment in visible)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: PebbleColors.sunken.resolveFrom(context),
                borderRadius: BorderRadius.circular(PebbleRadius.card),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        _tileThumb(context, attachment),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                attachment.filename,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: PebbleType.body,
                                ),
                              ),
                              Text(
                                '${_typeLabel(attachment)} · ${_sizeLabel(attachment.size)}',
                                style: TextStyle(
                                  color: secondary,
                                  fontSize: PebbleType.snippet,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (widget.canSave ||
                        widget.canShare ||
                        (widget.canOpen &&
                            widget.openAttachment != null &&
                            canOpenAttachmentFilename(attachment.filename)))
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
                                      attachment.size >
                                          maximumAttachmentExportBytes
                                  ? null
                                  : () => _export(
                                      detail,
                                      attachment,
                                      action: action,
                                    ),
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
                                            ModalRoute.isCurrentOf(context) ??
                                            true,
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
            ),
          ),
      ],
    );
  }
}
