import 'package:cupertino_ui/cupertino_ui.dart';

import 'meeting_invitation_page.dart';
import 'rust_api.dart';

class MeetingInvitationCard extends StatefulWidget {
  const MeetingInvitationCard({
    super.key,
    required this.directory,
    required this.accountId,
    required this.folderId,
    required this.messageId,
    required this.isCurrent,
    required this.onDetails,
    this.loadCached = getCachedMeetingInvitationFromProfile,
  });

  final String directory;
  final String accountId;
  final String? folderId;
  final String messageId;
  final bool Function() isCurrent;
  final VoidCallback? onDetails;
  final LoadCachedInvitation loadCached;

  @override
  State<MeetingInvitationCard> createState() => _MeetingInvitationCardState();
}

class _MeetingInvitationCardState extends State<MeetingInvitationCard> {
  late Future<MeetingInvitation?> _cached;
  var _generation = 0;

  void _load() {
    final generation = ++_generation;
    final directory = widget.directory;
    final account = widget.accountId;
    final folder = widget.folderId;
    final message = widget.messageId;
    final load = widget.loadCached;
    _cached = Future<MeetingInvitation?>.sync(() async {
      if (!widget.isCurrent()) return null;
      final value = await load(
        profileDir: directory,
        accountId: account,
        folderId: folder,
        messageId: message,
      );
      return mounted && generation == _generation && widget.isCurrent()
          ? value
          : null;
    });
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(MeetingInvitationCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.directory != widget.directory ||
        oldWidget.accountId != widget.accountId ||
        oldWidget.folderId != widget.folderId ||
        oldWidget.messageId != widget.messageId ||
        oldWidget.loadCached != widget.loadCached) {
      _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.isCurrent()) return const SizedBox.shrink();
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    return FutureBuilder<MeetingInvitation?>(
      future: _cached,
      builder: (context, snapshot) {
        if (!widget.isCurrent()) return const SizedBox.shrink();
        final invitation =
            snapshot.connectionState == ConnectionState.done &&
                !snapshot.hasError
            ? snapshot.data
            : null;
        final cancelled = invitation?.cancelled == true;
        return Container(
          key: const ValueKey('inline-meeting-invitation'),
          margin: const EdgeInsets.fromLTRB(20, 8, 20, 12),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: CupertinoColors.secondarySystemBackground.resolveFrom(
              context,
            ),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(CupertinoIcons.calendar, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      cancelled
                          ? (zh ? '已取消的邀请' : 'Cancelled invitation')
                          : (zh ? '日历邀请' : 'Calendar invitation'),
                      style: CupertinoTheme.of(context)
                          .textTheme
                          .navTitleTextStyle,
                    ),
                  ),
                ],
              ),
              if (invitation != null) ...[
                if (invitation.summary?.isNotEmpty == true)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      invitation.summary!,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                if (invitation.start != null)
                  Text(
                    '${zh ? '开始' : 'Starts'}: ${formatInvitationTime(invitation.start!, zh)}',
                  ),
                if (invitation.end != null)
                  Text(
                    '${zh ? '结束' : 'Ends'}: ${formatInvitationTime(invitation.end!, zh)}',
                  ),
                if (invitation.allDay) Text(zh ? '全天' : 'All day'),
                if (invitation.recurring) Text(zh ? '重复活动' : 'Recurring event'),
                if (invitation.location?.isNotEmpty == true)
                  Text(
                    '${zh ? '地点' : 'Location'}: ${invitation.location!}',
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                if (invitation.organizerName?.isNotEmpty == true ||
                    invitation.organizerEmail?.isNotEmpty == true)
                  Text(
                    '${zh ? '组织者' : 'Organizer'}: ${[invitation.organizerName, invitation.organizerEmail].whereType<String>().where((value) => value.isNotEmpty).join(' · ')}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
              ] else if (snapshot.connectionState == ConnectionState.waiting)
                const Padding(
                  padding: EdgeInsets.all(8),
                  child: CupertinoActivityIndicator(),
                )
              else
                Text(
                  zh ? '本地预览暂不可用，可打开详情查看。' : 'A local preview is unavailable. Open details to inspect the invitation.',
                ),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: CupertinoButton(
                  key: const ValueKey('inline-invitation-details'),
                  onPressed: widget.onDetails == null
                      ? null
                      : () {
                          if (widget.isCurrent()) widget.onDetails?.call();
                        },
                  child: Text(zh ? '查看邀请' : 'View invitation'),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
