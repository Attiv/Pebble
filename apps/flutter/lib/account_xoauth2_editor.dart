import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'mail_actions.dart';
import 'rust_api.dart';

class AccountXoauth2Editor extends StatefulWidget {
  const AccountXoauth2Editor({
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
  State<AccountXoauth2Editor> createState() => _AccountXoauth2EditorState();
}

class _AccountXoauth2EditorState extends State<AccountXoauth2Editor> {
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
  final _tenant = TextEditingController();
  final _client = TextEditingController();
  final _secret = TextEditingController();
  final _refresh = TextEditingController();
  AccountXOAuth2Status? _initial;
  var _loading = false;
  var _loadError = false;
  var _saving = false;
  var _saveError = false;
  var _invalid = false;
  var _confirming = false;
  bool get _dirty =>
      _initial != null &&
      (_tenant.text != (_initial!.tenant ?? 'common') ||
          _client.text != (_initial!.clientId ?? '') ||
          _secret.text.isNotEmpty ||
          _refresh.text.isNotEmpty);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _tenant.dispose();
    _client.dispose();
    _secret.dispose();
    _refresh.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loading || _saving || !_current) return;
    setState(() {
      _loading = true;
      _loadError = false;
    });
    try {
      final status = await widget.actions.getXoauth2Status(
        profileDirectory: widget.directory,
        accountId: widget.account.id,
        expectedEmail: widget.account.email,
        isCurrent: () => mounted && _current,
      );
      if (!mounted || !_current) return;
      if (status.accountId != widget.account.id) {
        throw StateError('Account scope changed');
      }
      setState(() {
        _initial = status;
        _tenant.text = status.tenant ?? 'common';
        _client.text = status.clientId ?? '';
      });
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
            title: Text(zh ? '放弃 XOAUTH2 更改？' : 'Discard XOAUTH2 changes?'),
            content: Text(
              zh ? '尚未提交的输入将被清除。' : 'Unsubmitted input will be cleared.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context, false),
                child: Text(zh ? '继续编辑' : 'Keep editing'),
              ),
              CupertinoDialogAction(
                isDestructiveAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(zh ? '放弃' : 'Discard'),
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
    final tenant = _tenant.text.trim();
    final client = _client.text.trim();
    if (tenant.isEmpty ||
        tenant.length > 253 ||
        !RegExp(r'^[A-Za-z0-9.-]+$').hasMatch(tenant) ||
        client.isEmpty ||
        client.length > 512 ||
        (_refresh.text.trim().isEmpty && !_initial!.hasRefreshToken) ||
        [
          _client.text,
          _secret.text,
          _refresh.text,
        ].any((value) => RegExp(r'[\x00-\x1f\x7f]').hasMatch(value))) {
      setState(() => _invalid = true);
      return;
    }
    setState(() {
      _saving = true;
      _saveError = false;
      _invalid = false;
    });
    try {
      await widget.actions.setXoauth2Refresh(
        profileDirectory: widget.directory,
        accountId: widget.account.id,
        expectedEmail: widget.account.email,
        tenant: tenant,
        clientId: client,
        clientSecret: _secret.text.isEmpty ? null : _secret.text,
        refreshToken: _refresh.text.trim().isEmpty
            ? null
            : _refresh.text.trim(),
        isCurrent: () => mounted && _current,
      );
      if (!mounted || !_current) return;
      _secret.clear();
      _refresh.clear();
      Navigator.pop(context, true);
    } catch (_) {
      if (mounted && _current) setState(() => _saveError = true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _field(
    String label,
    String key,
    TextEditingController controller, {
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
            key: ValueKey(key),
            controller: controller,
            enabled: !_saving,
            obscureText: secret,
            enableIMEPersonalizedLearning: false,
            autocorrect: false,
            enableSuggestions: false,
            textDirection: TextDirection.ltr,
            maxLength: secret ? 65536 : 512,
            padding: const EdgeInsets.all(12),
            onChanged: (_) => setState(() => _invalid = false),
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = CupertinoColors.label.resolveFrom(context);
    return ValueListenableBuilder<bool>(
      valueListenable: widget.current,
      builder: (context, valid, _) {
        final current = valid && _current;
        return PopScope(
          canPop: !_saving && !_confirming && (!_dirty || !current),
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
                              zh ? 'IMAP XOAUTH2' : 'IMAP XOAUTH2',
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
                          const SizedBox(height: 16),
                          if (!current)
                            Text(
                              zh ? '原账户已不可用，请关闭后重新打开。' : 'The original account is unavailable. Close and reopen this page.',
                            )
                          else if (_loading)
                            const Center(child: CupertinoActivityIndicator())
                          else if (_loadError) ...[
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                zh ? '无法读取认证状态，请重试。' : 'Could not read authentication status. Please retry.',
                              ),
                            ),
                            CupertinoButton(
                              key: const ValueKey('retry-xoauth2'),
                              foregroundColor: ink,
                              onPressed: _load,
                              child: Text(zh ? '重试' : 'Retry'),
                            ),
                          ] else if (_initial != null) ...[
                            Text(
                              zh
                                  ? '为 Microsoft 365 手动 IMAP 账户配置令牌刷新。SMTP 凭据保持不变。'
                                  : 'Configure token refresh for a manual Microsoft 365 IMAP account. SMTP credentials are retained.',
                            ),
                            const SizedBox(height: 12),
                            Text(
                              zh
                                  ? 'IMAP 使用令牌：${_initial!.imapUsesToken ? '是' : '否'}；SMTP 使用令牌：${_initial!.smtpUsesToken ? '是' : '否'}'
                                  : 'IMAP uses token: ${_initial!.imapUsesToken ? 'yes' : 'no'}; SMTP uses token: ${_initial!.smtpUsesToken ? 'yes' : 'no'}',
                            ),
                            Text(
                              zh
                                  ? '已存刷新令牌：${_initial!.hasRefreshToken ? '有' : '无'}；已存客户端密钥：${_initial!.hasClientSecret ? '有' : '无'}'
                                  : 'Refresh token stored: ${_initial!.hasRefreshToken ? 'yes' : 'no'}; client secret stored: ${_initial!.hasClientSecret ? 'yes' : 'no'}',
                            ),
                            _field(
                              zh ? '租户 ID（或 common）' : 'Tenant ID (or common)',
                              'xoauth2-tenant',
                              _tenant,
                            ),
                            _field(
                              zh ? '应用程序（客户端）ID' : 'Application (client) ID',
                              'xoauth2-client',
                              _client,
                            ),
                            _field(
                              zh
                                  ? '客户端密钥（留空保留已存值）'
                                  : 'Client secret (blank keeps saved value)',
                              'xoauth2-secret',
                              _secret,
                              secret: true,
                            ),
                            _field(
                              zh
                                  ? '刷新令牌（留空保留已存值）'
                                  : 'Refresh token (blank keeps saved value)',
                              'xoauth2-refresh',
                              _refresh,
                              secret: true,
                            ),
                            const SizedBox(height: 16),
                            Text(
                              zh ? '保存会立即向 Microsoft 请求新访问令牌，已有密钥不会显示在此页面。' : 'Saving immediately requests a new access token from Microsoft. Saved secrets are never displayed here.',
                            ),
                            if (_invalid)
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  zh ? '请检查租户、客户端 ID 和刷新令牌；输入不能包含控制字符。' : 'Check the tenant, client ID and refresh token. Control characters are not allowed.',
                                ),
                              ),
                            if (_saveError)
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  zh ? '令牌刷新未完成，设置可能已保存。请检查租户、应用权限及刷新令牌后重试。' : 'Token refresh did not complete; settings may have been saved. Check the tenant, app permissions and refresh token, then retry.',
                                ),
                              ),
                            const SizedBox(height: 20),
                            CupertinoButton.filled(
                              key: const ValueKey('save-xoauth2'),
                              foregroundColor: const Color(0xff1e1e1e),
                              onPressed: _saving || !_dirty ? null : _save,
                              child: Text(
                                _saving
                                    ? (zh ? '正在刷新…' : 'Refreshing…')
                                    : (zh
                                          ? '保存并刷新令牌'
                                          : 'Save and refresh token'),
                              ),
                            ),
                          ],
                          CupertinoButton(
                            key: const ValueKey('cancel-xoauth2'),
                            foregroundColor: ink,
                            onPressed: _saving ? null : _cancel,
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
      },
    );
  }
}
