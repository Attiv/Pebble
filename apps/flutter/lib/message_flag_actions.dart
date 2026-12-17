import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_tokens.dart';
import 'pebble_touch.dart';

class MessageFlagActions extends StatelessWidget {
  const MessageFlagActions({
    super.key,
    required this.isRead,
    required this.isStarred,
    required this.isArchived,
    required this.busy,
    required this.archiveBusy,
    required this.onRead,
    required this.onStar,
    required this.onArchive,
    this.isTrashed = false,
    this.onDelete,
    this.onDeletePermanently,
    this.deleteBusy = false,
    this.onMove,
    this.moveBusy = false,
    this.boardBusy = false,
    this.status,
  });

  final bool isRead;
  final bool isStarred;
  final bool isArchived;
  final bool busy;
  final bool archiveBusy;
  final VoidCallback onRead;
  final VoidCallback onStar;
  final VoidCallback onArchive;
  final bool isTrashed;
  final VoidCallback? onDelete;
  final VoidCallback? onDeletePermanently;
  final bool deleteBusy;
  final VoidCallback? onMove;
  final bool moveBusy;
  final bool boardBusy;
  final String? status;

  @override
  Widget build(BuildContext context) {
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    final compact =
        MediaQuery.sizeOf(context).width < (onMove == null ? 380 : 480) &&
        MediaQuery.textScalerOf(context).scale(16) > 24;
    final ink = PebbleColors.text.resolveFrom(context);
    final subInk = PebbleColors.textSecondary.resolveFrom(context);
    Widget action(
      String key,
      IconData icon,
      String text,
      VoidCallback callback, {
      bool disabled = false,
      Color? iconColor,
    }) => Expanded(
      child: CupertinoButton(
        key: ValueKey(key),
        minimumSize: Size(0,PebbleTouch.target),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
        onPressed: busy || deleteBusy || moveBusy || boardBusy || disabled
            ? null
            : callback,
        child: compact
            ? Semantics(
                label: text,
                button: true,
                child: Icon(icon, size: PebbleTouch.enabled ? 21 : 18, color: iconColor ?? ink),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: PebbleTouch.enabled ? 21 : 18, color: iconColor ?? ink),
                  const SizedBox(height: 4),
                  Text(
                    text,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: PebbleDensity.meta(context),
                      color: subInk,
                    ),
                  ),
                ],
              ),
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: PebbleColors.main.resolveFrom(context),
        border: Border(
          top: BorderSide(
            color: PebbleColors.border.resolveFrom(context),
            width: 0.5,
          ),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              action(
                'message-toggle-read',
                isRead
                    ? CupertinoIcons.envelope_badge
                    : CupertinoIcons.envelope_open,
                isRead
                    ? (chinese ? '标为未读' : 'Mark unread')
                    : (chinese ? '标为已读' : 'Mark read'),
                onRead,
              ),
              action(
                'message-toggle-star',
                isStarred ? CupertinoIcons.star_fill : CupertinoIcons.star,
                isStarred
                    ? (chinese ? '取消星标' : 'Remove star')
                    : (chinese ? '加星标' : 'Add star'),
                onStar,
                iconColor: isStarred ? PebbleColors.star : null,
              ),
              action(
                'message-archive',
                isArchived
                    ? CupertinoIcons.arrow_uturn_left
                    : CupertinoIcons.archivebox,
                isArchived
                    ? (chinese ? '移回收件箱' : 'Restore')
                    : (chinese ? '归档' : 'Archive'),
                onArchive,
                disabled: archiveBusy,
              ),
              if (onDelete != null)
                action(
                  'message-delete',
                  isTrashed
                      ? CupertinoIcons.arrow_uturn_left
                      : CupertinoIcons.trash,
                  isTrashed
                      ? (chinese ? '恢复' : 'Restore')
                      : (chinese ? '移到废纸篓' : 'Trash'),
                  onDelete!,
                  disabled: deleteBusy,
                ),
              if (onMove != null)
                action(
                  'message-move',
                  CupertinoIcons.folder,
                  chinese ? '移动' : 'Move',
                  onMove!,
                  disabled: moveBusy,
                ),
            ],
          ),
          if (busy)
            const Padding(
              padding: EdgeInsets.only(bottom: 8),
              child: CupertinoActivityIndicator(),
            ),
          if (isTrashed && onDeletePermanently != null)
            CupertinoButton(
              key: const ValueKey('message-delete-permanent'),
              onPressed: busy || deleteBusy || moveBusy || boardBusy
                  ? null
                  : onDeletePermanently,
              child: Text(
                chinese ? '永久删除' : 'Delete permanently',
                style: TextStyle(
                  color: CupertinoColors.destructiveRed.resolveFrom(context),
                ),
                textAlign: TextAlign.center,
              ),
            ),
          if (status != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Semantics(
                liveRegion: true,
                child: Text(status!, textAlign: TextAlign.center),
              ),
            ),
        ],
      ),
    );
  }
}
