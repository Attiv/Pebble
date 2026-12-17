import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'pebble_secondary.dart';
import 'deep_settings_layout.dart';
import 'mail_actions.dart';
import 'pebble_form.dart';
import 'rust_api.dart';

class ManualAccountPage extends StatefulWidget {
  const ManualAccountPage({
    super.key,
    required this.profileDirectory,
    required this.current,
    required this.isCurrent,
    required this.actions,
    this.reconnectAccount,
  });

  final String profileDirectory;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final ProfileMailActions actions;
  final AccountSummary? reconnectAccount;

  @override
  State<ManualAccountPage> createState() => _ManualAccountPageState();
}

class _ManualAccountPageState extends State<ManualAccountPage> {
  final _identitySection=GlobalKey(),_incomingSection=GlobalKey(),_outgoingSection=GlobalKey();
  final _email = TextEditingController();
  final _displayName = TextEditingController();
  final _accountLabel = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _imapHost = TextEditingController();
  final _imapPort = TextEditingController();
  final _smtpHost = TextEditingController();
  final _smtpPort = TextEditingController();
  var _protocol = DraftIncomingProtocol.imap;
  var _imapSecurity = DraftConnectionSecurity.tls;
  var _smtpSecurity = DraftConnectionSecurity.tls;
  var _checkingIncoming = false;
  var _checkingSmtp = false;
  var _saving = false;
  var _confirming = false;
  var _invalid = false;
  var _saveFailed = false;
  bool? _incomingSucceeded;
  bool? _smtpSucceeded;

  bool get _current => widget.current.value && widget.isCurrent();
  bool get _working => _checkingIncoming || _checkingSmtp || _saving;
  bool get _dirty => [
    if (widget.reconnectAccount == null) ...[_email, _displayName, _accountLabel],
    _username,
    _password,
    _imapHost,
    _imapPort,
    _smtpHost,
    _smtpPort,
  ].any((field) => field.text.isNotEmpty);

  int get _defaultImapPort => switch ((_protocol, _imapSecurity)) {
    (DraftIncomingProtocol.imap, DraftConnectionSecurity.tls) => 993,
    (DraftIncomingProtocol.imap, DraftConnectionSecurity.startTls) => 143,
    (DraftIncomingProtocol.pop3, DraftConnectionSecurity.tls) => 995,
    (DraftIncomingProtocol.pop3, DraftConnectionSecurity.startTls) => 110,
  };

  int get _defaultSmtpPort => switch (_smtpSecurity) {
    DraftConnectionSecurity.tls => 465,
    DraftConnectionSecurity.startTls => 587,
  };

  @override
  void initState() {
    super.initState();
    final account = widget.reconnectAccount;
    if (account != null) {
      _email.text = account.email;
      _displayName.text = account.displayName;
      _accountLabel.text = account.accountLabel ?? '';
      _protocol = account.provider == 'pop3' ? DraftIncomingProtocol.pop3 : DraftIncomingProtocol.imap;
    }
    widget.current.addListener(_clearInvalidatedPassword);
  }

  void _clearInvalidatedPassword() {
    if (!_current) _password.clear();
  }

  @override
  void dispose() {
    widget.current.removeListener(_clearInvalidatedPassword);
    for (final field in [
      _email,
      _displayName,
      _accountLabel,
      _username,
      _password,
      _imapHost,
      _imapPort,
      _smtpHost,
      _smtpPort,
    ]) {
      field.clear();
      field.dispose();
    }
    super.dispose();
  }

  int? _port(TextEditingController controller, int fallback) {
    final value = controller.text.trim();
    final port = value.isEmpty && widget.reconnectAccount == null ? fallback : int.tryParse(value);
    return port != null && port >= 1 && port <= 65535 ? port : null;
  }

  String _login() => _username.text.trim().isEmpty
      ? _email.text.trim()
      : _username.text.trim();

  bool get _validAddress {
    final value = _email.text.trim();
    return value.isNotEmpty &&
        value.contains('@') &&
        !value.contains(RegExp(r'[\s\x00-\x1f\x7f]'));
  }

