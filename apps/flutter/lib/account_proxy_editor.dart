import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'mail_actions.dart';
import 'rust_api.dart';

class AccountProxyEditor extends StatefulWidget {
  const AccountProxyEditor({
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
  State<AccountProxyEditor> createState() => _AccountProxyEditorState();
}

class _AccountProxyEditorState extends State<AccountProxyEditor> {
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
      widget.isCurrent();
  final _host = TextEditingController();
  final _port = TextEditingController();
  AccountProxyPreferences? _initial;
  var _policy = AccountProxyPolicy.inherit;
  var _loading = false;
  var _loadError = false;
  var _saving = false;
  var _saveError = false;
  var _invalid = false;
  var _confirming = false;
  bool get _dirty =>
      _initial != null &&
      (_policy != _initial!.policy ||
          (_policy == AccountProxyPolicy.custom &&
              (_host.text != (_initial!.host ?? '') ||
                  _port.text != (_initial!.port?.toString() ?? ''))));

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loading || _saving || !_current) return;
    setState(() {
      _loading = true;
      _loadError = false;
    });
    try {
      final setting = await widget.actions.getAccountProxySetting(
        profileDirectory: widget.directory,
        accountId: widget.account.id,
        isCurrent: () => mounted && _current,
      );
      if (!mounted || !_current) return;
      if (setting.accountId != widget.account.id) {
        throw StateError('Account scope changed');
      }
      _initial = setting;
      _policy = setting.policy;
      _host.text = setting.host ?? '';
      _port.text = setting.port?.toString() ?? '';
    } catch (_) {
      if (mounted && _current) setState(() => _loadError = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _cancel() async {
    if (_saving || _confirming) return;
    _confirming = true;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    try {
      if (_dirty && _current) {
        final discard = await showCupertinoDialog<bool>(
          context: context,
          builder: (context) => CupertinoAlertDialog(
            title: Text(zh ? '放弃代理更改？' : 'Discard proxy changes?'),
            content: Text(
              zh
                  ? '未保存的代理设置将被丢弃。'
                  : 'Unsaved proxy settings will be discarded.',
            ),
            actions: [
              CupertinoDialogAction(
                textStyle: TextStyle(
                  color: CupertinoColors.label.resolveFrom(context),
                ),
                onPressed: () => Navigator.pop(context, false),
                child: Text(zh ? '继续编辑' : 'Keep editing'),
              ),
              CupertinoDialogAction(
                textStyle: TextStyle(
                  color: CupertinoColors.label.resolveFrom(context),
                ),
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
      _confirming = false;
    }
  }

  Future<void> _save() async {
    if (_loading || _saving || _confirming || !_dirty || !_current) return;
    final custom = _policy == AccountProxyPolicy.custom;
    final host = custom ? _host.text.trim() : null;
    final port = custom ? int.tryParse(_port.text.trim()) : null;
    if (custom &&
        (host!.isEmpty ||
            RegExp(r'[\s/@\\?#\x00-\x1f\x7f]').hasMatch(host) ||
            port == null ||
            port < 1 ||
            port > 65535)) {
      setState(() => _invalid = true);
      return;
    }
    setState(() {
      _saving = true;
      _saveError = false;
      _invalid = false;
    });
    try {
      await widget.actions.updateAccountProxySetting(
        profileDirectory: widget.directory,
        accountId: widget.account.id,
        isCurrent: () => mounted && _current,
        policy: _policy,
        host: host,
        port: port,
      );
      if (mounted && _current) Navigator.pop(context, true);
    } catch (_) {
      if (mounted && _current) setState(() => _saveError = true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = CupertinoColors.label.resolveFrom(context);
    return ValueListenableBuilder<bool>(
      valueListenable: widget.current,
      builder: (context, valid, _) {
        final current = valid && _current;
        return PopScope(
          canPop: !_saving && !_dirty,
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
                              zh ? '账户代理设置' : 'Account proxy settings',
                              style: CupertinoTheme.of(context)
                                  .textTheme
                                  .navTitleTextStyle,
                            ),
                          ),
                          const SizedBox(height: 16),
                          Text(
                            widget.account.email,
                            textDirection: TextDirection.ltr,
                          ),
                          const SizedBox(height: 20),
                          if (!current)
                            Text(
                              zh ? '原账户已不可用，请关闭后重新打开。' : 'The original account is unavailable. Close and reopen this page.',
                            )
                          else if (_loading)
                            Text(zh ? '正在读取代理设置…' : 'Loading proxy settings…')
                          else if (_loadError) ...[
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                zh ? '无法读取代理设置，请重试。' : 'Could not load proxy settings. Please retry.',
                              ),
                            ),
                            CupertinoButton(
                              key: const ValueKey('retry-account-proxy'),
                              foregroundColor: ink,
                              onPressed: _load,
                              child: Text(zh ? '重试' : 'Retry'),
                            ),
                          ] else if (_initial != null) ...[
                            Text(
                              zh ? '仅影响此账户后续的邮件连接和 OAuth 请求；跟随全局会使用现有全局配置。' : 'Applies to future mail connections and OAuth requests for this account. Inherit uses the saved global configuration.',
                            ),
                            const SizedBox(height: 16),
                            for (final policy in AccountProxyPolicy.values)
                              Semantics(
                                inMutuallyExclusiveGroup: true,
                                checked: _policy == policy,
                                child: CupertinoButton(
                                  key: ValueKey('account-proxy-${policy.name}'),
                                  foregroundColor: ink,
                                  alignment: AlignmentDirectional.centerStart,
                                  onPressed: _saving
                                      ? null
                                      : () => setState(() {
                                          _policy = policy;
                                          _invalid = false;
                                        }),
                                  child: Row(
                                    children: [
                                      ExcludeSemantics(
                                        child: Icon(
                                          _policy == policy
                                              ? CupertinoIcons
                                                    .checkmark_circle_fill
                                              : CupertinoIcons.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Text(switch (policy) {
                                          AccountProxyPolicy.inherit =>
                                            zh
                                                ? '跟随全局设置'
                                                : 'Inherit global proxy',
                                          AccountProxyPolicy.disabled =>
                                            zh ? '直接连接' : 'Connect directly',
                                          AccountProxyPolicy.custom =>
                                            zh
                                                ? '自定义 SOCKS5 代理'
                                                : 'Custom SOCKS5 proxy',
                                        }),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            if (_policy == AccountProxyPolicy.custom) ...[
                              const SizedBox(height: 16),
                              Text(zh ? '代理主机' : 'Proxy host'),
                              const SizedBox(height: 8),
                              Semantics(
                                label: zh ? '代理主机' : 'Proxy host',
                                child: CupertinoTextField(
                                  key: const ValueKey('account-proxy-host'),
                                  controller: _host,
                                  enabled: !_saving,
                                  autocorrect: false,
                                  enableSuggestions: false,
                                  keyboardType: TextInputType.url,
                                  padding: const EdgeInsets.all(12),
                                  onChanged: (_) =>
                                      setState(() => _invalid = false),
                                ),
                              ),
                              const SizedBox(height: 16),
                              Text(zh ? '代理端口' : 'Proxy port'),
                              const SizedBox(height: 8),
                              Semantics(
                                label: zh ? '代理端口' : 'Proxy port',
                                child: CupertinoTextField(
                                  key: const ValueKey('account-proxy-port'),
                                  controller: _port,
                                  enabled: !_saving,
                                  keyboardType: TextInputType.number,
                                  padding: const EdgeInsets.all(12),
                                  onChanged: (_) =>
                                      setState(() => _invalid = false),
                                ),
                              ),
                            ],
                            if (_invalid)
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  zh ? '请输入不含网址、凭据或空白的主机，以及 1–65535 的端口。' : 'Enter a host without a URL, credentials or whitespace, and a port from 1 to 65535.',
                                ),
                              ),
                            if (_saveError)
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  zh ? '无法保存代理设置，请检查后重试。' : 'Could not save proxy settings. Check and retry.',
                                ),
                              ),
                            const SizedBox(height: 20),
                            CupertinoButton.filled(
                              key: const ValueKey('save-account-proxy'),
                              foregroundColor: const Color(0xff1e1e1e),
                              onPressed: !_saving && _dirty ? _save : null,
                              child: Text(
                                _saving
                                    ? (zh ? '正在保存…' : 'Saving…')
                                    : (zh ? '保存代理' : 'Save proxy'),
                              ),
                            ),
                          ],
                          CupertinoButton(
                            key: const ValueKey('cancel-account-proxy'),
                            foregroundColor: ink,
                            onPressed: _saving ? null : _cancel,
                            child: Text(
                              current
                                  ? (zh ? '取消' : 'Cancel')
                                  : (zh ? '关闭' : 'Close'),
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
