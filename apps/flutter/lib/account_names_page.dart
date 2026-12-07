import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'mail_actions.dart';
import 'account_sync_folders_editor.dart';
import 'account_xoauth2_editor.dart';
import 'account_color_editor.dart';
import 'account_colors.dart';
import 'account_draft_connection.dart';
import 'account_incoming_editor.dart';
import 'account_identity_editor.dart';
import 'account_password_editor.dart';
import 'account_proxy_editor.dart';
import 'account_smtp_editor.dart';
import 'manual_account_page.dart';
import 'oauth_account_page.dart';
import 'profile_accounts.dart';
import 'rust_api.dart';

class AccountNamesPage extends StatefulWidget {
  const AccountNamesPage({
    super.key,
    this.loadAccounts = loadProfileAccounts,
    this.loadDirectory = loadProfileDirectory,
    this.actions,
  });

  final Future<List<AccountSummary>> Function() loadAccounts;
  final Future<String> Function() loadDirectory;
  final ProfileMailActions? actions;

  @override
  State<AccountNamesPage> createState() => _AccountNamesPageState();
}

class _AccountNamesPageState extends State<AccountNamesPage> {
  late Future<List<AccountSummary>> _accounts = _load();
  String? _directory;
  ValueNotifier<bool>? _selection;
  var _generation = 0;

