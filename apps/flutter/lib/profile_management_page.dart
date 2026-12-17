import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_secondary.dart';
import 'deep_settings_layout.dart';
import 'mail_actions.dart';
import 'profile_editing_consent.dart';
import 'rule_editor_page.dart';
import 'pebble_form.dart';
import 'rust_api.dart';

class ProfileManagementPage extends StatefulWidget {
  const ProfileManagementPage({super.key, required this.actions, this.loadAccounts = listAccountsFromProfile});
  final Future<List<AccountSummary>> Function({required String profileDir}) loadAccounts;
  final ProfileMailActions actions;
  @override
  State<ProfileManagementPage> createState() => _ProfileManagementPageState();
}

class _ProfileManagementPageState extends State<ProfileManagementPage> {
  final _host = TextEditingController();
  final _port = TextEditingController();
  ProfileSettings? _settings;
  List<AccountSummary> _accounts = [];
  String? _directory;
  String _savedHost = '';
  String _savedPort = '';
  String? _status;
  var _busy = true;
  var _authorized = false;
  var _invalid = false;
  var _allowPop = false;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current =>
      mounted && !_invalid && (!_authorized || widget.actions.authorized);
  var _section = 'network';
  bool get _ready => _current && _authorized && !_busy;
  bool get _dirty => _host.text != _savedHost || _port.text != _savedPort;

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
      _settings = null;
      _accounts = [];
      _host.clear();
      _port.clear();
      _status = null;
    });
  }

  @override
  void dispose() {
    widget.actions.removeListener(_sessionChanged);
    _host.dispose();
    _port.dispose();
    super.dispose();
  }

  Future<void> _load({bool replaceProxy = false}) async {
    if (!mounted || !_current) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final directory = await widget.actions.loadDirectory();
      if (!mounted || !_current) return;
      if (_directory != null && directory != _directory) {
        throw StateError('Profile changed');
      }
      _directory = directory;
      if (!await allowProfileChanges(
        context: context,
        actions: widget.actions,
        directory: directory,
        isCurrent: () => _current,
      )) {
        return;
      }
      _authorized = true;
      final settings = await widget.actions.profileSettings(
        directory: directory,
        isCurrent: () => _current,
      );
      final accounts = await widget.loadAccounts(profileDir: directory);
      if (!mounted || !_current) return;
      setState(() {
        if (_settings == null || replaceProxy) {
          _savedHost = settings.proxyHost ?? '';
          _savedPort = settings.proxyPort?.toString() ?? '';
          _host.text = _savedHost;
          _port.text = _savedPort;
        }
        _settings = settings;
        _accounts = accounts;
      });
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh
              ? '无法读取设置，请检查资料库权限后重试。'
              : 'Settings could not be loaded. Check profile access and retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(
    String title,
    String content, {
    bool destructive = false,
  }) async =>
      await showCupertinoDialog<bool>(
            context: context,
            builder: (dialog) => CupertinoAlertDialog(
              title: Text(title),
              content: Text(content),
              actions: [
                CupertinoDialogAction(
                  onPressed: () => Navigator.pop(dialog, false),
                  child: Text(_zh ? '取消' : 'Cancel'),
                ),
                CupertinoDialogAction(
                  isDestructiveAction: destructive,
                  onPressed: () => Navigator.pop(dialog, true),
                  child: Text(_zh ? '确认' : 'Confirm'),
                ),
              ],
            ),
          ) ==
          true &&
      _current;

  Future<void> _run(
    Future<void> Function() change, {
    bool proxy = false,
  }) async {
    if (!_ready) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      await change();
      if (_current) await _load(replaceProxy: proxy);
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh ? '更改未能完成，输入和原记录已保留。请重试。' : 'The change did not finish. Your input and existing records are retained. Retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveProxy() async {
    final host = _host.text.trim();
    final port = int.tryParse(_port.text.trim());
    if (!_ready) return;
    if ((host.isEmpty && _port.text.trim().isNotEmpty) ||
        (host.isNotEmpty && (port == null || port < 1 || port > 65535))) {
      setState(
        () => _status = _zh ? '请输入有效的主机与 1–65535 端口，或同时清空以禁用全局代理。' : 'Enter a host and port 1–65535, or clear both to disable the global proxy.',
      );
      return;
    }
    await _run(
      () => widget.actions.updateGlobalProxy(
        directory: _directory!,
        host: host.isEmpty ? null : host,
        port: host.isEmpty ? null : port,
        isCurrent: () => _current,
      ),
      proxy: true,
    );
  }

  Future<void> _editRule([MailRule? rule]) async {
    if (!_ready) return;
    setState(() => _busy = true);
    try {
      await Navigator.of(context).push<void>(
        CupertinoPageRoute(
          builder: (_) => RuleEditorPage(
            directory: _directory!,
            actions: widget.actions,
            initial: rule,
            isCurrent: () => _current,
          ),
        ),
      );
      if (_current) await _load();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteRule(MailRule rule) async {
    if (!_ready) return;
    setState(() => _busy = true);
    final allow = await _confirm(
      _zh ? '删除此规则？' : 'Delete this rule?',
      rule.name,
      destructive: true,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (allow && _ready) {
      await _run(
        () => widget.actions.deleteMailRule(
          directory: _directory!,
          expected: rule,
          isCurrent: () => _current,
        ),
      );
    }
  }

  Future<void> _removeTrust(SenderTrustEntry entry) async {
    if (!_ready) return;
    setState(() => _busy = true);
    final allow = await _confirm(
      _zh ? '移除此发件人的信任？' : 'Remove sender trust?',
      '${entry.email}\n${_zh ? '此决定对所有邮箱生效。' : 'This applies across all mailboxes.'}',
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (allow && _ready) {
      await _run(
        () => widget.actions.removeSenderTrust(
          directory: _directory!,
          email: entry.email,
          isCurrent: () => _current,
        ),
      );
    }
  }

  Future<void> _dismissFailed() async {
    if (!_ready) return;
    setState(() => _busy = true);
    final allow = await _confirm(
      _zh ? '停止重试所有失败操作？' : 'Dismiss all failed operations?',
      _zh ? '这些失败的更改将不再重试，邮箱中的状态可能仍未更新。此操作不重新发送邮件，也不删除邮件。' : 'These failed changes will no longer retry, and mailbox state may still be unchanged. This does not resend or delete mail.',
      destructive: true,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (allow && _ready) {
      await _run(
        () => widget.actions.dismissFailedOperations(
          directory: _directory!,
          isCurrent: () => _current,
        ),
      );
    }
  }

  Future<void> _close() async {
    if (_busy || _allowPop) return;
    if (_dirty && !_invalid) {
      setState(() => _busy = true);
      final allow = await _confirm(
        _zh ? '放弃未保存的代理设置？' : 'Discard unsaved proxy settings?',
        _zh
            ? '规则和发件人设置已分别保存。'
            : 'Rules and sender policies were saved separately.',
        destructive: true,
      );
      if (!mounted) return;
      setState(() => _busy = false);
      if (!allow) return;
    }
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.pop(context);
    });
  }

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    String accountName(String id) =>
        _accounts.where((a) => a.id == id).firstOrNull?.email ??
        (_zh ? '已移除的账户' : 'Removed account');
    String operationName(String operation) => switch (operation) {
      'send' => _zh ? '发送邮件' : 'Send mail',
      'update_flags' => _zh ? '已读或星标更改' : 'Read or star change',
      'archive' => _zh ? '归档' : 'Archive',
      'delete' => _zh ? '删除' : 'Delete',
      'move' => _zh ? '移动' : 'Move',
      _ => _zh ? '邮件更改' : 'Mail change',
    };
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: PebbleWorkspacePage(
      area: PebbleArea.library,
        navigationBar: CupertinoNavigationBar(
          automaticallyImplyLeading: false,
          leading: CupertinoButton(
            foregroundColor: CupertinoColors.label.resolveFrom(context),
            padding: EdgeInsets.zero,
            onPressed: _busy ? null : _close,
            child: Text(_zh ? '关闭' : 'Close'),
          ),
          middle: Text(_zh ? '隐私、规则与网络' : 'Privacy, rules and network'),
        ),
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.all(20),
                children: [
              ToolTitle(_zh?'资料库策略':'Profile policies', _zh?'选择要管理的项目。规则与信任设置只对当前资料库生效。':'Choose a policy for this profile.',icon:CupertinoIcons.shield),
                  if (_busy) const Center(child: CupertinoActivityIndicator()),
                  if (_invalid)
                    Text(
                      _zh ? '资料库或编辑权限已变更，请关闭后重新打开。' : 'The profile or editing access changed. Close and reopen.',
                    ),
                  if (_status != null)
                    Semantics(liveRegion: true, child: Text(_status!)),
                  if (!_busy && !_invalid)
                    CupertinoButton(
                      onPressed: _load,
                      child: Text(_zh ? '刷新设置' : 'Refresh settings'),
                    ),
                  if (settings != null && !_invalid) ...[
                    SettingsTasks(
                      label: _zh ? '资料库策略' : 'Profile policies',
                      items: [
                        (id:'network', label:_zh?'网络':'Network', icon:CupertinoIcons.globe),
                        (id:'rules', label:_zh?'规则':'Rules', icon:CupertinoIcons.line_horizontal_3_decrease),
                        (id:'trust', label:_zh?'信任':'Trust', icon:CupertinoIcons.lock_shield),
                        (id:'queue', label:_zh?'队列':'Queue', icon:CupertinoIcons.clock),
                      ],
                      selected: _section,
                      onSelect: (id) => setState(() => _section = id),
                    ),
                    if (_section == 'network') PebbleSectionCard(title: _zh ? '全局代理' : 'Global proxy',icon: CupertinoIcons.globe,children: [
                    PebbleFormField(
  fieldKey: const ValueKey('global-proxy-host'),
  controller: _host,
  label: _zh?'代理主机':'Proxy host',
  placeholder: _zh ? '代理主机' : 'Proxy host',
  enabled: _ready,
  onChanged: (_) => setState(() {}),
),
                    const SizedBox(height: 8),
                    PebbleFormField(
                      label:_zh?'端口':'Port',fieldKey: const ValueKey('global-proxy-port'),
                      controller: _port,
                      enabled: _ready,
                      placeholder: _zh ? '端口' : 'Port',
                      keyboardType: TextInputType.number,
                      onChanged: (_) => setState(() {}),
                    ),
                    CupertinoButton(
                      onPressed: _ready && _dirty ? _saveProxy : null,
                      child: Text(_zh ? '保存全局代理' : 'Save global proxy'),
                    ),
                    ]),
                    if (_section == 'rules') PebbleSectionCard(title: _zh ? '自动规则' : 'Mail rules', icon: CupertinoIcons.line_horizontal_3_decrease, children: [
                    Text(
                      _zh ? '按优先级从小到大处理新同步的邮件；不会自动重新处理已有邮件。' : 'Applies to newly synced mail, from lowest priority number to highest. Existing mail is not reprocessed automatically.',
                    ),
                    CupertinoButton(
                      key: const ValueKey('new-mail-rule'),
                      onPressed: _ready ? () => _editRule() : null,
                      child: Text(_zh ? '新建规则' : 'New rule'),
                    ),
                    for (final rule in settings.rules)
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            '${rule.name} · ${rule.priority} · ${rule.isEnabled ? (_zh ? '已启用' : 'Enabled') : (_zh ? '已停用' : 'Disabled')}',
                          ),
                          Wrap(
                            children: [
                              CupertinoButton(
                                onPressed: _ready
                                    ? () => _editRule(rule)
                                    : null,
                                child: Text(_zh ? '编辑' : 'Edit'),
                              ),
                              CupertinoButton(
                                onPressed: _ready
                                    ? () => _deleteRule(rule)
                                    : null,
                                child: Text(_zh ? '删除' : 'Delete'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ]),
                    if (_section == 'trust') PebbleSectionCard(title: _zh ? '受信任发件人' : 'Trusted senders', icon: CupertinoIcons.person_crop_circle, children: [
                    Text(
                      _zh ? '发件人策略对资料库内所有邮箱生效，可在邮件阅读器中添加。' : 'Sender policies apply across this profile. Add them from a message reader.',
                    ),
                    for (final entry in settings.trustedSenders)
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(entry.email, textDirection: TextDirection.ltr),
                          Text(
                            entry.level == SenderTrustLevel.images
                                ? (_zh ? '允许图片' : 'Images allowed')
                                : (_zh ? '信任内容' : 'Content trusted'),
                          ),
                          CupertinoButton(
                            onPressed: _ready
                                ? () => _removeTrust(entry)
                                : null,
                            child: Text(_zh ? '移除信任' : 'Remove trust'),
                          ),
                        ],
                      ),
                    ]),
                    if (_section == 'queue') PebbleSectionCard(title: _zh ? '待处理邮件更改' : 'Pending mail changes', icon: CupertinoIcons.clock, children: [
                    Text(
                      '${_zh ? '等待' : 'Pending'} ${settings.pendingCount} · ${_zh ? '处理中' : 'In progress'} ${settings.inProgressCount} · ${_zh ? '失败' : 'Failed'} ${settings.failedCount}',
                    ),
                    Text(
                      _zh ? '列出最近 500 项活跃操作。重试不会自动重新发送未确认结果的邮件。' : 'Shows up to 500 active operations. Retry does not resend mail with an unconfirmed delivery outcome.',
                    ),
                    for (final op in settings.pending)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          '${operationName(op.operation)} · ${accountName(op.accountId)}\n${op.status == 'failed'
                              ? (_zh ? '已失败' : 'Failed')
                              : op.status == 'in_progress'
                              ? (_zh ? '处理中' : 'In progress')
                              : (_zh ? '等待重试' : 'Waiting to retry')} · ${_zh ? '尝试' : 'Attempts'} ${op.attempts}',
                        ),
                      ),
                    CupertinoButton(
                      onPressed: _ready
                          ? () => _run(() => widget.actions.retry())
                          : null,
                      child: Text(
                        _zh ? '立即重试安全的邮件更改' : 'Retry eligible mail changes now',
                      ),
                    ),
                    CupertinoButton(
                      onPressed: _ready && settings.failedCount > 0
                          ? _dismissFailed
                          : null,
                      child: Text(
                        _zh ? '停止重试失败操作' : 'Dismiss failed operations',
                      ),
                    ),
                    ]),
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
