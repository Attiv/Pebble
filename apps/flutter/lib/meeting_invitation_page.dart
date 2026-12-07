import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'calendar_handoff.dart';
import 'mail_actions.dart';
import 'profile_accounts.dart';
import 'profile_editing_consent.dart';
import 'rust_api.dart';

typedef LoadCachedInvitation = Future<MeetingInvitation?> Function({
  required String profileDir,
  required String accountId,
  required String? folderId,
  required String messageId,
});
typedef ReadCachedInvitation = Future<AttachmentExport> Function({
  required String profileDir,
  required String accountId,
  required String? folderId,
  required String messageId,
});

String formatInvitationTime(InvitationTime time, bool chinese) {
  if (time.dateOnly) return time.local;
  final seconds = time.utcEpoch?.toInt();
  if (seconds != null &&
      seconds >= -8640000000000 &&
      seconds <= 8640000000000) {
    return '${DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true).toLocal()} (${chinese ? '本地时间' : 'local time'})';
  }
  return '${time.local}${time.tzid == null ? '' : ' (${time.tzid})'}';
}

class MeetingInvitationPage extends StatefulWidget {
  const MeetingInvitationPage({
    super.key,
    required this.directory,
    required this.accountId,
    required this.folderId,
    required this.messageId,
    required this.actions,
    required this.current,
    required this.isCurrent,
    this.loadDirectory = loadProfileDirectory,
    this.loadCached = getCachedMeetingInvitationFromProfile,
    this.readCached = readCachedCalendarInvitationFromProfile,
    this.handoff = handoffCalendarInvitation,
  });

  final String directory;
  final String accountId;
  final String? folderId;
  final String messageId;
  final ProfileMailActions actions;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final Future<String> Function() loadDirectory;
  final LoadCachedInvitation loadCached;
  final ReadCachedInvitation readCached;
  final Future<bool> Function(
    AttachmentExport, {
    required bool Function() isCurrent,
  })
  handoff;

  @override
  State<MeetingInvitationPage> createState() => _MeetingInvitationPageState();
}

class _MeetingInvitationPageState extends State<MeetingInvitationPage> {
  late final _identity = (
    widget.directory,
    widget.accountId,
    widget.folderId,
    widget.messageId,
    widget.actions,
    widget.current,
  );
  bool _invalid = false;
  bool _authorized = false;
  bool _busy = false;
  bool _loaded = false;
  bool? _handedOff;
  String? _error;
  MeetingInvitation? _invitation;
  MeetingInvitationCheck? _check;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current =>
      mounted &&
      !_invalid &&
      widget.current.value &&
      widget.isCurrent() &&
      _identity ==
          (
            widget.directory,
            widget.accountId,
            widget.folderId,
            widget.messageId,
            widget.actions,
            widget.current,
          ) &&
      (!_authorized || widget.actions.authorized);

  @override
  void initState() {
    super.initState();
    widget.actions.addListener(_sessionChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    widget.actions.removeListener(_sessionChanged);
    super.dispose();
  }

  void _sessionChanged() {
    if (!mounted || _invalid || !_authorized || widget.actions.authorized) {
      return;
    }
    setState(() {
      _invalid = true;
      _invitation = null;
      _check = null;
      _error = null;
    });
  }

  Future<bool> _sameProfile() async {
    if (!_current) return false;
    final directory = await widget.loadDirectory();
    if (!_current) return false;
    if (directory == widget.directory) return true;
    setState(() {
      _invalid = true;
      _invitation = null;
      _check = null;
    });
    return false;
  }

  Future<void> _load() async {
    if (_busy || !_current) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!await _sameProfile()) return;
      final invitation = await widget.loadCached(
        profileDir: widget.directory,
        accountId: widget.accountId,
        folderId: widget.folderId,
        messageId: widget.messageId,
      );
      if (!await _sameProfile()) return;
      setState(() {
        _invitation = invitation;
        _loaded = true;
        _check = null;
        _handedOff = null;
      });
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh ? '无法读取本机邀请，可重试或检查服务器原件。' : 'Could not read the local invitation. Retry or check the server original.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _authorize() async {
    final allowed = await allowProfileChanges(
      context: context,
      actions: widget.actions,
      directory: widget.directory,
      isCurrent: () => _current,
    );
    if (!allowed || !_current) return false;
    _authorized = true;
    return true;
  }

