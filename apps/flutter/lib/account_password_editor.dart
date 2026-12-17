import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'pebble_secondary.dart';
import 'pebble_touch.dart';
import 'pebble_form.dart';
import 'rust_api.dart';

class AccountPasswordEditor extends StatefulWidget {
  const AccountPasswordEditor({
    super.key,
    required this.email,
    required this.current,
    required this.isCurrent,
    required this.authorize,
    required this.save,
  });

  final String email;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final Future<bool> Function() authorize;
  final Future<void> Function(ManualPasswordSlot, String) save;

  @override
  State<AccountPasswordEditor> createState() => _AccountPasswordEditorState();
}

class _AccountPasswordEditorState extends State<AccountPasswordEditor> {
  final _password = TextEditingController();
  final _repeat = TextEditingController();
  ManualPasswordSlot? _slot;
  var _saving = false;
  var _invalid = false;
  var _failed = false;
  bool get _current => widget.current.value && widget.isCurrent();

  @override
  void initState() {
    super.initState();
    widget.current.addListener(_invalidate);
  }

  void _invalidate() {
    if (!_current) _clearPasswords();
  }

  void _clearPasswords() {
    _password.clear();
    _repeat.clear();
  }

  @override
  void dispose() {
    widget.current.removeListener(_invalidate);
    _password.dispose();
    _repeat.dispose();
    super.dispose();
  }

  void _resetFeedback() {
    _invalid = false;
    _failed = false;
  }

  Future<void> _save() async {
    if (_saving || !_current) return;
    final slot = _slot;
    if (slot == null ||
        _password.text.isEmpty ||
        _password.text != _repeat.text ||
        RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(_password.text)) {
      setState(() {
        _invalid = true;
        _failed = false;
      });
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = true;
      _resetFeedback();
    });
    try {
      if (!await widget.authorize() || !mounted || !_current) return;
      final password = _password.text;
      _clearPasswords();
      await widget.save(slot, password);
      if (mounted && _current) Navigator.pop(context, true);
    } catch (_) {
      if (mounted && _current) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = CupertinoColors.label.resolveFrom(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;

    return ValueListenableBuilder(
      valueListenable: widget.current,
      builder: (context, _, _) => PopScope(
        canPop: !_saving,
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
                          zh ? '更换邮件密码' : 'Replace mail password', section:zh?'账户安全':'Account security', icon: CupertinoIcons.lock),
                        const SizedBox(height: 4),
                        if (!_current)
                          PebbleFormNote(
                            zh
                                ? '原账户已不可用。'
                                : 'The original account is unavailable.',
                          )
                        else ...[
                          PebbleFormNote(widget.email),
                          PebbleFormGroup(
                            footnote: zh
                                ? '只更换所选密码。服务器设置不变，不会连接服务器。'
                                : 'Only the selected password changes. Server settings stay the same; no connection is made.',
                            children: [
                              for (final slot in ManualPasswordSlot.values)
                                Semantics(
                                  checked: _slot == slot,
                                  inMutuallyExclusiveGroup: true,
                                  child: CupertinoButton(
                                    key: ValueKey('password-slot-${slot.name}'),
                                    onPressed: _saving
                                        ? null
                                        : () {
                                            if (_slot == slot) return;
                                            _clearPasswords();
                                            setState(() {
                                              _slot = slot;
                                              _resetFeedback();
                                            });
                                          },
                                    foregroundColor: ink,
                                    alignment: AlignmentDirectional.centerStart,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 12,
                                    ),
                                    minimumSize: const Size(0, 48),
                                    child: Row(
                                      children: [
                                        ExcludeSemantics(
                                          child: Icon(
                                            _slot == slot
                                                ? CupertinoIcons
                                                      .checkmark_circle_fill
                                                : CupertinoIcons.circle,
                                          ),
                                        ),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: Text(
                                            slot == ManualPasswordSlot.incoming
                                                ? (zh
                                                      ? '收信密码'
                                                      : 'Incoming password')
                                                : (zh
                                                      ? '发信密码（SMTP）'
                                                      : 'Outgoing password (SMTP)'),
                                            style: const TextStyle(fontSize: 15),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              PebbleFormField(
                                fieldKey: const ValueKey(
                                  'new-account-password',
                                ),
                                label: zh ? '新密码' : 'New password',
                                controller: _password,
                                secret: true,
                                enabled: !_saving,
                                onChanged: (_) => setState(_resetFeedback),
                              ),
                              PebbleFormField(
                                fieldKey: const ValueKey(
                                  'repeat-account-password',
                                ),
                                label: zh ? '再次输入新密码' : 'Confirm new password',
                                controller: _repeat,
                                secret: true,
                                enabled: !_saving,
                                onChanged: (_) => setState(_resetFeedback),
                              ),
                            ],
                          ),
                          if (_invalid || _failed)
                            Semantics(
                              liveRegion: true,
                              child: PebbleFormNote(
                                _invalid
                                    ? (zh
                                          ? '请选择收信或发信，并输入两次相同的有效密码。'
                                          : 'Select incoming or outgoing and enter the same valid password twice.')
                                    : (zh
                                          ? '未能更换密码。请检查账户和 TLS 设置，然后重新输入密码。'
                                          : 'Could not replace the password. Check the account and TLS settings, then re-enter it.'),
                              ),
                            ),
                          const SizedBox(height: 20),
                          pebblePrimaryButton(
                            context,
                            key: const ValueKey('save-account-password'),
                            onPressed: _saving ? null : _save,
                            child: Text(
                              _saving
                                  ? (zh ? '正在更换…' : 'Replacing…')
                                  : (zh ? '确认更换' : 'Replace password'),
                            ),
                          ),
                        ],
                        CupertinoButton(
                          key: const ValueKey('cancel-account-password'),
                          foregroundColor: ink,
                          onPressed: _saving
                              ? null
                              : () => Navigator.pop(context, false),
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
