import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'mail_actions.dart';
import 'rust_api.dart';

class AccountIdentityEditor extends StatefulWidget {
  const AccountIdentityEditor({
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
  State<AccountIdentityEditor> createState() => _AccountIdentityEditorState();
}

class _AccountIdentityEditorState extends State<AccountIdentityEditor> {
  AccountIdentityPreview? _preview;
  var _busy = false;
  var _invalid = false;
  var _allowPop = false;
  var _failed = false;
  var _mustVerify = false;
  bool get _current =>
      mounted &&
      !_invalid &&
      !_allowPop &&
      widget.current.value &&
      widget.isCurrent() &&
      widget.actions.authorized;

  @override
  void initState() {
    super.initState();
    widget.current.addListener(_invalidate);
    widget.actions.addListener(_invalidate);
    unawaited(_verify());
  }

  @override
  void didUpdateWidget(AccountIdentityEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.current != widget.current) {
      oldWidget.current.removeListener(_invalidate);
      widget.current.addListener(_invalidate);
    }
    if (oldWidget.actions != widget.actions) {
      oldWidget.actions.removeListener(_invalidate);
      widget.actions.addListener(_invalidate);
    }
    if (oldWidget.account.id != widget.account.id ||
        oldWidget.account.email != widget.account.email ||
        oldWidget.account.provider != widget.account.provider ||
        oldWidget.directory != widget.directory ||
        oldWidget.actions != widget.actions ||
        oldWidget.current != widget.current ||
        !_current) {
      _invalid = true;
      _preview = null;
      _failed = false;
    }
  }

  void _invalidate() {
    if (!mounted || _invalid || _current) return;
    setState(() {
      _invalid = true;
      _preview = null;
      _failed = false;
    });
  }

  @override
  void dispose() {
    widget.current.removeListener(_invalidate);
    widget.actions.removeListener(_invalidate);
    super.dispose();
  }

  Future<void> _verify() async {
    if (_busy || !_current) return;
    setState(() {
      _busy = true;
      _failed = false;
      _preview = null;
    });
    try {
      final preview = await widget.actions.previewOauthIdentity(
        profileDirectory: widget.directory,
        accountId: widget.account.id,
        expectedEmail: widget.account.email,
        provider: widget.account.provider,
        isCurrent: () => _current,
      );
      if (_current) {
        setState(() {
          _preview = preview;
          _mustVerify = false;
        });
      }
    } catch (_) {
      if (_current) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _apply() async {
    final preview = _preview;
    if (_busy || !_current || _mustVerify || preview == null) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final saved = await widget.actions.applyOauthIdentity(
        profileDirectory: widget.directory,
        preview: preview,
        provider: widget.account.provider,
        isCurrent: () => _current,
      );
      if (_current) {
        setState(() => _allowPop = true);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) Navigator.pop(context, saved);
        });
      }
    } catch (_) {
      if (_current) {
        setState(() {
          _failed = true;
          _mustVerify = true;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = CupertinoColors.label.resolveFrom(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final preview = _preview;
    return PopScope(
      canPop: _allowPop || !_busy || _invalid,
      child: Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: SafeArea(
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 600,
                maxHeight: (MediaQuery.sizeOf(context).height - keyboard) * .85,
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
                          zh ? '验证邮箱身份' : 'Verify mailbox',
                          style: CupertinoTheme.of(context)
                              .textTheme
                              .navTitleTextStyle,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(zh ? '当前保存的地址' : 'Saved address'),
                      Text(
                        widget.account.email,
                        textDirection: TextDirection.ltr,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        zh
                            ? '从邮件服务商读取实际邮箱身份，可能会刷新已有授权。确认后只更新邮箱地址及服务商名称，保留邮件、账户标签和发件名称。'
                            : 'Read the actual mailbox identity from your provider. This may refresh saved authorization. Confirming updates the mailbox address and provider name while keeping mail, the account label and sender name.',
                      ),
                      if (!_current && !_allowPop) ...[
                        const SizedBox(height: 16),
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            zh ? '原账户或编辑授权已失效，请关闭后重新打开。' : 'The original account or editing authorization is unavailable. Close and reopen this page.',
                          ),
                        ),
                      ],
                      if (preview != null && _current) ...[
                        const SizedBox(height: 20),
                        Semantics(
                          liveRegion: true,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(zh ? '服务商确认的地址' : 'Verified address'),
                              Text(
                                preview.email,
                                textDirection: TextDirection.ltr,
                              ),
                              if (preview.displayName?.isNotEmpty == true)
                                Text(preview.displayName!),
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          zh ? '保存前会再次核验；若地址或身份已改变，请重新验证。' : 'The provider is checked again before saving. Reverify if the address or identity changes.',
                        ),
                        CupertinoButton.filled(
                          key: const ValueKey('apply-oauth-identity'),
                          onPressed: !_busy && !_mustVerify ? _apply : null,
                          child: Text(
                            zh ? '使用已验证的邮箱信息' : 'Use verified mailbox details',
                          ),
                        ),
                      ],
                      if (_busy) ...[
                        const SizedBox(height: 16),
                        CupertinoActivityIndicator(
                          animating: ModalRoute.isCurrentOf(context) ?? true,
                        ),
                      ],
                      if (_failed && _current) ...[
                        const SizedBox(height: 16),
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            zh ? '无法完成邮箱核验或保存，请重新验证。账户可能已改变，或需要重新授权。' : 'Mailbox verification or saving failed. Verify again; the account may have changed or need renewed authorization.',
                          ),
                        ),
                      ],
                      const SizedBox(height: 16),
                      CupertinoButton(
                        key: const ValueKey('retry-oauth-identity'),
                        foregroundColor: ink,
                        onPressed: _current && !_busy ? _verify : null,
                        child: Text(zh ? '重新验证' : 'Verify again'),
                      ),
                      CupertinoButton(
                        key: const ValueKey('close-oauth-identity'),
                        foregroundColor: ink,
                        onPressed: !_busy || _invalid
                            ? () => Navigator.pop(context)
                            : null,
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
