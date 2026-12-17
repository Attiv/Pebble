import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'pebble_secondary.dart';
import 'pebble_touch.dart';
import 'mail_actions.dart';
import 'manual_account_page.dart';
import 'src/core/account_settings.dart' show RestoredSmtpLoginMissing, SmtpOAuthManaged;
import 'pebble_form.dart';
import 'rust_api.dart';

class AccountSmtpEditor extends StatefulWidget {
  const AccountSmtpEditor({
    super.key,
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
  State<AccountSmtpEditor> createState() => _AccountSmtpEditorState();
}

class _AccountSmtpEditorState extends State<AccountSmtpEditor> {
  late final _identity = (
    widget.account.id,
    widget.account.email,
    widget.directory,
    widget.actions,
    widget.current,
  );
  bool get _current =>
      _identity ==
          (
            widget.account.id,
            widget.account.email,
            widget.directory,
            widget.actions,
            widget.current,
          ) &&
      widget.current.value &&
      widget.isCurrent() &&
      widget.actions.authorized;
  final _host = TextEditingController();
  final _port = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _repeat = TextEditingController();
  AccountSmtpSettings? _initial;
  var _security = DraftConnectionSecurity.tls;
  var _loading = false;
  var _loadError = false;
  RestoredSmtpLoginMissing? _missingLogin;
  var _oauthManaged = false;
  var _reconnecting = false;
  var _saving = false;
  var _checking = false;
  var _saveError = false;
  var _invalid = false;
  var _confirming = false;
  bool? _checked;
  bool get _working => _loading || _saving || _checking || _confirming || _reconnecting;
  bool get _dirty =>
      _initial != null &&
      (_host.text != _initial!.host ||
          _port.text != (_initial!.port == 0 ? '' : _initial!.port.toString()) ||
          _username.text != _initial!.username ||
          _security != _initial!.security ||
          _password.text.isNotEmpty ||
          _repeat.text.isNotEmpty);

  @override
  void initState() {
    super.initState();
    widget.current.addListener(_invalidate);
    widget.actions.addListener(_invalidate);
    _load();
  }

  @override
  void didUpdateWidget(AccountSmtpEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    oldWidget.current.removeListener(_invalidate);
    oldWidget.actions.removeListener(_invalidate);
    widget.current.addListener(_invalidate);
    widget.actions.addListener(_invalidate);
    _invalidate();
  }

  void _invalidate() {
    if (_current) return;
    _initial = null;
    for (final field in [_host, _port, _username, _password, _repeat]) {
      field.clear();
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.current.removeListener(_invalidate);
    widget.actions.removeListener(_invalidate);
    for (final field in [_host, _port, _username, _password, _repeat]) {
      field.clear();
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    if (_working || !_current) return;
    setState(() {
      _loading = true;
      _loadError = false;
      _missingLogin = null;
      _oauthManaged = false;
    });
    try {
      final settings = await widget.actions.getManualSmtpSettings(
        profileDirectory: widget.directory,
        accountId: widget.account.id,
        isCurrent: () => mounted && _current,
      );
      if (!mounted || !_current) return;
      if (settings.accountId != widget.account.id) {
        throw StateError('Account scope changed');
      }
      _initial = settings;
      _host.text = settings.host;
      _port.text = settings.port == 0 ? '' : settings.port.toString();
      _username.text = settings.username;
      _security = settings.security;
    } on RestoredSmtpLoginMissing catch (issue) {
      if (mounted && _current) setState(() => _missingLogin = issue);
    } on SmtpOAuthManaged {
      if (mounted && _current) setState(() => _oauthManaged = true);
    } catch (_) {
      if (mounted && _current) setState(() => _loadError = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _reconnect() async {
    if (!_current || _working || _missingLogin?.canReconnect != true) return;
    setState(() => _reconnecting = true);
    bool? saved;
    try {
      saved = await Navigator.of(context).push<bool>(CupertinoPageRoute(
        builder: (_) => ManualAccountPage(
          profileDirectory: widget.directory, actions: widget.actions,
          current: widget.current, isCurrent: () => mounted && _current,
          reconnectAccount: widget.account,
        ),
      ));
    } finally {
      if (mounted) setState(() => _reconnecting = false);
    }
    if (saved == true && mounted && _current) await _load();
  }

  void _resetFeedback() {
    _invalid = false;
    _saveError = false;
    _checked = null;
  }

  DraftConnectionSettings? _request() {
    final host = _host.text.trim();
    final port = int.tryParse(_port.text.trim());
    final control = RegExp(r'[\x00-\x1f\x7f-\x9f]');
    if (host.isEmpty ||
        RegExp(r'[\s/@\\?#]').hasMatch(host) ||
        control.hasMatch(_host.text) ||
        port == null ||
        port < 1 ||
        port > 65535 ||
        _username.text.trim().isEmpty ||
        control.hasMatch(_username.text) ||
        _password.text.isEmpty ||
        control.hasMatch(_password.text) ||
        _password.text != _repeat.text) {
      setState(() {
        _resetFeedback();
        _invalid = true;
      });
      return null;
    }
    return DraftConnectionSettings(
      host: host,
      port: port,
      security: _security,
      username: _username.text,
      password: _password.text,
    );
  }

  Future<void> _submit({required bool check}) async {
    if (_working || !_current || _initial == null || (!check && !_dirty)) {
      return;
    }
    final request = _request();
    if (request == null) return;
    final expected = _initial!;
    FocusScope.of(context).unfocus();
    setState(() {
      _resetFeedback();
      _saving = !check;
      _checking = check;
    });
    try {
      if (check) {
        await widget.actions.testManualSmtpSettings(
          profileDirectory: widget.directory,
          accountId: widget.account.id,
          expected: expected,
          request: request,
          isCurrent: () => mounted && _current,
        );
        if (mounted && _current) setState(() => _checked = true);
      } else {
        await widget.actions.updateManualSmtpSettings(
          profileDirectory: widget.directory,
          accountId: widget.account.id,
          expected: expected,
          request: request,
          isCurrent: () => mounted && _current,
        );
        if (mounted && _current) Navigator.pop(context, true);
      }
    } catch (_) {
      if (mounted && _current) {
        setState(() {
          if (check) {
            _checked = false;
          } else {
            _saveError = true;
          }
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
          _checking = false;
        });
      }
    }
  }

  Future<void> _cancel() async {
    if (_saving || _checking || _confirming) return;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    setState(() => _confirming = true);
    try {
      if (_current && _dirty) {
        final discard = await showCupertinoDialog<bool>(
          context: context,
          builder: (context) => CupertinoAlertDialog(
            title: Text(zh ? '放弃发信设置更改？' : 'Discard SMTP changes?'),
            content: Text(
              zh ? '未保存的设置和输入的密码将被丢弃。' : 'Unsaved settings and the entered password will be discarded.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context, false),
                child: Text(zh ? '继续编辑' : 'Keep editing'),
              ),
              CupertinoDialogAction(
                isDestructiveAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(zh ? '放弃更改' : 'Discard'),
              ),
            ],
          ),
        );
        if (discard != true) return;
      }
      if (mounted) Navigator.pop(context, false);
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Widget _field(
    String id,
    String label,
    TextEditingController controller, {
    bool password = false,
    TextInputType? keyboard,
  }) => Padding(
    padding: const EdgeInsets.only(top: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [

        PebbleFormField(
  fieldKey: ValueKey(id),
  controller: controller,
  label: label,
  secret: password,
  enabled: _current && !_working,
  keyboardType: keyboard,
  textDirection: TextDirection.ltr,
  onChanged: (_) => setState(_resetFeedback),
),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = CupertinoColors.label.resolveFrom(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return ValueListenableBuilder<bool>(
      valueListenable: widget.current,
      builder: (context, _, _) => PopScope(
        canPop:
            !_saving && !_checking && !_confirming && (!_current || !_dirty),
        onPopInvokedWithResult: (popped, _) {
          if (!popped) _cancel();
        },
        child: Padding(
          padding: EdgeInsets.only(bottom: keyboard),
          child: SafeArea(
            child: Center(
              heightFactor: PebbleTouch.enabled ? 1 : null,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 600,
                  maxHeight:
                      (MediaQuery.sizeOf(context).height - keyboard) * .85,
                ),
                child: PebbleEditorSurface(settings: true,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        PebbleEditorHeading(
  zh ? '发信设置（SMTP）' : 'SMTP settings', section:zh?'发信连接':'Outgoing connection', icon: CupertinoIcons.paperplane),
                        const SizedBox(height: 16),
                        Text(
                          widget.account.email,
                          textDirection: TextDirection.ltr,
                        ),
                        const SizedBox(height: 16),
                        if (!_current)
                          Text(
                            zh ? '账户编辑已结束，请关闭后重新打开。' : 'Account editing has ended. Close and reopen this page.',
                          )
                        else if (_loading)
                          Text(zh ? '正在读取发信设置…' : 'Loading SMTP settings…')
                        else if (_missingLogin != null) ...[
                          PebbleStateNote(title:zh?'需要重新连接':'Reconnect required',message:zh ? '这份备份只恢复了此邮箱的账户信息，没有可用的登录配置。此时还没有连接 SMTP 服务器，也不是 TLS 检查失败。'
                              : 'This backup restored the mailbox details without a usable sign-in. No SMTP connection or TLS check has been attempted.'),
                          if (_missingLogin!.canReconnect)
                            pebblePrimaryButton(
                              context,
                              key: const ValueKey('reconnect-restored-smtp'),
                              onPressed: _working ? null : _reconnect,
                              child: Text(zh ? '重新连接此邮箱' : 'Reconnect this mailbox'),
                            )
                          else
                            Text(zh ? '此账户已有本机记录或存在多个匹配账户。请使用原设备导出的含凭据备份；不要删除现有邮箱。'
                                : 'Local data or more than one matching account prevents automatic linking. Use a credential-inclusive backup from the original device; do not delete the mailbox.'),
                        ] else if (_oauthManaged)
                          Text(zh ? '此邮箱使用 OAuth 登录，不支持在密码式 SMTP 页面修改。请使用账户的 OAuth 设置。'
                              : 'This mailbox uses OAuth. Manage it in the account’s OAuth settings instead of changing a saved SMTP password.')
                        else if (_loadError) ...[
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              zh ? '现有 SMTP 配置无法安全读取或不受支持。未连接服务器，也未更改设置。' : 'The existing SMTP configuration could not be read securely or is unsupported. No server connection or change was made.',
                            ),
                          ),
                          CupertinoButton(
                            key: const ValueKey('retry-account-smtp'),
                            foregroundColor: ink,
                            onPressed: _working ? null : _load,
                            child: Text(zh ? '重试' : 'Retry'),
                          ),
                        ] else if (_initial != null) ...[
                          if (_initial!.port == 0)
                            Text(zh ? '收信账户已有配置，但未保存 SMTP 设置。请按邮箱提供商给出的资料填写以下字段；收信设置不会更改。'
                                : 'Incoming settings exist, but SMTP has not been configured. Enter your provider’s outgoing settings below. Incoming settings will stay unchanged.'),
                          Text(
                            zh ? '更改用于之后的发信连接。每次保存都需要重新输入 SMTP 密码。' : 'Changes apply to future outgoing connections. Re-enter the SMTP password each time you save.',
                          ),
                          PebbleSectionCaption(zh?'服务器与安全':'Server and security'),
                          _field(
                            'account-smtp-host',
                            zh ? '发信服务器' : 'SMTP server',
                            _host,
                            keyboard: TextInputType.url,
                          ),
                          _field(
                            'account-smtp-port',
                            zh ? '端口' : 'Port',
                            _port,
                            keyboard: TextInputType.number,
                          ),
                          const SizedBox(height: 16),
                          Text(zh ? '连接安全' : 'Connection security'),
                          for (final security in DraftConnectionSecurity.values)
                            Semantics(
                              checked: _security == security,
                              inMutuallyExclusiveGroup: true,
                              child: CupertinoButton(
                                key: ValueKey(
                                  'account-smtp-security-${security.name}',
                                ),
                                foregroundColor: ink,
                                alignment: AlignmentDirectional.centerStart,
                                onPressed: _working
                                    ? null
                                    : () => setState(() {
                                        _security = security;
                                        _resetFeedback();
                                      }),
                                child: Row(
                                  children: [
                                    ExcludeSemantics(
                                      child: Icon(
                                        _security == security
                                            ? CupertinoIcons
                                                  .checkmark_circle_fill
                                            : CupertinoIcons.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Text(
                                        security == DraftConnectionSecurity.tls
                                            ? 'TLS'
                                            : 'STARTTLS',
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          PebbleSectionCaption(zh?'账户登录':'Account sign-in'),
                          _field(
                            'account-smtp-username',
                            zh ? 'SMTP 登录名' : 'SMTP username',
                            _username,
                          ),
                          _field(
                            'account-smtp-password',
                            zh ? 'SMTP 密码' : 'SMTP password',
                            _password,
                            password: true,
                          ),
                          _field(
                            'account-smtp-repeat',
                            zh ? '再次输入 SMTP 密码' : 'Confirm SMTP password',
                            _repeat,
                            password: true,
                          ),
                          const SizedBox(height: 16),
                          Text(
                            zh ? '检测使用此账户的代理策略，只验证连接和登录，不发送邮件，也不保存设置。' : 'Check uses this account’s proxy policy and verifies the connection and login without sending mail or saving settings.',
                          ),
                          if (_invalid || _saveError || _checked != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 16),
                              child: Semantics(
                                liveRegion: true,
                                child: Text(
                                  _invalid
                                      ? (zh
                                            ? '请输入有效的服务器、1–65535 的端口、登录名和两次相同的密码。'
                                            : 'Enter a valid server, port from 1 to 65535, username and matching passwords.')
                                      : _saveError
                                      ? (zh
                                            ? '无法保存。输入已保留；请重试，或关闭后重新读取最新设置。'
                                            : 'Could not save. Your input is retained; retry or close and reopen to load current settings.')
                                      : _checked == true
                                      ? (zh
                                            ? 'SMTP 连接成功，设置尚未保存。'
                                            : 'SMTP connection successful. Settings have not been saved.')
                                      : (zh
                                            ? '无法验证 SMTP 连接。请检查输入和代理设置后重试。'
                                            : 'Could not verify the SMTP connection. Check the input and proxy settings, then retry.'),
                                ),
                              ),
                            ),
                          CupertinoButton(
                            key: const ValueKey('check-account-smtp'),
                            foregroundColor: ink,
                            onPressed: _working
                                ? null
                                : () => _submit(check: true),
                            child: Text(
                              _checking
                                  ? (zh ? '正在检测…' : 'Checking…')
                                  : (zh ? '检测发信连接' : 'Check SMTP connection'),
                            ),
                          ),
                          pebblePrimaryButton(
                            context,
                            key: const ValueKey('save-account-smtp'),
                            onPressed: _working || !_dirty
                                ? null
                                : () => _submit(check: false),
                            child: Text(
                              _saving
                                  ? (zh ? '正在保存…' : 'Saving…')
                                  : (zh ? '保存发信设置' : 'Save SMTP settings'),
                            ),
                          ),
                        ],
                        CupertinoButton(
                          key: const ValueKey('cancel-account-smtp'),
                          foregroundColor: ink,
                          onPressed: _saving || _checking || _confirming
                              ? null
                              : _cancel,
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
      ),
    );
  }
}
