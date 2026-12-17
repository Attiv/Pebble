import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'pebble_secondary.dart';
import 'deep_settings_layout.dart';
import 'mail_actions.dart';
import 'profile_editing_consent.dart';
import 'pebble_form.dart';
import 'rust_api.dart';
import 'src/core/mobile_google_oauth.dart';

class OAuthAccountPage extends StatefulWidget {
  const OAuthAccountPage({
    super.key,
    required this.profileDirectory,
    required this.current,
    required this.isCurrent,
    required this.actions,
    required this.provider,
    this.reconnect,
  });
  final String profileDirectory;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final ProfileMailActions actions;
  final OAuthProvider provider;
  final AccountSummary? reconnect;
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
        reconnectAccountId: widget.reconnect?.id,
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
    } on SignInIssue catch (issue) {
      if (_current) setState(() => _status = switch (issue) {
        SignInIssue.configuration => _zh ? '这个版本未正确配置 $_provider 登录。请更新 Pebble；不需要更改邮箱密码。' : '$_provider sign-in is not configured for this build. Update Pebble; do not change your mailbox password.',
        SignInIssue.cancelled => _zh ? '已取消登录，原邮箱没有改变。' : 'Sign-in cancelled. Your mailbox was not changed.',
        SignInIssue.denied => _zh ? '服务商未完成授权。请检查所选账号与授权提示，再重试。' : 'The provider did not grant authorization. Check the selected account and consent prompt.',
        SignInIssue.network => _zh ? '未能连接授权服务。请检查网络后重试。' : 'Could not reach the authorization service. Check your network and retry.',
        SignInIssue.identity => _zh ? '登录的不是所选邮箱。请使用原 Google 账号；没有更改任何邮箱。' : 'This is not the selected mailbox. Choose the original Google account. No mailbox was changed.',
        SignInIssue.callback => _zh ? '无法安全接收授权回调。请重新开始登录。' : 'Could not verify the sign-in callback. Start sign-in again.',
        SignInIssue.needsReauth => _zh ? '此登录授权不能在本机使用。请重新授权原邮箱。' : 'This authorization cannot be used on this device. Reconnect the original mailbox.',
      });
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
    child: PebbleFormField(
  fieldKey: ValueKey('oauth-account-$key'),
  controller: controller,
  label: label,
  placeholder: label,
  enabled: !_busy && !_confirming && _current,
  keyboardType: number ? TextInputType.number : TextInputType.text,
  maxLength: 1024,
  onChanged: (_) => setState(() {}),
),
  );

  @override
  Widget build(BuildContext context) => PopScope<bool>(
    canPop: _allowPop || (!_dirty && !_busy && !_confirming),
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) unawaited(_leave());
    },
    child: PebbleWorkspacePage(
      area: PebbleArea.accounts,
      navigationBar: CupertinoNavigationBar(
        middle: Text(widget.reconnect == null ? (_zh ? '添加 $_provider 邮箱' : 'Add $_provider mailbox') : (_zh ? '重新授权原邮箱' : 'Reconnect your mailbox')),
      ),
      child: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
              ToolTitle(_zh?'连接 $_provider 邮箱':'Connect to $_provider', _zh?'在系统浏览器中授权；Pebble 不接触你的密码。':'Authorize in the system browser. Pebble never receives your password.',icon:CupertinoIcons.lock_shield),
                if (widget.reconnect != null) Text(_zh ? '请选择原邮箱：${widget.reconnect!.email}' : 'Choose the original mailbox: ${widget.reconnect!.email}'),
                if (widget.reconnect == null && widget.provider == OAuthProvider.gmail)
                  _field(
                    'name',
                    _name,
                    _zh ? '发件名称（可选）' : 'Sender name (optional)',
                  ),
                if (widget.reconnect == null) _field(
                  'label',
                  _label,
                  _zh ? '本机账户标签（可选）' : 'Local account label (optional)',
                ),
                SettingsDisclosure(label:_zh?'此账户的网络代理':'Network proxy for this account',
                  summary:switch(_policy){AccountProxyPolicy.inherit=>_zh?'跟随全局':'Use global settings', AccountProxyPolicy.disabled=>_zh?'直连':'Direct', AccountProxyPolicy.custom=>_zh?'自定代理':'Custom'},
                  children:[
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
                ]),
                Padding(padding:const EdgeInsets.symmetric(vertical:8),child:Text(_zh?'系统登录需在 5 分钟内完成。':'Complete system sign-in within 5 minutes.',style:TextStyle(fontSize:13,color:CupertinoColors.secondaryLabel.resolveFrom(context)))),
                if (_invalid)
                  Text(
                    _zh ? '编辑会话或资料库已改变，请关闭并重新打开。' : 'The editing session or profile changed. Close and reopen this page.',
                  ),
                if (_status != null)
                  Semantics(liveRegion: true, child: Text(_status!)),
                const SizedBox(height: 16),
                pebblePrimaryButton(
                  context,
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
