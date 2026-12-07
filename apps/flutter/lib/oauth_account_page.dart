import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'mail_actions.dart';
import 'profile_editing_consent.dart';
import 'rust_api.dart';

class OAuthAccountPage extends StatefulWidget {
  const OAuthAccountPage({
    super.key,
    required this.profileDirectory,
    required this.current,
    required this.isCurrent,
    required this.actions,
    required this.provider,
  });
  final String profileDirectory;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final ProfileMailActions actions;
  final OAuthProvider provider;
  @override
  State<OAuthAccountPage> createState() => _OAuthAccountPageState();
}

class _OAuthAccountPageState extends State<OAuthAccountPage> {
  final _name = TextEditingController();
  final _label = TextEditingController();
  final _host = TextEditingController();
  final _port = TextEditingController();
  var _policy = AccountProxyPolicy.inherit;
  var _busy = false;
  var _confirming = false;
  var _invalid = false;
  var _authorized = false;
  var _allowPop = false;
  var _saved = false;
  String? _status;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current =>
      mounted && !_invalid && widget.current.value && widget.isCurrent();
  String get _provider =>
      widget.provider == OAuthProvider.gmail ? 'Google' : 'Microsoft';
  bool get _dirty =>
      [_name, _label, _host, _port].any((field) => field.text.isNotEmpty) ||
      _policy != AccountProxyPolicy.inherit;

  @override
  void initState() {
    super.initState();
    widget.current.addListener(_changed);
    widget.actions.addListener(_changed);
  }

  void _changed() {
    if (!mounted) return;
    if (!widget.current.value ||
        !widget.isCurrent() ||
        (_authorized && !widget.actions.authorized)) {
      if (_busy) unawaited(widget.actions.cancelOAuthSignIn());
      setState(() {
        _invalid = true;
        _status = null;
      });
    }
  }