  void _invalidateSelection() {
    final current = _selection;
    if (current == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(_selection, current)) current.value = false;
    });
  }

  Future<List<AccountSummary>> _load() async {
    final generation = ++_generation;
    _invalidateSelection();
    final directory = await widget.loadDirectory();
    final accounts = await widget.loadAccounts();
    if (!mounted || generation != _generation) return [];
    if (directory != await widget.loadDirectory()) {
      throw StateError('Profile changed');
    }
    if (!mounted || generation != _generation) return [];
    _directory = directory;
    return accounts;
  }

  @override
  void didUpdateWidget(AccountNamesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.loadAccounts != widget.loadAccounts ||
        oldWidget.loadDirectory != widget.loadDirectory ||
        oldWidget.actions != widget.actions) {
      _accounts = _load();
    }
  }

  @override
  void dispose() {
    _generation++;
    _invalidateSelection();
    super.dispose();
  }

  Future<void> _edit(AccountSummary account) async {
    if (_selection != null || _directory == null) return;
    final current = ValueNotifier(true);
    _selection = current;
    final generation = _generation;
    final directory = _directory!;
    try {
      final saved = await showCupertinoModalPopup<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => _AccountNameEditor(
          account: account,
          directory: directory,
          current: current,
          isCurrent: () => mounted && generation == _generation,
          actions: widget.actions ?? profileMailActions,
        ),
      );
      if (mounted && generation == _generation && saved == true) {
        setState(() {
          _accounts = _load();
        });
      }
    } finally {
      _selection = null;
      current.dispose();
    }
  }

  Future<void> _addManualAccount([OAuthProvider? provider]) async {
    if (_selection != null || _directory == null) return;
    final current = ValueNotifier(true);
    _selection = current;
    final generation = _generation;
    final directory = _directory!;
    try {
      final saved = await Navigator.of(context).push<bool>(
        CupertinoPageRoute(
          builder: (context) => provider != null
              ? OAuthAccountPage(
                  profileDirectory: directory,
                  current: current,
                  isCurrent: () => mounted && generation == _generation,
                  actions: widget.actions ?? profileMailActions,
                  provider: provider,
                )
              : ManualAccountPage(
                  profileDirectory: directory,
                  current: current,
                  isCurrent: () => mounted && generation == _generation,
                  actions: widget.actions ?? profileMailActions,
                ),
        ),
      );
      if (mounted &&
          generation == _generation &&
          (saved == true || provider != null)) {
        setState(() => _accounts = _load());
      }
    } finally {
      _selection = null;
      current.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        middle: Text(zh ? '账户名称与标签' : 'Account names'),
      ),
      child: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: FutureBuilder<List<AccountSummary>>(
              future: _accounts,
              builder: (context, snapshot) => ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  Text(
                    zh ? '发件名称会显示在你发送的邮件中；账户标签只在本机帮助区分邮箱。' : 'The sender name appears on outgoing mail. The account label helps identify a mailbox on this device.',
                  ),
                  const SizedBox(height: 20),
                  if (snapshot.connectionState != ConnectionState.done)
                    CupertinoActivityIndicator(
                      animating: ModalRoute.isCurrentOf(context) ?? true,
                    )
                  else if (snapshot.hasError) ...[
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        zh
                            ? '无法读取账户，请重试。'
                            : 'Could not read accounts. Please retry.',
                      ),
                    ),
                    CupertinoButton(
                      onPressed: () => setState(() {
                        _accounts = _load();
                      }),
                      child: Text(zh ? '重试' : 'Retry'),
                    ),
                  ] else ...[
                    if (snapshot.data!.isEmpty)
                      Text(
                        zh
                            ? '没有已保存的账户。可登录 Google / Microsoft 或添加 IMAP / POP3 邮箱。'
                            : 'No saved accounts. Sign in to Google / Microsoft or add an IMAP / POP3 mailbox.',
                      )
                    else
                      for (final account in snapshot.data!)
                        CupertinoButton(
                          key: ValueKey('account-names-${account.id}'),
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          alignment: AlignmentDirectional.centerStart,
                          onPressed: () => _edit(account),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              ExcludeSemantics(
                                child: Icon(
                                  CupertinoIcons.circle_fill,
                                  size: 12,
                                  color:
                                      savedAccountColor(account.color) ??
                                      CupertinoColors.secondaryLabel
                                          .resolveFrom(context),
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                account.accountLabel ??
                                    (account.displayName.isEmpty
                                        ? account.email
                                        : account.displayName),
                                style: TextStyle(
                                  color: CupertinoColors.label.resolveFrom(
                                    context,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                account.email,
                                textDirection: TextDirection.ltr,
                                style: TextStyle(
                                  color: CupertinoColors.label
                                      .resolveFrom(context)
                                      .withValues(alpha: .72),
                                ),
                              ),
                            ],
                          ),
                        ),
                    for (final provider in OAuthProvider.values)
                      CupertinoButton(
                        key: ValueKey('add-oauth-${provider.name}'),
                        onPressed: _directory != null && _selection == null
                            ? () => _addManualAccount(provider)
                            : null,
                        child: Text(
                          provider == OAuthProvider.gmail
                              ? (zh ? '添加 Google 邮箱' : 'Add Google mailbox')
                              : (zh
                                    ? '添加 Microsoft 邮箱'
                                    : 'Add Microsoft mailbox'),
                        ),
                      ),
                    CupertinoButton.filled(
                      key: const ValueKey('add-manual-account'),
                      onPressed: _directory != null && _selection == null
                          ? () => _addManualAccount()
                          : null,
                      child: Text(
                        zh ? '添加 IMAP / POP3 账户' : 'Add IMAP / POP3 account',
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      zh ? 'Google / Microsoft 登录使用系统浏览器；手动账户使用已有的安全连接设置。' : 'Google / Microsoft sign-in uses the system browser. Manual accounts use the existing secure connection settings.',
                      style: TextStyle(
                        color: CupertinoColors.secondaryLabel.resolveFrom(
                          context,
                        ),
                      ),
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

class _AccountNameEditor extends StatefulWidget {
  const _AccountNameEditor({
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
  State<_AccountNameEditor> createState() => _AccountNameEditorState();
}

class _AccountNameEditorState extends State<_AccountNameEditor> {
  AccountSummary? _verifiedAccount;
  AccountSummary get _account => _verifiedAccount ?? widget.account;
  var _verifyingIdentity = false;
  var _identitySaved = false;
  var _identityError = false;
  bool get _current => widget.current.value && widget.isCurrent();
  late final _name = TextEditingController(text: _account.displayName);
  late final _label = TextEditingController(text: _account.accountLabel ?? '');
  var _busy = false;
  var _checking = false;
  var _editingProxy = false;
  var _editingImapControls = false;
  var _imapControlsError = false;
  var _imapControlsSaved = false;
  var _testingDraft = false;
  var _editingPassword = false;
  var _editingSmtp = false;
  var _editingIncoming = false;
  var _editingColor = false;
  var _colorSaved = false;
  late String? _color = _account.color;
  var _deletingAccount = false;
  var _deleteError = false;
  var _smtpSaved = false;
  var _smtpError = false;
  var _incomingSaved = false;
  var _incomingError = false;
  var _passwordSaved = false;
  var _proxyError = false;
  bool? _connectionSucceeded;
  bool get _working =>
      _busy ||
      _checking ||
      _editingProxy ||
      _editingImapControls ||
      _testingDraft ||
      _editingPassword ||
      _editingSmtp ||
      _editingIncoming ||
      _editingColor ||
      _verifyingIdentity ||
      _deletingAccount;
  var _error = false;
  var _confirming = false;
  bool get _dirty =>
      _name.text != _account.displayName ||
      _label.text != (_account.accountLabel ?? '');

  @override
  void dispose() {
    _name.dispose();
    _label.dispose();
    super.dispose();
  }

  Future<bool> _confirm(
    String title,
    String message,
    String action, {
    bool destructive = false,
  }) async {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    return await showCupertinoDialog<bool>(
          context: context,
          builder: (context) => CupertinoAlertDialog(
            title: Text(title),
            content: Text(message),
            actions: [
              CupertinoDialogAction(
                isDefaultAction: destructive,
                textStyle: TextStyle(
                  color: CupertinoColors.label.resolveFrom(context),
                ),
                onPressed: () => Navigator.pop(context, false),
                child: Text(zh ? '取消' : 'Cancel'),
              ),
              CupertinoDialogAction(
                isDestructiveAction: destructive,
                textStyle: TextStyle(
                  color: destructive
                      ? CupertinoColors.destructiveRed.resolveFrom(context)
                      : CupertinoColors.label.resolveFrom(context),
                ),
                onPressed: () => Navigator.pop(context, true),
                child: Text(action),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _cancel() async {
    if (_working || _confirming) return;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    _confirming = true;
    try {
      if (_dirty &&
          _current &&
          !await _confirm(
            zh ? '放弃更改？' : 'Discard changes?',
            zh
                ? '未保存的名称和标签将被丢弃。'
                : 'Unsaved names and labels will be discarded.',
            zh ? '放弃更改' : 'Discard',
          )) {
        return;
      }
      if (mounted) {
        Navigator.pop(
          context,
          _colorSaved || _identitySaved || _imapControlsSaved,
        );
      }
    } finally {
      _confirming = false;
    }
  }

  Future<bool> _authorize() async {
    if (!widget.actions.authorized) {
      final zh = Localizations.localeOf(context).languageCode == 'zh';
      final allowed = await _confirm(
        zh ? '允许更改当前资料库？' : 'Allow changes to this profile?',
        zh ? '请先关闭使用同一资料库的旧客户端。此操作会开启当前资料库编辑；邮件更改也会按现有设置重试。' : 'Close the other client using this profile first. This enables profile editing and retries saved mail changes.',
        zh ? '允许更改' : 'Allow changes',
      );
      if (!mounted || !_current || !allowed) return false;
      if (!await widget.actions.authorize(
        expectedDirectory: widget.directory,
      )) {
        return false;
      }
    }
    return mounted && _current;
  }

  Future<void> _verifyIdentity() async {
    if (_working || _confirming || !_current) return;
    setState(() {
      _verifyingIdentity = true;
      _identityError = false;
    });
    try {
      if (!await _authorize() || !mounted || !_current) return;
      final saved = await showCupertinoModalPopup<AccountSummary>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AccountIdentityEditor(
          account: _account,
          directory: widget.directory,
          current: widget.current,
          isCurrent: () => mounted && _current,
          actions: widget.actions,
        ),
      );
      if (saved != null && mounted && _current) {
        setState(() {
          _verifiedAccount = saved;
          _identitySaved = true;
        });
      }
    } catch (_) {
      if (mounted && _current) setState(() => _identityError = true);
    } finally {
      if (mounted) setState(() => _verifyingIdentity = false);
    }
  }

  Future<void> _editImapControls({required bool folders}) async {
    if (_working || _confirming || !_current || _account.provider != 'imap') {
      return;
    }
    setState(() {
      _editingImapControls = true;
      _imapControlsError = false;
      _imapControlsSaved = false;
    });
    try {
      if (!await _authorize() || !mounted || !_current) return;
      final saved = await showCupertinoModalPopup<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => folders
            ? AccountSyncFoldersEditor(
                account: _account,
                directory: widget.directory,
                current: widget.current,
                isCurrent: () => mounted && _current,
                actions: widget.actions,
              )
            : AccountXoauth2Editor(
                account: _account,
                directory: widget.directory,
                current: widget.current,
                isCurrent: () => mounted && _current,
                actions: widget.actions,
              ),
      );
      if (mounted && _current && saved == true) {
        setState(() {
          _imapControlsSaved = true;
          _connectionSucceeded = null;
        });
      }
    } catch (_) {
      if (mounted && _current) setState(() => _imapControlsError = true);
    } finally {
      if (mounted) setState(() => _editingImapControls = false);
    }
  }

  Future<void> _editProxy() async {
    if (_working || _confirming || !_current) return;
    setState(() {
      _editingProxy = true;
      _proxyError = false;
    });
    try {
      if (!await _authorize()) return;
      if (!mounted || !_current) return;
      final saved = await showCupertinoModalPopup<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AccountProxyEditor(
          account: _account,
          directory: widget.directory,
          current: widget.current,
          isCurrent: () => mounted && _current,
          actions: widget.actions,
        ),
      );
      if (mounted && _current && saved == true) {
        setState(() => _connectionSucceeded = null);
      }
    } catch (_) {
      if (mounted && _current) setState(() => _proxyError = true);
    } finally {
      if (mounted) setState(() => _editingProxy = false);
    }
  }

  Future<void> _testConnection() async {
    if (_working || _confirming || !_current) return;
    setState(() {
      _checking = true;
      _connectionSucceeded = null;
    });
    try {
      if (!await _authorize()) return;
      await widget.actions.testAccountConnection(
        profileDirectory: widget.directory,
        accountId: _account.id,
      );
      if (mounted && _current) setState(() => _connectionSucceeded = true);
    } catch (_) {
      if (mounted && _current) setState(() => _connectionSucceeded = false);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _testDraftConnection({bool smtp = false}) async {
    if (_working || _confirming || !_current) return;
    final pop3 = _account.provider == 'pop3';
    setState(() => _testingDraft = true);
    try {
      await showCupertinoModalPopup<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AccountDraftConnection(
          protocol: smtp
              ? DraftFormProtocol.smtp
              : (pop3 ? DraftFormProtocol.pop3 : DraftFormProtocol.imap),
          current: widget.current,
          isCurrent: () => mounted && _current,
          authorize: _authorize,
          check: (request) => smtp
              ? widget.actions.testDraftSmtpConnection(
                  profileDirectory: widget.directory,
                  request: request,
                )
              : widget.actions.testDraftIncomingConnection(
                  profileDirectory: widget.directory,
                  protocol: pop3
                      ? DraftIncomingProtocol.pop3
                      : DraftIncomingProtocol.imap,
                  request: request,
                ),
        ),
      );
    } finally {
      if (mounted) setState(() => _testingDraft = false);
    }
  }

  Future<void> _editPassword() async {
    if (_working || _confirming || !_current) return;
    setState(() {
      _editingPassword = true;
      _passwordSaved = false;
    });
    try {
      final saved = await showCupertinoModalPopup<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AccountPasswordEditor(
          email: _account.email,
          current: widget.current,
          isCurrent: () => mounted && _current,
          authorize: _authorize,
          save: (slot, password) => widget.actions.replaceManualPassword(
            profileDirectory: widget.directory,
            accountId: _account.id,
            slot: slot,
            password: password,
          ),
        ),
      );
      if (saved == true && mounted && _current) {
        setState(() {
          _passwordSaved = true;
          _connectionSucceeded = null;
        });
      }
    } finally {
      if (mounted) setState(() => _editingPassword = false);
    }
  }

  Future<void> _editSmtp() async {
    if (_working || _confirming || !_current) return;
    setState(() {
      _editingSmtp = true;
      _smtpSaved = false;
      _smtpError = false;
    });
    try {
      if (!await _authorize() || !mounted || !_current) return;
      final saved = await showCupertinoModalPopup<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AccountSmtpEditor(
          account: _account,
          directory: widget.directory,
          current: widget.current,
          isCurrent: () => mounted && _current,
          actions: widget.actions,
        ),
      );
      if (saved == true && mounted && _current) {
        setState(() => _smtpSaved = true);
      }
    } catch (_) {
      if (mounted && _current) setState(() => _smtpError = true);
    } finally {
      if (mounted) setState(() => _editingSmtp = false);
    }
  }

  Future<void> _editIncoming() async {
    if (_working || _confirming || !_current) return;
    setState(() {
      _editingIncoming = true;
      _incomingSaved = false;
      _incomingError = false;
    });
    try {
      if (!await _authorize() || !mounted || !_current) return;
      final saved = await showCupertinoModalPopup<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AccountIncomingEditor(
          account: _account,
          directory: widget.directory,
          current: widget.current,
          isCurrent: () => mounted && _current,
          actions: widget.actions,
        ),
      );
      if (saved == true && mounted && _current) {
        setState(() => _incomingSaved = true);
      }
    } catch (_) {
      if (mounted && _current) setState(() => _incomingError = true);
    } finally {
      if (mounted) setState(() => _editingIncoming = false);
    }
  }

  Future<void> _editColor() async {
    if (_working || _confirming || !_current) return;
    final expectedColor = _color;
    setState(() => _editingColor = true);
    try {
      final color = await showCupertinoModalPopup<String>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AccountColorEditor(
          email: _account.email,
          initialColor: expectedColor,
          current: widget.current,
          isCurrent: () => mounted && _current,
          authorize: _authorize,
          save: (color) async {
            await widget.actions.updateAccountColor(
              profileDirectory: widget.directory,
              accountId: _account.id,
              expectedEmail: _account.email,
              expectedColor: expectedColor,
              color: color,
              isCurrent: () => mounted && _current,
            );
          },
        ),
      );
      if (color != null && mounted && _current) {
        setState(() {
          _color = color;
          _colorSaved = true;
        });
      }
    } finally {
      if (mounted) setState(() => _editingColor = false);
    }
  }

  Future<void> _deleteAccount() async {
    if (_working || _confirming || !_current) return;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    setState(() {
      _deletingAccount = true;
      _deleteError = false;
    });
    try {
      final confirmed = await _confirm(
        zh ? '从本机移除账户？' : 'Remove account from this device?',
        zh
            ? '${_account.email}\n\n此账户的本机邮件、附件、未发送草稿和待执行操作将被删除。服务器上的邮箱和邮件不会被删除。已有推送注册时，对应的推送监听将排队清理，并在授权会话中重试。${_dirty ? '\n\n未保存的名称和标签也将被丢弃。' : ''}'
            : '${_account.email}\n\nLocal mail, attachments, unsent drafts and queued operations for this account will be deleted. The server mailbox and its mail will remain. If push is already registered, its relay watch will be queued for removal and retried in an authorized session.${_dirty ? '\n\nUnsaved names and labels will also be discarded.' : ''}',
        zh ? '移除本机账户' : 'Remove local account',
        destructive: true,
      );
      if (!confirmed || !mounted || !_current) return;
      if (!await _authorize() || !mounted || !_current) return;
      await widget.actions.deleteAccount(
        profileDirectory: widget.directory,
        accountId: _account.id,
        expectedEmail: _account.email,
        isCurrent: () => mounted && _current,
      );
      if (mounted && _current) Navigator.pop(context, true);
    } catch (_) {
      if (mounted && _current) setState(() => _deleteError = true);
    } finally {
      if (mounted) setState(() => _deletingAccount = false);
    }
  }

  Future<void> _save() async {
    if (_working || _confirming || !_dirty || !_current) return;
    setState(() {
      _busy = true;
      _error = false;
    });
    try {
      if (!await _authorize()) return;
      final result = await widget.actions.updateAccountNames(
        profileDirectory: widget.directory,
        accountId: _account.id,
        displayName: _name.text,
        accountLabel: _label.text,
      );
      if (!mounted || !_current) return;
      if (result.id != _account.id || result.email != _account.email) {
        throw StateError('Account scope changed');
      }
      Navigator.pop(context, true);
    } catch (_) {
      if (mounted && _current) setState(() => _error = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    return ValueListenableBuilder<bool>(
      valueListenable: widget.current,
      builder: (context, valid, _) {
        final current = valid && widget.isCurrent();
        return PopScope(
          canPop: !_working && !_dirty,
          onPopInvokedWithResult: (popped, _) {
            if (!popped) _cancel();
          },
          child: Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: SafeArea(
              child: Center(
                heightFactor: 1,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: 600,
                    maxHeight:
                        (MediaQuery.sizeOf(context).height -
                            MediaQuery.viewInsetsOf(context).bottom) *
                        .85,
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
                              zh ? '账户名称与标签' : 'Account names',
                              style: CupertinoTheme.of(context)
                                  .textTheme
                                  .navTitleTextStyle,
                            ),
                          ),
                          const SizedBox(height: 16),
                          Text(
                            _account.email,
                            textDirection: TextDirection.ltr,
                          ),
                          const SizedBox(height: 20),
                          if (!current)
                            Text(
                              zh ? '原账户已不可用，请关闭后重新打开。' : 'The original account is unavailable. Close and reopen this page.',
                            ),
                          Text(zh ? '发件名称' : 'Sender name'),
                          const SizedBox(height: 8),
                          Semantics(
                            label: zh ? '发件名称' : 'Sender name',
                            child: CupertinoTextField(
                              key: const ValueKey('account-sender-name'),
                              controller: _name,
                              enabled: current && !_working,
                              padding: const EdgeInsets.all(12),
                              onChanged: (_) => setState(() {}),
                            ),
                          ),
                          const SizedBox(height: 20),
                          Text(zh ? '账户标签' : 'Account label'),
                          const SizedBox(height: 8),
                          Semantics(
                            label: zh ? '账户标签' : 'Account label',
                            child: CupertinoTextField(
                              key: const ValueKey('account-label'),
                              controller: _label,
                              enabled: current && !_working,
                              padding: const EdgeInsets.all(12),
                              onChanged: (_) => setState(() {}),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            zh ? '最多 120 个字符；留空可清除标签。' : 'Up to 120 characters. Leave empty to clear the label.',
                          ),
                          if (_error)
                            Padding(
                              padding: const EdgeInsets.only(top: 16),
                              child: Semantics(
                                liveRegion: true,
                                child: Text(
                                  zh
                                      ? '无法保存。名称不能含控制字符，标签不能超过 120 个字符。请检查后重试，或关闭后刷新账户。'
                                      : 'Could not save. Names cannot contain control characters and labels must be at most 120 characters. Check and retry, or close and refresh accounts.',
                                ),
                              ),
                            ),
                          const SizedBox(height: 20),
                          CupertinoButton(
                            key: const ValueKey('edit-account-color'),
                            foregroundColor: CupertinoColors.label.resolveFrom(
                              context,
                            ),
                            onPressed: current && !_working ? _editColor : null,
                            child: Text(zh ? '账户颜色' : 'Account color'),
                          ),
                          if (_colorSaved)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                zh ? '已保存账户颜色。' : 'Account color saved.',
                              ),
                            ),
                          const SizedBox(height: 20),
                          Text(
                            zh ? '检测收信连接使用已保存的设置，不会保存上方名称。' : 'Check incoming mail using saved settings. This does not save the names above.',
                          ),
                          CupertinoButton(
                            key: const ValueKey('test-account-connection'),
                            foregroundColor: CupertinoColors.label.resolveFrom(
                              context,
                            ),
                            onPressed: current && !_working
                                ? _testConnection
                                : null,
                            child: Text(
                              _checking
                                  ? (zh ? '正在检测…' : 'Checking…')
                                  : (zh
                                        ? '检测收信连接'
                                        : 'Check incoming connection'),
                            ),
                          ),
                          if (current && _connectionSucceeded != null)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                _connectionSucceeded!
                                    ? (zh
                                          ? '收信连接成功。'
                                          : 'Incoming connection successful.')
                                    : (zh
                                          ? '无法连接。请在现有客户端检查已保存的连接设置后重试。'
                                          : 'Could not connect. Check the saved settings in the existing client and retry.'),
                              ),
                            ),
                          const SizedBox(height: 20),
                          if (_account.provider == 'imap' ||
                              _account.provider == 'pop3') ...[
                            CupertinoButton(
                              key: const ValueKey('open-account-draft'),
                              foregroundColor: CupertinoColors.label
                                  .resolveFrom(context),
                              onPressed: current && !_working
                                  ? _testDraftConnection
                                  : null,
                              child: Text(
                                zh
                                    ? '检测草稿收信设置'
                                    : 'Check draft incoming settings',
                              ),
                            ),
                            CupertinoButton(
                              key: const ValueKey('open-account-draft-smtp'),
                              foregroundColor: CupertinoColors.label
                                  .resolveFrom(context),
                              onPressed: current && !_working
                                  ? () => _testDraftConnection(smtp: true)
                                  : null,
                              child: Text(
                                zh ? '检测草稿发信设置' : 'Check draft SMTP settings',
                              ),
                            ),
                            CupertinoButton(
                              key: const ValueKey('edit-account-password'),
                              foregroundColor: CupertinoColors.label
                                  .resolveFrom(context),
                              onPressed: current && !_working
                                  ? _editPassword
                                  : null,
                              child: Text(
                                zh ? '更换邮件密码' : 'Replace mail password',
                              ),
                            ),
                            if (current && _passwordSaved)
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  zh
                                      ? '已更换所选密码。'
                                      : 'Selected password replaced.',
                                ),
                              ),
                            CupertinoButton(
                              key: const ValueKey('edit-account-incoming'),
                              foregroundColor: CupertinoColors.label
                                  .resolveFrom(context),
                              onPressed: current && !_working
                                  ? _editIncoming
                                  : null,
                              child: Text(
                                zh
                                    ? '收信设置（IMAP/POP3）'
                                    : 'Incoming settings (IMAP/POP3)',
                              ),
                            ),
                            if (current && (_incomingSaved || _incomingError))
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  _incomingSaved
                                      ? (zh
                                            ? '已保存收信设置。'
                                            : 'Incoming settings saved.')
                                      : (zh
                                            ? '无法打开收信设置，请重试。'
                                            : 'Could not open incoming settings. Please retry.'),
                                ),
                              ),
                            CupertinoButton(
                              key: const ValueKey('edit-account-smtp'),
                              foregroundColor: CupertinoColors.label
                                  .resolveFrom(context),
                              onPressed: current && !_working
                                  ? _editSmtp
                                  : null,
                              child: Text(zh ? '发信设置（SMTP）' : 'SMTP settings'),
                            ),
                            if (current && (_smtpSaved || _smtpError))
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  _smtpSaved
                                      ? (zh
                                            ? '已保存发信设置。'
                                            : 'SMTP settings saved.')
                                      : (zh
                                            ? '无法打开发信设置，请重试。'
                                            : 'Could not open SMTP settings. Please retry.'),
                                ),
                              ),
                            const SizedBox(height: 20),
                          ],
                          if (_account.provider == 'imap') ...[
                            CupertinoButton(
                              key: const ValueKey('edit-sync-folders'),
                              foregroundColor: CupertinoColors.label
                                  .resolveFrom(context),
                              onPressed: current && !_working
                                  ? () => _editImapControls(folders: true)
                                  : null,
                              child: Text(zh ? '同步文件夹' : 'Sync folders'),
                            ),
                            CupertinoButton(
                              key: const ValueKey('edit-xoauth2'),
                              foregroundColor: CupertinoColors.label
                                  .resolveFrom(context),
                              onPressed: current && !_working
                                  ? () => _editImapControls(folders: false)
                                  : null,
                              child: const Text('IMAP XOAUTH2'),
                            ),
                            if (current &&
                                (_imapControlsSaved || _imapControlsError))
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  _imapControlsSaved
                                      ? (zh
                                            ? '已更新 IMAP 设置。'
                                            : 'IMAP settings updated.')
                                      : (zh
                                            ? '无法打开 IMAP 设置，请重试。'
                                            : 'Could not open IMAP settings. Please retry.'),
                                ),
                              ),
                            const SizedBox(height: 16),
                          ],
                          if (_account.provider == 'gmail' ||
                              _account.provider == 'outlook') ...[
                            CupertinoButton(
                              key: const ValueKey('verify-oauth-identity'),
                              foregroundColor: CupertinoColors.label
                                  .resolveFrom(context),
                              onPressed: current && !_working
                                  ? _verifyIdentity
                                  : null,
                              child: Text(zh ? '验证邮箱身份' : 'Verify mailbox'),
                            ),
                            if (current && (_identitySaved || _identityError))
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  _identitySaved
                                      ? (zh
                                            ? '已更新邮箱信息，未保存的名称和标签保持不变。'
                                            : 'Mailbox details updated. Unsaved names and labels are kept.')
                                      : (zh
                                            ? '无法打开邮箱验证，请重试。'
                                            : 'Could not open mailbox verification. Please retry.'),
                                ),
                              ),
                            const SizedBox(height: 16),
                          ],
                          CupertinoButton(
                            key: const ValueKey('edit-account-proxy'),
                            foregroundColor: CupertinoColors.label.resolveFrom(
                              context,
                            ),
                            onPressed: current && !_working ? _editProxy : null,
                            child: Text(
                              zh ? '账户代理设置' : 'Account proxy settings',
                            ),
                          ),
                          if (_proxyError)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                zh ? '无法打开代理设置，请重试。' : 'Could not open proxy settings. Please retry.',
                              ),
                            ),
                          const SizedBox(height: 20),
                          CupertinoButton.filled(
                            key: const ValueKey('save-account-names'),
                            foregroundColor: const Color(0xff1e1e1e),
                            onPressed: current && !_working && _dirty
                                ? _save
                                : null,
                            child: Text(
                              _busy
                                  ? (zh ? '正在保存…' : 'Saving…')
                                  : (zh ? '保存' : 'Save'),
                            ),
                          ),
                          CupertinoButton(
                            key: const ValueKey('cancel-account-names'),
                            foregroundColor: CupertinoColors.label.resolveFrom(
                              context,
                            ),
                            onPressed: _working ? null : _cancel,
                            child: Text(
                              current
                                  ? (zh ? '取消' : 'Cancel')
                                  : (zh ? '关闭' : 'Close'),
                            ),
                          ),
                          const SizedBox(height: 20),
                          CupertinoButton(
                            key: const ValueKey('delete-local-account'),
                            foregroundColor: CupertinoColors.destructiveRed
                                .resolveFrom(context),
                            onPressed: current && !_working
                                ? _deleteAccount
                                : null,
                            child: Text(
                              _deletingAccount
                                  ? (zh ? '正在移除…' : 'Removing…')
                                  : (zh ? '移除本机账户' : 'Remove local account'),
                            ),
                          ),
                          if (_deleteError)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                zh ? '无法移除账户。请关闭此页、刷新账户列表后重试。' : 'Could not remove the account. Close this page, refresh accounts and retry.',
                              ),
                            ),
                        ],
                      ),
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