  Future<void> _inspect() async {
    if (_busy || !_current) return;
    setState(() {
      _busy = true;
      _error = null;
      _handedOff = null;
    });
    try {
      if (!await _sameProfile() || !await _authorize()) return;
      final check = await widget.actions.checkMeetingInvitation(
        directory: widget.directory,
        accountId: widget.accountId,
        folderId: widget.folderId,
        messageId: widget.messageId,
        isCurrent: () => _current,
      );
      if (!await _sameProfile()) return;
      setState(() {
        _check = check;
        _invitation = check.invitation;
        _loaded = true;
      });
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh ? '无法检查原件。此功能支持可用的 IMAP 邮件，原件上限 20 MiB；请检查连接后重试。' : 'Could not check the original. This requires an available IMAP message up to 20 MiB. Check the connection and retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openCalendar() async {
    if (_busy || !_current || _invitation == null || _invitation!.cancelled) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _handedOff = null;
    });
    try {
      final accepted = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(
            _zh ? '将邀请交给日历应用？' : 'Open invitation in a calendar app?',
          ),
          content: Text(
            _zh ? '原始日历文件会交给系统应用。请在日历应用中检查事件并完成导入；这不会自动发送参会回复。' : 'The original calendar file is handed to a system app. Review and finish importing there. This does not automatically send an RSVP.',
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(_zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, true),
              child: Text(_zh ? '交给日历应用' : 'Open calendar app'),
            ),
          ],
        ),
      );
      if (accepted != true || !await _sameProfile()) return;
      bool handedOff;
      if (_invitation!.attachmentId != null) {
        final file = await widget.readCached(
          profileDir: widget.directory,
          accountId: widget.accountId,
          folderId: widget.folderId,
          messageId: widget.messageId,
        );
        if (!await _sameProfile()) return;
        handedOff = await widget.handoff(file, isCurrent: () => _current);
      } else {
        if (!await _authorize()) return;
        handedOff = await widget.actions.handoffOriginalCalendarInvitation(
          directory: widget.directory,
          accountId: widget.accountId,
          folderId: widget.folderId,
          messageId: widget.messageId,
          isCurrent: () => _current,
        );
      }
      if (_current) setState(() => _handedOff = handedOff);
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh ? '无法交接邀请，可能已取消或没有可用的日历应用。请重新检查邀请后重试。' : 'The invitation could not be handed off. It may be cancelled or no calendar app is available. Check it again and retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _time(InvitationTime time) {
    return formatInvitationTime(time, _zh);
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: widget.current,
    builder: (context, valid, _) {
      final current = valid && _current;
      final invitation = _invitation;
      final check = _check;
      final ink = CupertinoColors.label.resolveFrom(context);
      return PopScope(
        canPop: !_busy,
        child: CupertinoPageScaffold(
          navigationBar: CupertinoNavigationBar(
            middle: Text(_zh ? '会议邀请' : 'Meeting invitation'),
          ),
          child: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!current)
                        Text(
                          _zh ? '原邮件或编辑会话已不可用，请返回后重新打开。' : 'The original message or editing session is unavailable. Go back and reopen.',
                        )
                      else ...[
                        if (invitation != null) ...[
                          Semantics(
                            header: true,
                            child: Text(
                              invitation.summary ??
                                  (_zh ? '无主题会议' : 'Untitled meeting'),
                              style: CupertinoTheme.of(context)
                                  .textTheme
                                  .navTitleTextStyle,
                            ),
                          ),
                          const SizedBox(height: 16),
                          if (invitation.cancelled)
                            Text(
                              _zh ? '此邀请已取消，不能添加到日历。' : 'This invitation was cancelled and cannot be added.',
                            ),
                          if (invitation.allDay)
                            Text(_zh ? '全天事件' : 'All-day event'),
                          if (invitation.recurring)
                            Text(
                              _zh ? '重复事件；完整规则保留在原始日历文件中。' : 'Repeating event. The original calendar file retains its complete rules.',
                            ),
                          if (invitation.start != null)
                            Text(
                              '${_zh ? '开始' : 'Starts'}: ${_time(invitation.start!)}',
                            ),
                          if (invitation.end != null)
                            Text(
                              '${_zh ? '结束' : 'Ends'}: ${_time(invitation.end!)}',
                            ),
                          if (invitation.location != null)
                            Text(
                              '${_zh ? '地点' : 'Location'}: ${invitation.location}',
                            ),
                          if (invitation.organizerName != null)
                            Text(
                              '${_zh ? '组织者' : 'Organizer'}: ${invitation.organizerName}',
                            ),
                          if (invitation.organizerEmail != null)
                            Text(
                              invitation.organizerEmail!,
                              textDirection: TextDirection.ltr,
                            ),
                          const SizedBox(height: 16),
                          CupertinoButton.filled(
                            key: const ValueKey('open-calendar-invitation'),
                            foregroundColor: const Color(0xff1e1e1e),
                            onPressed: _busy || invitation.cancelled
                                ? null
                                : _openCalendar,
                            child: Text(
                              _zh ? '交给日历应用' : 'Open in calendar app',
                            ),
                          ),
                        ] else if (_loaded)
                          Text(
                            _zh
                                ? '没有找到可读的会议邀请。'
                                : 'No readable meeting invitation was found.',
                          ),
                        if (_handedOff != null)
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              _handedOff!
                                  ? (_zh
                                        ? '已交给系统，请在日历应用中检查并完成导入。'
                                        : 'Handed to the system. Review and finish importing in the calendar app.')
                                  : (_zh
                                        ? '未完成交接。'
                                        : 'The handoff was not completed.'),
                            ),
                          ),
                        if (_busy)
                          Padding(
                            padding: EdgeInsets.all(16),
                            child: Center(
                              child: CupertinoActivityIndicator(
                                animating:
                                    ModalRoute.isCurrentOf(context) ?? true,
                              ),
                            ),
                          ),
                        if (_error != null)
                          Semantics(liveRegion: true, child: Text(_error!)),
                        const SizedBox(height: 20),
                        CupertinoButton(
                          key: const ValueKey('reload-cached-invitation'),
                          foregroundColor: ink,
                          onPressed: _busy ? null : _load,
                          child: Text(
                            _zh ? '重新读取本机邀请' : 'Reload local invitation',
                          ),
                        ),
                        Text(
                          _zh
                              ? '检查服务器原件需要编辑授权以读取账户凭据；只读取原件，不标为已读。原件上限 20 MiB，日历文件上限 2 MiB。'
                              : 'Checking the server original needs editing authorization to access account credentials. It does not mark mail as read. Limits: 20 MiB original, 2 MiB calendar file.',
                        ),
                        CupertinoButton(
                          key: const ValueKey('inspect-original-invitation'),
                          foregroundColor: ink,
                          onPressed: _busy ? null : _inspect,
                          child: Text(
                            _zh
                                ? '检查服务器原件（IMAP）'
                                : 'Check server original (IMAP)',
                          ),
                        ),
                        if (check != null) ...[
                          const SizedBox(height: 16),
                          Semantics(
                            header: true,
                            child: Text(
                              _zh ? '邀请诊断' : 'Invitation diagnostics',
                              style: CupertinoTheme.of(context)
                                  .textTheme
                                  .navTitleTextStyle,
                            ),
                          ),
                          Text(
                            '${_zh ? '日历部分' : 'Calendar parts'}: ${check.calendarParts}',
                          ),
                          if (check.mimeTypes.isNotEmpty)
                            Text('MIME: ${check.mimeTypes.join(', ')}'),
                          if (check.methods.isNotEmpty)
                            Text('METHOD: ${check.methods.join(', ')}'),
                          if (check.hasOutlookLink)
                            Text(
                              _zh ? '含 Outlook 网页会议链接；链接本身不是可导入的日历事件。' : 'Contains an Outlook web meeting link. A link alone is not an importable calendar event.',
                            ),
                          if (check.hasTnef)
                            Text(
                              _zh ? '含 TNEF/winmail.dat，部分邀请内容可能无法读取。' : 'Contains TNEF/winmail.dat. Some invitation content may be unreadable.',
                            ),
                          if (check.incomplete)
                            Text(
                              _zh ? '诊断不完整；未推断缺失的时间或重复规则。' : 'Diagnostics are incomplete. Missing timings and recurrence rules were not inferred.',
                            ),
                          for (final event in check.events) ...[
                            if (event.start != null)
                              Text('DTSTART: ${event.start}'),
                            if (event.end != null) Text('DTEND: ${event.end}'),
                            if (event.duration != null)
                              Text('DURATION: ${event.duration}'),
                          ],
                        ],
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