  bool get _validCredentials =>
      _validAddress &&
      _login().isNotEmpty &&
      _password.text.isNotEmpty &&
      !(_login() + _password.text).contains(RegExp(r'[\x00-\x1f\x7f]'));

  bool _validHost(String value) =>
      value.trim().isNotEmpty &&
      !value.trim().contains(RegExp(r'[\s@/\\?#\x00-\x1f\x7f]'));

  void _clearChecks() {
    _invalid = false;
    _saveFailed = false;
    _incomingSucceeded = null;
    _smtpSucceeded = null;
  }

  void _changed() {
    setState(_clearChecks);
  }

  Future<bool> _authorize() async {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    if (!widget.actions.authorized) {
      final allowed =
          await showCupertinoDialog<bool>(
            context: context,
            builder: (context) => CupertinoAlertDialog(
              title: Text(zh ? '允许更改当前资料库？' : 'Allow changes to this profile?'),
              content: Text(
                zh ? '请先关闭使用同一资料库的旧客户端。添加账户会加密保存邮箱凭据。' : 'Close the other client using this profile first. The account credentials will be stored encrypted.',
              ),
              actions: [
                CupertinoDialogAction(
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(zh ? '取消' : 'Cancel'),
                ),
                CupertinoDialogAction(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(zh ? '允许更改' : 'Allow changes'),
                ),
              ],
            ),
          ) ??
          false;
      if (!mounted || !_current || !allowed) return false;
      if (!await widget.actions.authorize(
        expectedDirectory: widget.profileDirectory,
      )) {
        return false;
      }
    }
    return mounted && _current;
  }

