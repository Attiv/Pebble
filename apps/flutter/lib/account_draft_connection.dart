import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'rust_api.dart';

enum DraftFormProtocol { imap, pop3, smtp }

class AccountDraftConnection extends StatefulWidget {
  const AccountDraftConnection({
    super.key,
    required this.protocol,
    required this.current,
    required this.isCurrent,
    required this.authorize,
    required this.check,
  });

  final DraftFormProtocol protocol;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final Future<bool> Function() authorize;
  final Future<void> Function(DraftConnectionSettings) check;

  @override
  State<AccountDraftConnection> createState() => _AccountDraftConnectionState();
}

class _AccountDraftConnectionState extends State<AccountDraftConnection> {
  final _host = TextEditingController();
  final _port = TextEditingController();
  final _login = TextEditingController();
  final _password = TextEditingController();
  var _security = DraftConnectionSecurity.tls;
  var _checking = false;
  var _invalid = false;
  bool? _success;
  bool get _current => widget.current.value && widget.isCurrent();
  bool get _smtp => widget.protocol == DraftFormProtocol.smtp;
  int get _defaultPort => switch ((widget.protocol, _security)) {
    (DraftFormProtocol.imap, DraftConnectionSecurity.tls) => 993,
    (DraftFormProtocol.imap, DraftConnectionSecurity.startTls) => 143,
    (DraftFormProtocol.pop3, DraftConnectionSecurity.tls) => 995,
    (DraftFormProtocol.pop3, DraftConnectionSecurity.startTls) => 110,
    (DraftFormProtocol.smtp, DraftConnectionSecurity.tls) => 465,
    (DraftFormProtocol.smtp, DraftConnectionSecurity.startTls) => 587,
  };

  @override
  void initState() {
    super.initState();
    widget.current.addListener(_clearInvalidatedPassword);
  }

  void _clearInvalidatedPassword() {
    if (!_current) _password.clear();
  }

  @override
  void dispose() {
    widget.current.removeListener(_clearInvalidatedPassword);
    _host.dispose();
    _port.dispose();
    _login.dispose();
    _password.dispose();
    super.dispose();
  }

  void _clearResult() {
    _invalid = false;
    _success = null;
  }

