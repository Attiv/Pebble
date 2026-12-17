import 'dart:io' show Platform;
import 'ios_gmail_receive.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'pebble_secondary.dart';
import 'pebble_touch.dart';
import 'deep_settings_layout.dart';
import 'pebble_tokens.dart';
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
import 'src/core/mobile_google_oauth.dart';
import 'profile_accounts.dart';
import 'pebble_form.dart';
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
    return PebbleWorkspacePage(
      area: PebbleArea.accounts,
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
              ToolTitle(zh?'我的邮箱':'My mailboxes', zh?'在这里更改发件名称，或为已恢复的邮箱重新登录。':'Manage sender names or sign back into a restored mailbox.',icon:CupertinoIcons.tray_2),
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
                    PebbleSectionCard(title: zh ? '此设备 · ${snapshot.data!.length}' : 'On this device · ${snapshot.data!.length}', icon: CupertinoIcons.tray, children: [
                    if (snapshot.data!.isEmpty)
                      Text(
                        zh
                            ? '没有已保存的账户。可登录 Google / Microsoft 或添加 IMAP / POP3 邮箱。'
                            : 'No saved accounts. Sign in to Google / Microsoft or add an IMAP / POP3 mailbox.',
                      )
                    else
                      for (final account in snapshot.data!)
                        PebbleActionLine(
                          buttonKey:ValueKey('account-names-${account.id}'),
                          title:account.accountLabel ?? (account.displayName.isEmpty ? account.email : account.displayName),
                          subtitle:account.email,
                          note:account.needsReconnectAfterRestore?(zh?'待重新连接':'Reconnect required'):account.needsFirstSyncAfterRestore?(zh?'待首次同步':'Ready to sync'):null,
                          leading:Icon(CupertinoIcons.circle_fill,
                            color:savedAccountColor(account.color) ?? PebbleColors.textSecondary.resolveFrom(context),size:12),
                          onPressed:()=>_edit(account)),
                  Text(
                    zh ? '发件名称会显示在你发送的邮件中；账户标签只在本机帮助区分邮箱。' : 'The sender name appears on outgoing mail. The account label helps identify a mailbox on this device.',
                    style:TextStyle(fontSize:13,height:1.45,color:PebbleColors.textSecondary.resolveFrom(context)),
                  ),

                    ]),
                    PebbleSectionCard(title: zh ? '连接邮箱' : 'Connect a mailbox', icon: CupertinoIcons.add_circled, children: [
                    for (final provider in OAuthProvider.values)
                      PebbleActionLine(buttonKey:ValueKey('add-oauth-${provider.name}'),
                        leading:Icon(CupertinoIcons.globe,size:19),title:provider==OAuthProvider.gmail?(zh?'添加 Google 邮箱':'Add Google mailbox'):(zh?'添加 Microsoft 邮箱':'Add Microsoft mailbox'),
                        onPressed:_directory!=null && _selection==null ? ()=>_addManualAccount(provider):null),
                    PebbleActionLine(buttonKey:const ValueKey('add-manual-account'),
                      leading:const Icon(CupertinoIcons.envelope,size:19),title:zh?'添加 IMAP / POP3 账户':'Add IMAP / POP3 account',
                      onPressed:_directory!=null && _selection==null ? ()=>_addManualAccount():null),
                    const SizedBox(height: 8),
                    Text(
                      zh ? 'Google / Microsoft 登录使用系统浏览器；手动账户使用已有的安全连接设置。' : 'Google / Microsoft sign-in uses the system browser. Manual accounts use the existing secure connection settings.',
                      style: TextStyle(
                        color: CupertinoColors.secondaryLabel.resolveFrom(
                          context,
                        ),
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
  final _connections = GlobalKey();
  final _advanced = GlobalKey();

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
  SignInIssue? _connectionIssue;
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

  Future<void> _reauthorizeGoogle() async {
    if (_working || _confirming || !_current) return;
    final saved = await Navigator.of(context).push<bool>(CupertinoPageRoute(builder: (_) => OAuthAccountPage(
      profileDirectory: widget.directory, current: widget.current, isCurrent: () => mounted && _current,
      actions: widget.actions, provider: OAuthProvider.gmail, reconnect: _account)));
    if (saved == true && mounted && _current) Navigator.pop(context, true);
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
      _connectionIssue = null;
      _connectionSucceeded = null;
    });
    try {
      if (!await _authorize()) return;
      await widget.actions.testAccountConnection(
        profileDirectory: widget.directory,
        accountId: _account.id,
      );
      if (mounted && _current) setState(() => _connectionSucceeded = true);
    } on SignInIssue catch (issue) {
      if (mounted && _current) setState(() { _connectionSucceeded = false; _connectionIssue = issue; });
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
                heightFactor: PebbleTouch.enabled ? 1 : null,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: 600,
                    maxHeight:
                        (MediaQuery.sizeOf(context).height -
                            MediaQuery.viewInsetsOf(context).bottom) *
                        .85,
                  ),
                  child: PebbleEditorSurface(settings: true,
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          PebbleEditorHeading(
  zh ? '账户名称与标签' : 'Account names', icon: CupertinoIcons.person_crop_rectangle),
                          Text(_account.email, textDirection: TextDirection.ltr),
                          PebbleSectionLinks([
                            (zh ? '连接与登录' : 'Connection and sign-in', _connections),
                            (zh ? '高级设置' : 'Advanced', _advanced),
                          ]),
                          if (Platform.isIOS && _account.provider == 'gmail' && !_account.needsReconnectAfterRestore)
                            _ForegroundGmailControl(directory:widget.directory,id:_account.id,active:current,zh:zh),
                          PebbleSectionCaption(zh?'显示身份':'Display identity'),
                          if (!current)
                            Text(
                              zh ? '原账户已不可用，请关闭后重新打开。' : 'The original account is unavailable. Close and reopen this page.',
                            ),

                          PebbleFormField(
  fieldKey: const ValueKey('account-sender-name'),
  controller: _name,
  label: zh ? '发件名称' : 'Sender name',
  enabled: current && !_working,
  onChanged: (_) => setState(() {}),
),
                          const SizedBox(height: 20),
                          PebbleFormField(
  fieldKey: const ValueKey('account-label'),
  controller: _label,
  label: zh ? '账户标签' : 'Account label',
  enabled: current && !_working,
  onChanged: (_) => setState(() {}),
),
                          const SizedBox(height: 8),
                          PebbleFormNote(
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
                          pebblePrimaryButton(
                            context,
                            key: const ValueKey('save-account-names'),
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
                          PebbleActionLine(buttonKey:const ValueKey('edit-account-color'),title:zh ? '账户颜色' : 'Account color',leading:Icon(CupertinoIcons.paintbrush,size:18),onPressed:current && !_working ? _editColor : null),
                          if (_colorSaved)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                zh ? '已保存账户颜色。' : 'Account color saved.',
                              ),
                            ),
                          const SizedBox(height: 20),
                          PebbleFormNote(
                            zh ? '检测收信连接使用已保存的设置，不会保存上方名称。' : 'Check incoming mail using saved settings. This does not save the names above.',
                          ),
                          PebbleSectionCaption(zh?'连接与登录':'Connection and sign-in', key: _connections),
                          if (_account.provider == 'gmail')
                            PebbleActionLine(buttonKey: const ValueKey('reconnect-original-google'),title: zh ? '重新授权此 Google 邮箱' : 'Reconnect this Google mailbox', leading: const Icon(CupertinoIcons.person_crop_circle_badge_checkmark, size: 18), onPressed: current && !_working && !_dirty ? _reauthorizeGoogle : null),
                          CupertinoButton(
                            key: const ValueKey('test-account-connection'),
                              alignment:AlignmentDirectional.centerStart, minimumSize:const Size(44,48),
                              padding:const EdgeInsets.symmetric(horizontal:4,vertical:9),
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
                                    : switch (_connectionIssue) {
                                        SignInIssue.configuration => zh ? '此版本的 Google 登录配置不可用，请更新 Pebble。' : 'Google sign-in is not configured for this build. Update Pebble.',
                                        SignInIssue.network => zh ? '暂时无法连接 Google，请检查网络后重试。' : 'Could not reach Google. Check your network and retry.',
                                        SignInIssue.denied => zh ? 'Google 拒绝了此次访问。请检查所选账号的授权或组织政策。' : 'Google declined access. Check the account permissions or organization policy.',
                                        SignInIssue.needsReauth => zh ? '本机没有可用的 Google 授权。请点「重新授权此 Google 邮箱」，不用删除账户。' : 'There is no usable Google authorization on this device. Reconnect this Google mailbox; do not delete it.',
                                        _ => zh ? '无法连接。请在现有客户端检查已保存的连接设置后重试。' : 'Could not connect. Check the saved settings in the existing client and retry.',
                                      },
                              ),
                            ),
                          const SizedBox(height: 20),
                          if (_account.provider == 'imap' ||
                              _account.provider == 'pop3') ...[
                            PebbleActionLine(buttonKey:const ValueKey('open-account-draft'),title:zh
                                    ? '检测草稿收信设置'
                                    : 'Check draft incoming settings',leading:Icon(CupertinoIcons.slider_horizontal_3,size:18),onPressed:current && !_working
                                  ? _testDraftConnection
                                  : null),
                            PebbleActionLine(buttonKey:const ValueKey('open-account-draft-smtp'),title:zh ? '检测草稿发信设置' : 'Check draft SMTP settings',leading:Icon(CupertinoIcons.paperplane,size:18),onPressed:current && !_working
                                  ? () => _testDraftConnection(smtp: true)
                                  : null),
                            PebbleActionLine(buttonKey:const ValueKey('edit-account-password'),title:zh ? '更换邮件密码' : 'Replace mail password',leading:Icon(CupertinoIcons.lock,size:18),onPressed:current && !_working
                                  ? _editPassword
                                  : null),
                            if (current && _passwordSaved)
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  zh
                                      ? '已更换所选密码。'
                                      : 'Selected password replaced.',
                                ),
                              ),
                            PebbleActionLine(buttonKey:const ValueKey('edit-account-incoming'),title:zh
                                    ? '收信设置（IMAP/POP3）'
                                    : 'Incoming settings (IMAP/POP3)',leading:Icon(CupertinoIcons.tray,size:18),onPressed:current && !_working
                                  ? _editIncoming
                                  : null),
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
                            PebbleActionLine(buttonKey:const ValueKey('edit-account-smtp'),title:zh ? '发信设置（SMTP）' : 'SMTP settings',leading:Icon(CupertinoIcons.paperplane,size:18),onPressed:current && !_working
                                  ? _editSmtp
                                  : null),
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
                            PebbleActionLine(buttonKey:const ValueKey('edit-sync-folders'),title:zh ? '同步文件夹' : 'Sync folders',leading:Icon(CupertinoIcons.folder,size:18),onPressed:current && !_working
                                  ? () => _editImapControls(folders: true)
                                  : null),
                            PebbleActionLine(buttonKey:const ValueKey('edit-xoauth2'),title:'IMAP XOAUTH2',leading:Icon(CupertinoIcons.lock_shield,size:18),onPressed:current && !_working
                                  ? () => _editImapControls(folders: false)
                                  : null),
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
                            PebbleActionLine(buttonKey:const ValueKey('verify-oauth-identity'),title:zh?'验证邮箱身份':'Verify mailbox',leading:Icon(CupertinoIcons.person_crop_circle,size:18),onPressed:current && !_working
                                  ? _verifyIdentity
                                  : null),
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
                          PebbleSectionCaption(zh?'高级设置':'Advanced', key: _advanced),
                          PebbleActionLine(buttonKey:const ValueKey('edit-account-proxy'),title:zh ? '账户代理设置' : 'Account proxy settings',leading:Icon(CupertinoIcons.globe,size:18),onPressed:current && !_working ? _editProxy : null),
                          if (_proxyError)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                zh ? '无法打开代理设置，请重试。' : 'Could not open proxy settings. Please retry.',
                              ),
                            ),
                          const SizedBox(height: 20),
                          PebbleSectionCaption(zh?'移除此账户':'Remove this account'),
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

class _ForegroundGmailControl extends StatefulWidget {
  const _ForegroundGmailControl({required this.directory,required this.id,required this.active,required this.zh});
  final String directory,id; final bool active,zh;
  @override State<_ForegroundGmailControl> createState()=>_ForegroundGmailControlState();
}
class _ForegroundGmailControlState extends State<_ForegroundGmailControl> {
  bool? enabled; bool saving=false,failed=false;
  @override void initState(){ super.initState(); _load(); }
  Future<void> _load() async {
    try { final value=await iosGmailReceive.enabled(widget.directory,widget.id);
      if(mounted) setState(()=>enabled=value);
    } catch (_) { if(mounted) setState(()=>failed=true); }
  }
  Future<void> _choose(bool value) async {
    setState(() {saving=true;failed=false;});
    try { await iosGmailReceive.choose(widget.directory,widget.id,value?'always':'off');
      if(mounted) setState(()=>enabled=value);
    } catch (_) { if(mounted) setState(()=>failed=true); }
    finally { if(mounted) setState(()=>saving=false); }
  }
  @override Widget build(BuildContext context) {
    final zh=widget.zh;
    return CupertinoListTile(
      title:Text(zh?'打开时自动收取':'Receive when Pebble opens'),
      subtitle:Text(failed?(zh?'无法读取收件偏好':'Receive preference unavailable'):(zh?'仅收取此 Gmail，不授权编辑或发送':'This Gmail only. Does not grant editing or sending.')),
      trailing:CupertinoSwitch(value:enabled??false,onChanged:enabled!=null&&widget.active&&!saving?_choose:null));
  }
}
