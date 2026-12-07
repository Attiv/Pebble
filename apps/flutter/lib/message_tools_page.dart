import 'package:cupertino_ui/cupertino_ui.dart';

import 'mail_actions.dart';
import 'profile_editing_consent.dart';
import 'rust_api.dart';
import 'assistant_page.dart';

class MessageToolsPage extends StatefulWidget {
  const MessageToolsPage({
    super.key,
    required this.directory,
    required this.actions,
    required this.accountId,
    this.folderId,
    required this.messageId,
    required this.sender,
    required this.isCurrent,
  });
  final String directory;
  final ProfileMailActions actions;
  final String accountId;
  final String? folderId;
  final String messageId;
  final String sender;
  final bool Function() isCurrent;

  @override
  State<MessageToolsPage> createState() => _MessageToolsPageState();
}

class _MessageToolsPageState extends State<MessageToolsPage> {
  final _label = TextEditingController();
  MessageOrganization? _state;
  var _busy = true;
  var _authorized = false;
  var _invalid = false;
  var _changed = false;
  String? _error;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current =>
      mounted &&
      !_invalid &&
      widget.isCurrent() &&
      (!_authorized || widget.actions.authorized);
  bool get _ready => _current && _authorized && !_busy;

  @override
  void initState() {
    super.initState();
    widget.actions.addListener(_sessionChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  void _sessionChanged() {
    if (!mounted || _invalid || !_authorized || widget.actions.authorized) {
      return;
    }
    setState(() {
      _invalid = true;
      _state = null;
      _label.clear();
      _error = null;
    });
  }

  @override
  void dispose() {
    widget.actions.removeListener(_sessionChanged);
    _label.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!_current) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!await allowProfileChanges(
        context: context,
        actions: widget.actions,
        directory: widget.directory,
        isCurrent: () => _current,
      )) {
        return;
      }
      _authorized = true;
      final state = await widget.actions.messageOrganization(
        directory: widget.directory,
        accountId: widget.accountId,
        folderId: widget.folderId,
        messageId: widget.messageId,
        isCurrent: () => _current,
      );
      if (_current) setState(() => _state = state);
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh
              ? '无法读取邮件整理信息，请重试。'
              : 'Mail organization could not be loaded. Retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _run(Future<void> Function() change) async {
    if (!_ready) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await change();
      _changed = true;
      if (_current) await _load();
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh
              ? '更改未能完成，输入已保留。请重试。'
              : 'The change did not finish. Your input is retained. Retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _changeLabel(String name, bool add) => _run(() async {
    await widget.actions.changeMessageLabel(
      directory: widget.directory,
      accountId: widget.accountId,
      folderId: widget.folderId,
      messageId: widget.messageId,
      name: name,
      add: add,
      isCurrent: () => _current,
    );
    if (_current && add) _label.clear();
  });

  Future<void> _snooze(DateTime? until) => _run(
    () => widget.actions.setMessageSnooze(
      directory: widget.directory,
      accountId: widget.accountId,
      folderId: widget.folderId,
      messageId: widget.messageId,
      until: until == null ? null : until.millisecondsSinceEpoch ~/ 1000,
      isCurrent: () => _current,
    ),
  );

  Future<void> _customTime() async {
    if (!_ready) return;
    var date = DateTime.now().add(const Duration(hours: 1));
    setState(() => _busy = true);
    final selected = await showCupertinoModalPopup<DateTime>(
      context: context,
      builder: (sheet) => CupertinoPopupSurface(
        child: SafeArea(
          top: false,
          child: SizedBox(
            height: 350,
            child: Column(
              children: [
                Row(
                  children: [
                    CupertinoButton(
                      onPressed: () => Navigator.pop(sheet),
                      child: Text(_zh ? '取消' : 'Cancel'),
                    ),
                    const Spacer(),
                    CupertinoButton(
                      onPressed: () => Navigator.pop(sheet, date),
                      child: Text(_zh ? '确定' : 'Set reminder'),
                    ),
                  ],
                ),
                Expanded(
                  child: CupertinoDatePicker(
                    initialDateTime: date,
                    minimumDate: DateTime.now(),
                    maximumDate: DateTime(DateTime.now().year + 10),
                    onDateTimeChanged: (value) => date = value,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (selected != null && _ready) await _snooze(selected);
  }

  Future<void> _trust(SenderTrustLevel? level) async {
    if (!_ready) return;
    setState(() => _busy = true);
    final allow = await showCupertinoDialog<bool>(
      context: context,
      builder: (dialog) => CupertinoAlertDialog(
        title: Text(
          level == null
              ? (_zh ? '移除此发件人的信任？' : 'Remove sender trust?')
              : (_zh ? '信任此发件人？' : 'Trust this sender?'),
        ),
        content: Text(
          '${widget.sender}\n${_zh ? '此决定对所有邮箱生效。允许远程图片可能向发件人透露阅读时间及 IP 地址。脚本始终禁用。' : 'This applies across all mailboxes. Remote images can reveal your reading time and IP address. Scripts remain disabled.'}',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(_zh ? '取消' : 'Cancel'),
          ),
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(_zh ? '确认' : 'Confirm'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (allow != true || !_ready) return;
    await _run(
      () => widget.actions.trustMessageSender(
        directory: widget.directory,
        accountId: widget.accountId,
        folderId: widget.folderId,
        messageId: widget.messageId,
        level: level,
        isCurrent: () => _current,
      ),
    );
  }

  Future<void> _assistant() async {
    if (!_ready) return;
    setState(() => _busy = true);
    try {
      await Navigator.of(context).push<void>(
        CupertinoPageRoute(
          builder: (_) => AssistantPage(
            directory: widget.directory,
            actions: widget.actions,
            accountId: widget.accountId,
            folderId: widget.folderId,
            messageId: widget.messageId,
            isCurrent: () => _current,
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    final names =
        state?.labels.map((label) => label.name).toSet() ?? <String>{};
    final now = DateTime.now();
    return PopScope(
      canPop: !_busy,
      child: CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          middle: Text(_zh ? '整理邮件' : 'Organize message'),
        ),
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  if (_invalid)
                    Text(
                      _zh ? '邮件范围或编辑权限已变更，请返回后重新打开。' : 'The message or editing access changed. Go back and reopen.',
                    ),
                  if (_busy) const Center(child: CupertinoActivityIndicator()),
                  if (_error != null)
                    Semantics(liveRegion: true, child: Text(_error!)),
                  if (!_busy && !_invalid && (state == null || _error != null))
                    CupertinoButton(
                      onPressed: _load,
                      child: Text(_zh ? '重试' : 'Retry'),
                    ),
                  if (state != null && !_invalid) ...[
                    CupertinoButton(
                      key: const ValueKey('reader-intelligence'),
                      onPressed: _ready ? _assistant : null,
                      child: Text(
                        _zh ? '摘要与双语翻译' : 'Summary and bilingual translation',
                      ),
                    ),
                    Text(
                      _zh ? '本地标签' : 'Local labels',
                      style: CupertinoTheme.of(context)
                          .textTheme
                          .navTitleTextStyle,
                    ),
                    Text(
                      _zh ? '标签仅保存在此资料库，不改变服务器文件夹。' : 'Labels stay in this profile and leave server folders unchanged.',
                    ),
                    for (final label in state.labels)
                      Row(
                        children: [
                          Expanded(child: Text(label.name)),
                          CupertinoButton(
                            onPressed: _ready
                                ? () => _changeLabel(label.name, false)
                                : null,
                            child: Text(_zh ? '移除' : 'Remove'),
                          ),
                        ],
                      ),
                    CupertinoTextField(
                      key: const ValueKey('new-mail-label'),
                      controller: _label,
                      enabled: _ready,
                      placeholder: _zh
                          ? '新标签（最多 128 字符）'
                          : 'New label (up to 128 characters)',
                      maxLength: 128,
                    ),
                    CupertinoButton(
                      key: const ValueKey('add-mail-label'),
                      onPressed: _ready
                          ? () => _changeLabel(_label.text, true)
                          : null,
                      child: Text(_zh ? '添加标签' : 'Add label'),
                    ),
                    Wrap(
                      spacing: 8,
                      children: [
                        for (final label in state.availableLabels.where(
                          (label) => !names.contains(label.name),
                        ))
                          CupertinoButton(
                            onPressed: _ready
                                ? () => _changeLabel(label.name, true)
                                : null,
                            child: Text(label.name),
                          ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    Text(
                      _zh ? '稍后提醒' : 'Remind me later',
                      style: CupertinoTheme.of(context)
                          .textTheme
                          .navTitleTextStyle,
                    ),
                    Text(
                      _zh ? '提醒保存在本地；应用运行并允许编辑时会自动恢复到原视图。' : 'Reminders stay local and wake in the original view while the app runs with editing enabled.',
                    ),
                    if (state.snoozedUntil != null) ...[
                      Text(
                        DateTime.fromMillisecondsSinceEpoch(
                          state.snoozedUntil! * 1000,
                        ).toLocal().toString(),
                      ),
                      CupertinoButton(
                        key: const ValueKey('wake-message-now'),
                        onPressed: _ready ? () => _snooze(null) : null,
                        child: Text(_zh ? '现在恢复' : 'Wake now'),
                      ),
                    ],
                    CupertinoButton(
                      onPressed: _ready
                          ? () => _snooze(now.add(const Duration(hours: 1)))
                          : null,
                      child: Text(_zh ? '一小时后' : 'In one hour'),
                    ),
                    CupertinoButton(
                      onPressed: _ready
                          ? () => _snooze(
                              DateTime(now.year, now.month, now.day + 1, 9),
                            )
                          : null,
                      child: Text(_zh ? '明天上午 9 点' : 'Tomorrow at 9 AM'),
                    ),
                    CupertinoButton(
                      onPressed: _ready
                          ? () => _snooze(
                              DateTime(now.year, now.month, now.day + 7, 9),
                            )
                          : null,
                      child: Text(_zh ? '一周后上午 9 点' : 'In a week at 9 AM'),
                    ),
                    CupertinoButton(
                      key: const ValueKey('custom-snooze-time'),
                      onPressed: _ready ? _customTime : null,
                      child: Text(_zh ? '选择日期与时间' : 'Choose date and time'),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      _zh ? '发件人信任' : 'Sender trust',
                      style: CupertinoTheme.of(context)
                          .textTheme
                          .navTitleTextStyle,
                    ),
                    Text(widget.sender, textDirection: TextDirection.ltr),
                    Text(
                      state.senderTrust == null
                          ? (_zh ? '尚未信任' : 'Not trusted')
                          : state.senderTrust == SenderTrustLevel.images
                          ? (_zh ? '已允许此发件人的图片' : 'Images trusted')
                          : (_zh ? '已信任此发件人的内容' : 'Sender content trusted'),
                    ),
                    CupertinoButton(
                      onPressed: _ready
                          ? () => _trust(SenderTrustLevel.images)
                          : null,
                      child: Text(
                        _zh ? '始终允许此发件人的图片' : 'Always allow sender images',
                      ),
                    ),
                    CupertinoButton(
                      onPressed: _ready
                          ? () => _trust(SenderTrustLevel.all)
                          : null,
                      child: Text(
                        _zh ? '信任此发件人的全部内容' : 'Trust all sender content',
                      ),
                    ),
                    if (state.senderTrust != null)
                      CupertinoButton(
                        onPressed: _ready ? () => _trust(null) : null,
                        child: Text(_zh ? '移除信任' : 'Remove trust'),
                      ),
                    if (_changed)
                      Semantics(
                        liveRegion: true,
                        child: Text(_zh ? '更改已保存。' : 'Changes saved.'),
                      ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
