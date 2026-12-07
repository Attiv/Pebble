import 'package:cupertino_ui/cupertino_ui.dart';
// SelectableText has no Cupertino export in the pinned SDK.
// ignore: deprecated_member_use
import 'package:flutter/material.dart' show SelectableText;
import 'package:flutter/foundation.dart';

import 'mail_actions.dart';
import 'rust_api.dart';

class AccountIncomingEditor extends StatefulWidget {
  const AccountIncomingEditor({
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
  State<AccountIncomingEditor> createState() => _AccountIncomingEditorState();
}

class _AccountIncomingEditorState extends State<AccountIncomingEditor> {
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
  final _port = TextEditingController();
  final _password = TextEditingController();
  final _repeat = TextEditingController();
  AccountIncomingSettings? _initial;
  var _security = DraftConnectionSecurity.tls;
  var _loading = false;
  var _loadError = false;
  var _saving = false;
  var _checking = false;
  var _saveError = false;
  var _invalid = false;
  var _confirming = false;
  bool? _checked;
  bool get _working => _loading || _saving || _checking || _confirming;
  bool get _dirty =>
      _initial != null &&
      (_port.text != _initial!.port.toString() ||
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
  void didUpdateWidget(AccountIncomingEditor oldWidget) {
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
    for (final field in [_port, _password, _repeat]) {
      field.clear();
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.current.removeListener(_invalidate);
    widget.actions.removeListener(_invalidate);
    for (final field in [_port, _password, _repeat]) {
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
    });
    try {
      final settings = await widget.actions.getManualIncomingSettings(
        profileDirectory: widget.directory,
        accountId: widget.account.id,
        isCurrent: () => mounted && _current,
      );
      if (!mounted || !_current) return;
      if (settings.accountId != widget.account.id) {
        throw StateError('Account scope changed');
      }
      _initial = settings;
      _port.text = settings.port.toString();
      _security = settings.security;
    } catch (_) {
      if (mounted && _current) setState(() => _loadError = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _resetFeedback() {
    _invalid = false;
    _saveError = false;
    _checked = null;
  }

  int? _requestPort() {
    final port = int.tryParse(_port.text.trim());
    if (port == null || port < 1 || port > 65535) {
      setState(() {
        _resetFeedback();
        _invalid = true;
      });
      return null;
    }
    if (_password.text.isEmpty ||
        RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(_password.text) ||
        _password.text != _repeat.text) {
      setState(() {
        _resetFeedback();
        _invalid = true;
      });
      return null;
    }
    return port;
  }

  Future<void> _submit({required bool check}) async {
    if (_working || !_current || _initial == null || (!check && !_dirty)) {
      return;
    }
    final port = _requestPort();
    if (port == null) return;
    final expected = _initial!;
    final password = _password.text;
    FocusScope.of(context).unfocus();
    setState(() {
      _resetFeedback();
      _saving = !check;
      _checking = check;
    });
    try {
      final action = check
          ? widget.actions.testManualIncomingSettings
          : widget.actions.updateManualIncomingSettings;
      await action(
        profileDirectory: widget.directory,
        accountId: widget.account.id,
        expected: expected,
        port: port,
        security: _security,
        password: password,
        isCurrent: () => mounted && _current,
      );
      if (mounted && _current) {
        if (check) {
          setState(() => _checked = true);
        } else {
          Navigator.pop(context, true);
        }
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
            title: Text(zh ? '放弃收信设置更改？' : 'Discard incoming settings?'),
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
        Text(label),
        const SizedBox(height: 8),
        Semantics(
          label: label,
          child: CupertinoTextField(
            key: ValueKey(id),
            controller: controller,
            enabled: _current && !_working,
            obscureText: password,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            keyboardType: keyboard,
            textDirection: TextDirection.ltr,
            padding: const EdgeInsets.all(12),
            onChanged: (_) => setState(_resetFeedback),
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = CupertinoColors.label.resolveFrom(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final protocol = widget.account.provider == 'pop3' ? 'POP3' : 'IMAP';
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
                            zh
                                ? '收信设置（$protocol）'
                                : 'Incoming settings ($protocol)',
                            style: CupertinoTheme.of(context)
                                .textTheme
                                .navTitleTextStyle,
                          ),
                        ),
                        const SizedBox(height: 16),
                        if (!_current)
                          Text(
                            zh ? '账户编辑已结束，请关闭后重新打开。' : 'Account editing has ended. Close and reopen this page.',
                          )
                        else if (_loading)
                          Text(zh ? '正在读取收信设置…' : 'Loading incoming settings…')
                        else if (_loadError) ...[
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              zh ? '无法读取收信设置。请检查账户和 TLS 设置后重试。' : 'Could not load incoming settings. Check the account and TLS settings, then retry.',
                            ),
                          ),
                          CupertinoButton(
                            key: const ValueKey('retry-account-incoming'),
                            foregroundColor: ink,
                            onPressed: _working ? null : _load,
                            child: Text(zh ? '重试' : 'Retry'),
                          ),
                        ] else if (_initial != null) ...[
                          Text(
                            zh ? '为避免旧邮件 ID 与新邮箱错配，服务器和登录名保持不变。保存时请重新输入密码。' : 'The server and username stay fixed to prevent old message IDs from being linked to a different mailbox. Re-enter the password to save.',
                          ),
                          const SizedBox(height: 16),
                          Text(zh ? '收信服务器' : 'Incoming server'),
                          SelectableText(
                            _initial!.host,
                            textDirection: TextDirection.ltr,
                          ),
                          _field(
                            'account-incoming-port',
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
                                  'account-incoming-security-${security.name}',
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
                          const SizedBox(height: 8),
                          Text(zh ? '登录名' : 'Username'),
                          SelectableText(
                            _initial!.username,
                            textDirection: TextDirection.ltr,
                          ),
                          _field(
                            'account-incoming-password',
                            zh ? '新收信密码' : 'New incoming password',
                            _password,
                            password: true,
                          ),
                          _field(
                            'account-incoming-repeat',
                            zh ? '再次输入收信密码' : 'Confirm incoming password',
                            _repeat,
                            password: true,
                          ),
                          const SizedBox(height: 16),
                          Text(
                            zh ? '检测会使用账户代理策略验证连接和登录，不保存设置。' : 'Check uses the account proxy policy to verify the connection and login without saving settings.',
                          ),
                          if (_invalid || _saveError || _checked != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 16),
                              child: Semantics(
                                liveRegion: true,
                                child: Text(
                                  _invalid
                                      ? (zh
                                            ? '请输入 1–65535 的端口和两次相同的密码。'
                                            : 'Enter a port from 1 to 65535 and matching passwords.')
                                      : _saveError
                                      ? (zh
                                            ? '无法保存。输入已保留；请重试，或关闭后重新读取设置。'
                                            : 'Could not save. Your input is retained; retry or reopen to load current settings.')
                                      : _checked == true
                                      ? (zh
                                            ? '收信连接成功，设置尚未保存。'
                                            : 'Incoming connection successful. Settings have not been saved.')
                                      : (zh
                                            ? '无法验证收信连接。请检查输入和代理设置后重试。'
                                            : 'Could not verify the incoming connection. Check the input and proxy settings, then retry.'),
                                ),
                              ),
                            ),
                          CupertinoButton(
                            key: const ValueKey('check-account-incoming'),
                            foregroundColor: ink,
                            onPressed: _working
                                ? null
                                : () => _submit(check: true),
                            child: Text(
                              _checking
                                  ? (zh ? '正在检测…' : 'Checking…')
                                  : (zh
                                        ? '检测收信连接'
                                        : 'Check incoming connection'),
                            ),
                          ),
                          CupertinoButton.filled(
                            key: const ValueKey('save-account-incoming'),
                            foregroundColor: const Color(0xff1e1e1e),
                            onPressed: _working || !_dirty
                                ? null
                                : () => _submit(check: false),
                            child: Text(
                              _saving
                                  ? (zh ? '正在保存…' : 'Saving…')
                                  : (zh ? '保存收信设置' : 'Save incoming settings'),
                            ),
                          ),
                        ],
                        CupertinoButton(
                          key: const ValueKey('cancel-account-incoming'),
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