  Future<void> _runCheck() async {
    if (_checking || !_current) return;
    final host = _host.text.trim();
    final portText = _port.text.trim();
    final port = portText.isEmpty
        ? _defaultPort
        : RegExp(r'^[0-9]+$').hasMatch(portText)
        ? int.tryParse(portText)
        : null;
    if (host.isEmpty ||
        RegExp(r'[\s@/\\?#\x00-\x1f\x7f]').hasMatch(host) ||
        port == null ||
        port < 1 ||
        port > 65535 ||
        _login.text.trim().isEmpty ||
        _password.text.isEmpty) {
      setState(() {
        _clearResult();
        _invalid = true;
      });
      return;
    }

    FocusScope.of(context).unfocus();
    setState(() {
      _clearResult();
      _checking = true;
    });
    try {
      if (!await widget.authorize() || !mounted || !_current) return;
      final request = DraftConnectionSettings(
        host: host,
        port: port,
        security: _security,
        username: _login.text,
        password: _password.text,
      );
      _password.clear();
      await widget.check(request);
      if (mounted && _current) setState(() => _success = true);
    } catch (_) {
      if (mounted && _current) setState(() => _success = false);
    } finally {
      if (mounted) setState(() => _checking = false);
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
      TextInputType? input,
      bool secret = false,
    }) => Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label),
          const SizedBox(height: 8),
          Semantics(
            label: label,
            child: CupertinoTextField(
              key: ValueKey('draft-$key'),
              controller: controller,
              placeholder: hint,
              placeholderStyle: TextStyle(color: ink.withValues(alpha: .72)),
              keyboardType: input,
              enabled: !_checking,
              obscureText: secret,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              padding: const EdgeInsets.all(12),
              onChanged: (_) => setState(_clearResult),
            ),
          ),
        ],
      ),
    );

    return ValueListenableBuilder(
      valueListenable: widget.current,
      builder: (context, _, _) => PopScope(
        canPop: !_checking,
        child: Padding(
          padding: EdgeInsets.only(bottom: keyboard),
          child: SafeArea(
            child: Center(
              heightFactor: 1,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 600,
                  maxHeight:
                      (MediaQuery.sizeOf(context).height - keyboard) * .85,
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
                            _smtp
                                ? (zh
                                      ? '检测草稿发信设置'
                                      : 'Check draft SMTP settings')
                                : (zh
                                      ? '检测草稿收信设置'
                                      : 'Check draft incoming settings'),
                            style: CupertinoTheme.of(context)
                                .textTheme
                                .navTitleTextStyle,
                          ),
                        ),
                        const SizedBox(height: 16),
                        if (!_current)
                          Text(
                            zh
                                ? '原资料库已不可用。'
                                : 'The original profile is unavailable.',
                          )
                        else ...[
                          Text(widget.protocol.name.toUpperCase()),
                          const SizedBox(height: 8),
                          Text(
                            _smtp
                                ? (zh
                                      ? '使用全局代理。不保存设置，也不发信。'
                                      : 'Uses the global proxy. No settings are saved and no mail is sent.')
                                : (zh
                                      ? '使用全局代理。不保存本次输入。'
                                      : 'Uses the global proxy. What you enter is not saved.'),
                          ),
                          const SizedBox(height: 16),
                          Text(zh ? '连接加密方式' : 'Connection security'),
                          for (final mode in DraftConnectionSecurity.values)
                            Semantics(
                              checked: _security == mode,
                              inMutuallyExclusiveGroup: true,
                              child: CupertinoButton(
                                alignment: AlignmentDirectional.centerStart,
                                foregroundColor: ink,
                                padding: const EdgeInsets.symmetric(
                                  vertical: 8,
                                ),
                                onPressed: _checking
                                    ? null
                                    : () => setState(() {
                                        _security = mode;
                                        _clearResult();
                                      }),
                                child: Row(
                                  children: [
                                    ExcludeSemantics(
                                      child: Icon(
                                        _security == mode
                                            ? CupertinoIcons
                                                  .checkmark_circle_fill
                                            : CupertinoIcons.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Text(
                                        mode == DraftConnectionSecurity.tls
                                            ? 'TLS'
                                            : 'STARTTLS',
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          field(
                            'host',
                            zh ? '服务器主机' : 'Server hostname',
                            _host,
                            input: TextInputType.url,
                          ),
                          field(
                            'port',
                            zh ? '服务器端口' : 'Server port',
                            _port,
                            hint: '$_defaultPort',
                            input: TextInputType.number,
                          ),
                          field(
                            'login',
                            zh ? '登录名' : 'Login name',
                            _login,
                            input: TextInputType.emailAddress,
                          ),
                          field(
                            'password',
                            zh ? '密码' : 'Password',
                            _password,
                            secret: true,
                          ),
                          if (_invalid || _success != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 16),
                              child: Semantics(
                                liveRegion: true,
                                child: Text(
                                  _invalid
                                      ? (zh
                                            ? '请输入主机、有效端口、登录名和密码。'
                                            : 'Enter a hostname, valid port, login name and password.')
                                      : _success!
                                      ? (_smtp
                                            ? (zh
                                                  ? '草稿发信连接成功。'
                                                  : 'Draft SMTP connection successful.')
                                            : (zh
                                                  ? '草稿收信连接成功。'
                                                  : 'Draft incoming connection successful.'))
                                      : (zh
                                            ? '无法连接。请检查设置并重新输入密码。'
                                            : 'Could not connect. Check the settings and re-enter the password.'),
                                ),
                              ),
                            ),
                          const SizedBox(height: 20),
                          CupertinoButton.filled(
                            key: const ValueKey('check-account-draft'),
                            foregroundColor: const Color(0xff1e1e1e),
                            onPressed: _checking ? null : _runCheck,
                            child: Text(
                              _checking
                                  ? (zh ? '正在检测…' : 'Checking…')
                                  : (zh ? '检测连接' : 'Check connection'),
                            ),
                          ),
                        ],
                        CupertinoButton(
                          key: const ValueKey('close-account-draft'),
                          foregroundColor: ink,
                          onPressed: _checking
                              ? null
                              : () => Navigator.pop(context),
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