  Future<void> _checkIncoming() async {
    final host = _imapHost.text.trim();
    final port = _port(_imapPort, _defaultImapPort);
    if (!_validCredentials || !_validHost(host) || port == null) {
      setState(() => _invalid = true);
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _checkingIncoming = true;
      _invalid = false;
      _incomingSucceeded = null;
    });
    try {
      if (!await _authorize() || !_current) return;
      await widget.actions.testDraftIncomingConnection(
        profileDirectory: widget.profileDirectory,
        protocol: _protocol,
        request: DraftConnectionSettings(
          host: host,
          port: port,
          security: _imapSecurity,
          username: _login(),
          password: _password.text,
        ),
      );
      if (mounted && _current) setState(() => _incomingSucceeded = true);
    } catch (_) {
      if (mounted && _current) setState(() => _incomingSucceeded = false);
    } finally {
      if (mounted) setState(() => _checkingIncoming = false);
    }
  }

  Future<void> _checkSmtp() async {
    final host = _smtpHost.text.trim();
    final port = _port(_smtpPort, _defaultSmtpPort);
    if (!_validCredentials || !_validHost(host) || port == null) {
      setState(() => _invalid = true);
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _checkingSmtp = true;
      _invalid = false;
      _smtpSucceeded = null;
    });
    try {
      if (!await _authorize() || !_current) return;
      await widget.actions.testDraftSmtpConnection(
        profileDirectory: widget.profileDirectory,
        request: DraftConnectionSettings(
          host: host,
          port: port,
          security: _smtpSecurity,
          username: _login(),
          password: _password.text,
        ),
      );
      if (mounted && _current) setState(() => _smtpSucceeded = true);
    } catch (_) {
      if (mounted && _current) setState(() => _smtpSucceeded = false);
    } finally {
      if (mounted) setState(() => _checkingSmtp = false);
    }
  }

  Future<void> _save() async {
    final imapHost = _imapHost.text.trim();
    final smtpHost = _smtpHost.text.trim();
    final imapPort = _port(_imapPort, _defaultImapPort);
    final smtpPort = _port(_smtpPort, _defaultSmtpPort);
    if (!_validCredentials ||
        !_validHost(imapHost) ||
        !_validHost(smtpHost) ||
        imapPort == null ||
        smtpPort == null) {
      setState(() => _invalid = true);
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = true;
      _invalid = false;
      _saveFailed = false;
    });
    try {
      if (!await _authorize() || !_current) return;
      final account = await widget.actions.addManualAccount(
        profileDirectory: widget.profileDirectory,
        isCurrent: () => mounted && _current,
        request: ManualAccountRequest(
          expectedRestoredAccountId: widget.reconnectAccount?.id,
          protocol: _protocol,
          email: _email.text.trim(),
          displayName: _displayName.text.trim(),
          accountLabel: _accountLabel.text.trim().isEmpty
              ? null
              : _accountLabel.text.trim(),
          username: _login(),
          password: _password.text,
          imapHost: imapHost,
          imapPort: imapPort,
          imapSecurity: _imapSecurity,
          smtpHost: smtpHost,
          smtpPort: smtpPort,
          smtpSecurity: _smtpSecurity,
        ),
      );
      if (!mounted || !_current || account.email != _email.text.trim()) return;
      Navigator.pop(context, true);
    } catch (_) {
      if (mounted && _current) setState(() => _saveFailed = true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _cancel() async {
    if (_working || _confirming) return;
    _confirming = true;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    try {
      if (_dirty) {
        final discard =
            await showCupertinoDialog<bool>(
              context: context,
              builder: (context) => CupertinoAlertDialog(
                title: Text(zh ? '放弃账户设置？' : 'Discard account setup?'),
                content: Text(
                  zh
                      ? '尚未保存的账户信息将被丢弃。'
                      : 'The unsaved account details will be discarded.',
                ),
                actions: [
                  CupertinoDialogAction(
                    onPressed: () => Navigator.pop(context, false),
                    child: Text(zh ? '继续编辑' : 'Keep editing'),
                  ),
                  CupertinoDialogAction(
                    onPressed: () => Navigator.pop(context, true),
                    child: Text(zh ? '放弃设置' : 'Discard'),
                  ),
                ],
              ),
            ) ??
            false;
        if (!mounted || !discard) return;
      }
      if (mounted) Navigator.pop(context, false);
    } finally {
      _confirming = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = CupertinoColors.label.resolveFrom(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;

    Widget field(
      String key,
      String label,
      TextEditingController controller, {
      String? hint,
      TextInputType? keyboardType,
      bool secret = false,
    }) => Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [

          PebbleFormField(
  fieldKey: ValueKey('manual-account-$key'),
  controller: controller,
  label: label,
  placeholder: hint,
  secret: secret,
  enabled: _current && !_working &&
      !(widget.reconnectAccount != null && const {'email', 'display-name', 'account-label'}.contains(key)),
  keyboardType: keyboardType,
  onChanged: (_) => _changed(),
),
        ],
      ),
    );

    Widget securitySelector({
      required String title,
      required DraftConnectionSecurity value,
      required ValueChanged<DraftConnectionSecurity> onChanged,
    }) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title),
        const SizedBox(height: 8),
        CupertinoSlidingSegmentedControl<DraftConnectionSecurity>(
          groupValue: value,
          children: {
            DraftConnectionSecurity.tls: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: const Center(child: Text('TLS')),
              ),
            ),
            DraftConnectionSecurity.startTls: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: const Center(child: Text('STARTTLS')),
              ),
            ),
          },
          disabledChildren: _working
              ? DraftConnectionSecurity.values.toSet()
              : const {},
          onValueChanged: (next) {
            if (!_working && next != null) {
              setState(() {
                onChanged(next);
                _clearChecks();
              });
            }
          },
        ),
      ],
    );

    return ValueListenableBuilder<bool>(
      valueListenable: widget.current,
      builder: (context, _, _) => PopScope(
        canPop: !_working && !_dirty,
        onPopInvokedWithResult: (popped, _) {
          if (!popped) _cancel();
        },
        child: PebbleWorkspacePage(
      area: PebbleArea.accounts,
          navigationBar: CupertinoNavigationBar(
            middle: Text(widget.reconnectAccount != null ? (zh ? '重新连接邮箱' : 'Reconnect mailbox') : (zh ? '添加账户' : 'Add account')),
          ),
          child: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 620),
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + keyboard),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
              ToolTitle(widget.reconnectAccount!=null?(zh?'重新连接邮箱':'Reconnect mailbox'):(zh?'设置服务器':'Set up mail servers'), zh?'按顺序填写身份、收信与发信。你可以先检查连接，再保存。':'Enter your identity and two connections. Test before saving.',icon:CupertinoIcons.envelope),
                      Text(
                        widget.reconnectAccount != null
                            ? (zh ? '请输入邮箱提供商给出的收发服务器、端口和登录信息。将重新连接原账户，不会新建邮箱或发送邮件。' : 'Enter the incoming and outgoing servers, ports and sign-in details from your provider. This reconnects the same mailbox without sending mail.')
                            : zh ? '手动添加 IMAP 或 POP3 邮箱。连接检查不会保存设置或发送邮件。' : 'Add a manually configured IMAP or POP3 mailbox. Connection checks do not save settings or send mail.',
                      ),
                      const SizedBox(height: 20),
                      if (!_current)
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            zh ? '原资料库已不可用，请关闭后重新打开。' : 'The original profile is unavailable. Close and reopen this page.',
                          ),
                        )
                      else ...[
                        PebbleSectionLinks([(zh?'01  身份':'01  Identity',_identitySection),(zh?'02  收信':'02  Incoming',_incomingSection),(zh?'03  发信':'03  Outgoing',_outgoingSection)]),
                        PebbleSectionCard(key:_identitySection,title: zh ? '邮箱身份' : 'Mailbox identity', icon: CupertinoIcons.person_crop_rectangle, children: [
                        CupertinoSlidingSegmentedControl<DraftIncomingProtocol>(
                          groupValue: _protocol,
                          children: {
                            DraftIncomingProtocol.imap: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  minHeight: 44,
                                ),
                                child: const Center(child: Text('IMAP')),
                              ),
                            ),
                            DraftIncomingProtocol.pop3: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  minHeight: 44,
                                ),
                                child: const Center(child: Text('POP3')),
                              ),
                            ),
                          },
                          disabledChildren: _working || widget.reconnectAccount != null
                              ? DraftIncomingProtocol.values.toSet()
                              : const {},
                          onValueChanged: (value) {
                            if (!_working && widget.reconnectAccount == null && value != null) {
                              setState(() {
                                _protocol = value;
                                _clearChecks();
                              });
                            }
                          },
                        ),
                        field(
                          'email',
                          zh ? '邮箱地址' : 'Email address',
                          _email,
                          keyboardType: TextInputType.emailAddress,
                        ),
                        field(
                          'display-name',
                          zh ? '发件名称' : 'Sender name',
                          _displayName,
                        ),
                        field(
                          'account-label',
                          zh ? '本机账户标签（可选）' : 'Local account label (optional)',
                          _accountLabel,
                        ),
                        field(
                          'username',
                          zh
                              ? '登录名（留空则使用邮箱）'
                              : 'Login name (defaults to email)',
                          _username,
                          keyboardType: TextInputType.emailAddress,
                        ),
                        field(
                          'password',
                          zh ? '邮箱密码' : 'Mail password',
                          _password,
                          secret: true,
                        ),
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            zh ? '收信和 SMTP 使用同一登录名与密码。' : 'The same login and password are used for incoming and SMTP.',
                            style: TextStyle(
                              color: CupertinoColors.secondaryLabel.resolveFrom(
                                context,
                              ),
                            ),
                          ),
                        ),
                        ]),
                        PebbleSectionCard(key:_incomingSection,title: zh ? '收信连接' : 'Incoming connection', icon: CupertinoIcons.tray_arrow_down, children: [
                        securitySelector(
                          title: zh ? '加密方式' : 'Security',
                          value: _imapSecurity,
                          onChanged: (value) => _imapSecurity = value,
                        ),
                        field(
                          'imap-host',
                          zh ? '服务器主机' : 'Server hostname',
                          _imapHost,
                          hint: _protocol == DraftIncomingProtocol.imap
                              ? 'imap.example.com'
                              : 'pop.example.com',
                          keyboardType: TextInputType.url,
                        ),
                        field(
                          'imap-port',
                          zh ? '服务器端口' : 'Server port',
                          _imapPort,
                          hint: '$_defaultImapPort',
                          keyboardType: TextInputType.number,
                        ),
                        CupertinoButton(
                          key: const ValueKey('check-manual-incoming'),
                          foregroundColor: ink,
                          onPressed: _working ? null : _checkIncoming,
                          child: Text(
                            _checkingIncoming
                                ? (zh ? '正在检测…' : 'Checking…')
                                : (zh ? '检测收信连接' : 'Check incoming connection'),
                          ),
                        ),
                        if (_incomingSucceeded != null)
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              _incomingSucceeded!
                                  ? (zh
                                        ? '收信连接成功。'
                                        : 'Incoming connection successful.')
                                  : (zh
                                        ? '无法验证收信连接，请检查设置后重试。'
                                        : 'Could not verify incoming connection. Check the settings and retry.'),
                            ),
                          ),
                        ]),
                        PebbleSectionCard(key:_outgoingSection,title: zh ? '发信连接' : 'Outgoing connection', icon: CupertinoIcons.paperplane, children: [
                        securitySelector(
                          title: zh ? '加密方式' : 'Security',
                          value: _smtpSecurity,
                          onChanged: (value) => _smtpSecurity = value,
                        ),
                        field(
                          'smtp-host',
                          zh ? 'SMTP 服务器主机' : 'SMTP hostname',
                          _smtpHost,
                          hint: 'smtp.example.com',
                          keyboardType: TextInputType.url,
                        ),
                        field(
                          'smtp-port',
                          zh ? 'SMTP 服务器端口' : 'SMTP port',
                          _smtpPort,
                          hint: '$_defaultSmtpPort',
                          keyboardType: TextInputType.number,
                        ),
                        CupertinoButton(
                          key: const ValueKey('check-manual-smtp'),
                          foregroundColor: ink,
                          onPressed: _working ? null : _checkSmtp,
                          child: Text(
                            _checkingSmtp
                                ? (zh ? '正在检测…' : 'Checking…')
                                : (zh ? '检测发信连接' : 'Check SMTP connection'),
                          ),
                        ),
                        if (_smtpSucceeded != null)
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              _smtpSucceeded!
                                  ? (zh
                                        ? '发信连接成功。'
                                        : 'SMTP connection successful.')
                                  : (zh
                                        ? '无法验证 SMTP 连接，请检查设置后重试。'
                                        : 'Could not verify SMTP. Check the settings and retry.'),
                            ),
                          ),
                        ]),
                        const SizedBox(height: 12),
                        Text(
                          zh
                              ? '仅使用 TLS 或 STARTTLS。凭据会在 Rust 中加密保存；不会允许明文连接或跳过证书验证。添加账户不会立即同步；若已开启前台自动同步，将按当前会话安排同步。'
                              : 'TLS or STARTTLS only. Rust encrypts the credentials; plaintext connections and certificate bypass are disabled. Adding the account does not trigger an immediate sync; an existing foreground schedule may sync it later.',
                        ),
                        if (_invalid || _saveFailed)
                          Padding(
                            padding: const EdgeInsets.only(top: 16),
                            child: Semantics(
                              liveRegion: true,
                              child: Text(
                                _invalid
                                    ? (zh
                                          ? '请检查邮箱、服务器主机、端口、登录名和密码。'
                                          : 'Check the email, server hosts, ports, login name, and password.')
                                    : (zh
                                          ? '无法添加账户。请检查设置及资料库权限后重试；已保留输入。'
                                          : 'Could not add the account. Check the settings and profile access, then retry. Your input is retained.'),
                              ),
                            ),
                          ),
                        const SizedBox(height: 20),
                        pebblePrimaryButton(
                          context,
                          key: const ValueKey('save-manual-account'),
                          onPressed: !_current || _working ? null : _save,
                          child: Text(
                            _saving
                                ? (zh ? '正在添加…' : 'Adding…')
                                : widget.reconnectAccount != null ? (zh ? '保存并重新连接' : 'Save and reconnect') : (zh ? '添加账户' : 'Add account'),
                          ),
                        ),
                        CupertinoButton(
                          key: const ValueKey('cancel-manual-account'),
                          foregroundColor: ink,
                          onPressed: _working ? null : _cancel,
                          child: Text(zh ? '取消' : 'Cancel'),
                        ),
                      ],
                      if (!_current)
                        CupertinoButton(
                          key: const ValueKey('close-invalid-manual-account'),
                          foregroundColor: ink,
                          onPressed: _working ? null : _cancel,
                          child: Text(zh ? '关闭' : 'Close'),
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
  }
}