  @override
  void didUpdateWidget(OAuthAccountPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.current != widget.current ||
        oldWidget.actions != widget.actions ||
        oldWidget.profileDirectory != widget.profileDirectory ||
        oldWidget.provider != widget.provider) {
      oldWidget.current.removeListener(_changed);
      oldWidget.actions.removeListener(_changed);
      if (_busy) unawaited(oldWidget.actions.cancelOAuthSignIn());
      widget.current.addListener(_changed);
      widget.actions.addListener(_changed);
      _invalid = true;
    }
  }

  @override
  void dispose() {
    widget.current.removeListener(_changed);
    widget.actions.removeListener(_changed);
    if (_busy) unawaited(widget.actions.cancelOAuthSignIn());
    for (final field in [_name, _label, _host, _port]) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _signIn() async {
    if (!_current || _busy || _confirming) return;
    final port = int.tryParse(_port.text.trim());
    if (_policy == AccountProxyPolicy.custom &&
        (_host.text.trim().isEmpty ||
            port == null ||
            port < 1 ||
            port > 65535)) {
      setState(
        () => _status = _zh
            ? '请输入代理主机和 1–65535 端口。'
            : 'Enter a proxy host and port 1–65535.',
      );
      return;
    }
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      if (!await allowProfileChanges(
        context: context,
        actions: widget.actions,
        directory: widget.profileDirectory,
        isCurrent: () => _current,
      )) {
        return;
      }
      _authorized = true;
      if (!_current) return;
      await widget.actions.signInOAuth(
        directory: widget.profileDirectory,
        provider: widget.provider,
        displayName: _name.text,
        accountLabel: _label.text,
        proxyPolicy: _policy,
        proxyHost: _policy == AccountProxyPolicy.custom
            ? _host.text.trim()
            : null,
        proxyPort: _policy == AccountProxyPolicy.custom ? port : null,
        isCurrent: () => _current,
      );
      if (_current) {
        _saved = true;
        if (!_confirming) _finishSaved();
      }
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh ? '登录未完成。请检查网络、OAuth 应用配置和代理，或重新授权。已有账户和输入已保留。' : 'Sign-in did not finish. Check the network, OAuth app configuration and proxy, or authorize again. Existing accounts and input are retained.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _finishSaved() {
    setState(() => _allowPop = true);
    Navigator.of(context).pop(true);
  }

  Future<void> _leave() async {
    if (_confirming) return;
    if (!_dirty && !_busy || _invalid) {
      setState(() => _allowPop = true);
      Navigator.of(context).pop(false);
      return;
    }
    setState(() => _confirming = true);
    final leave = await showCupertinoDialog<bool>(
      context: context,
      builder: (dialog) => CupertinoAlertDialog(
        title: Text(_zh ? '取消添加账户？' : 'Cancel adding this account?'),
        content: Text(
          _zh ? '未保存的输入将丢弃，当前授权将取消。已完成保存的账户会保留。' : 'Discard this input and cancel the current authorization. An account already saved is retained.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(_zh ? '继续添加' : 'Keep adding'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(_zh ? '取消添加' : 'Cancel adding'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    setState(() => _confirming = false);
    if (_saved) {
      _finishSaved();
      return;
    }
    if (leave == true) {
      await widget.actions.cancelOAuthSignIn();
      if (mounted) {
        setState(() => _allowPop = true);
        Navigator.of(context).pop(false);
      }
    }
  }

  Widget _field(
    String key,
    TextEditingController controller,
    String label, {
    bool number = false,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Semantics(
      label: label,
      child: CupertinoTextField(
        key: ValueKey('oauth-account-$key'),
        controller: controller,
        placeholder: label,
        enabled: !_busy && !_confirming && _current,
        maxLength: 1024,
        keyboardType: number ? TextInputType.number : TextInputType.text,
        autocorrect: false,
        enableSuggestions: false,
        onChanged: (_) => setState(() {}),
        padding: const EdgeInsets.all(14),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => PopScope<bool>(
    canPop: _allowPop || (!_dirty && !_busy && !_confirming),
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) unawaited(_leave());
    },
    child: CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        middle: Text(_zh ? '添加 $_provider 邮箱' : 'Add $_provider mailbox'),
      ),
      child: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                Text(
                  _zh
                      ? '在系统浏览器中登录 $_provider。邮箱地址由服务商确认，密码不会交给 Pebble。授权有效期为 5 分钟。'
                      : 'Sign in to $_provider in the system browser. The provider verifies your mailbox address; Pebble never receives your password. Authorization expires after 5 minutes.',
                ),
                const SizedBox(height: 20),
                if (widget.provider == OAuthProvider.gmail)
                  _field(
                    'name',
                    _name,
                    _zh ? '发件名称（可选）' : 'Sender name (optional)',
                  ),
                _field(
                  'label',
                  _label,
                  _zh ? '本机账户标签（可选）' : 'Local account label (optional)',
                ),
                Text(_zh ? '此账户的网络代理' : 'Network proxy for this account'),
                const SizedBox(height: 8),
                for (final policy in AccountProxyPolicy.values)
                  CupertinoButton(
                    key: ValueKey('oauth-proxy-${policy.name}'),
                    alignment: AlignmentDirectional.centerStart,
                    onPressed: _busy || _confirming || !_current
                        ? null
                        : () => setState(() => _policy = policy),
                    child: Row(
                      children: [
                        Icon(
                          _policy == policy
                              ? CupertinoIcons.check_mark_circled_solid
                              : CupertinoIcons.circle,
                          semanticLabel: _policy == policy
                              ? (_zh ? '已选中' : 'Selected')
                              : null,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(switch (policy) {
                            AccountProxyPolicy.inherit =>
                              _zh ? '使用全局代理设置' : 'Use global proxy settings',
                            AccountProxyPolicy.disabled =>
                              _zh ? '直连' : 'Connect directly',
                            AccountProxyPolicy.custom =>
                              _zh
                                  ? '此账户使用自定代理'
                                  : 'Custom proxy for this account',
                          }),
                        ),
                      ],
                    ),
                  ),
                if (_policy == AccountProxyPolicy.custom) ...[
                  _field(
                    'host',
                    _host,
                    _zh ? '代理主机（不含协议）' : 'Proxy host (no scheme)',
                  ),
                  _field(
                    'port',
                    _port,
                    _zh ? '代理端口' : 'Proxy port',
                    number: true,
                  ),
                ],
                if (_invalid)
                  Text(
                    _zh ? '编辑会话或资料库已改变，请关闭并重新打开。' : 'The editing session or profile changed. Close and reopen this page.',
                  ),
                if (_status != null)
                  Semantics(liveRegion: true, child: Text(_status!)),
                const SizedBox(height: 16),
                CupertinoButton.filled(
                  key: const ValueKey('start-oauth-sign-in'),
                  onPressed: _busy || _confirming || !_current ? null : _signIn,
                  child: Text(
                    _zh ? '继续到 $_provider' : 'Continue to $_provider',
                  ),
                ),
                if (_busy) ...[
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: CupertinoActivityIndicator(),
                  ),
                  Text(
                    _zh ? '正在等待浏览器授权或保存账户…' : 'Waiting for browser authorization or saving the account…',
                  ),
                ],
                CupertinoButton(
                  onPressed: _confirming ? null : _leave,
                  child: Text(_zh ? '取消' : 'Cancel'),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
