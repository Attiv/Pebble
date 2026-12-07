import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'account_colors.dart';

class AccountColorEditor extends StatefulWidget {
  const AccountColorEditor({
    super.key,
    required this.email,
    required this.initialColor,
    required this.current,
    required this.isCurrent,
    required this.authorize,
    required this.save,
  });

  final String email;
  final String? initialColor;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final Future<bool> Function() authorize;
  final Future<void> Function(String) save;

  @override
  State<AccountColorEditor> createState() => _AccountColorEditorState();
}

class _AccountColorEditorState extends State<AccountColorEditor> {
  late final _hex = TextEditingController(text: widget.initialColor ?? '');
  var _saving = false;
  var _confirming = false;
  var _invalid = false;
  var _failed = false;
  bool get _current => widget.current.value && widget.isCurrent();
  bool get _dirty => _hex.text != (widget.initialColor ?? '');

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _resetFeedback() {
    _invalid = false;
    _failed = false;
  }

  Future<void> _cancel() async {
    if (_saving || _confirming) return;
    _confirming = true;
    try {
      final zh = Localizations.localeOf(context).languageCode == 'zh';
      if (_dirty && _current) {
        final discard = await showCupertinoDialog<bool>(
          context: context,
          builder: (context) => CupertinoAlertDialog(
            title: Text(zh ? '放弃颜色更改？' : 'Discard color changes?'),
            actions: [
              CupertinoDialogAction(
                isDefaultAction: true,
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
      if (mounted) Navigator.pop(context);
    } finally {
      _confirming = false;
    }
  }

  Future<void> _save() async {
    if (_saving || _confirming || !_current || !_dirty) return;
    if (savedAccountColor(_hex.text) == null) {
      setState(() {
        _invalid = true;
        _failed = false;
      });
      return;
    }
    final color = _hex.text;
    setState(() {
      _saving = true;
      _resetFeedback();
    });
    try {
      if (!await widget.authorize() || !mounted || !_current) return;
      await widget.save(color);
      if (mounted && _current) Navigator.pop(context, color);
    } catch (_) {
      if (mounted && _current) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final ink = CupertinoColors.label.resolveFrom(context);
    return ValueListenableBuilder(
      valueListenable: widget.current,
      builder: (context, _, _) => PopScope(
        canPop: !_saving && !_dirty,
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
                            zh ? '账户颜色' : 'Account color',
                            style: CupertinoTheme.of(context)
                                .textTheme
                                .navTitleTextStyle,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(widget.email, textDirection: TextDirection.ltr),
                        const SizedBox(height: 16),
                        Text(
                          zh ? '选择预设或输入 #RRGGBB。此操作只保存账户颜色。' : 'Choose a preset or enter #RRGGBB. This saves only the account color.',
                        ),
                        if (!_current)
                          Text(
                            zh ? '原账户已不可用，请关闭后重新打开。' : 'The original account is unavailable. Close and reopen this page.',
                          ),
                        const SizedBox(height: 16),
                        Semantics(
                          label: zh ? '账户颜色十六进制值' : 'Account color hex',
                          child: CupertinoTextField(
                            key: const ValueKey('account-color-hex'),
                            controller: _hex,
                            enabled: _current && !_saving,
                            maxLength: 7,
                            autocorrect: false,
                            enableSuggestions: false,
                            textDirection: TextDirection.ltr,
                            placeholder: '#22c55e',
                            padding: const EdgeInsets.all(12),
                            onChanged: (_) => setState(_resetFeedback),
                          ),
                        ),
                        const SizedBox(height: 16),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final hex in accountColorPresets)
                              Semantics(
                                label: zh ? '使用颜色 $hex' : 'Use color $hex',
                                button: true,
                                selected: _hex.text.toLowerCase() == hex,
                                child: CupertinoButton(
                                  key: ValueKey('account-color-$hex'),
                                  padding: const EdgeInsets.all(8),
                                  onPressed: _current && !_saving
                                      ? () {
                                          _hex.text = hex;
                                          setState(_resetFeedback);
                                        }
                                      : null,
                                  child: Container(
                                    width: 28,
                                    height: 28,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: savedAccountColor(hex),
                                      border: Border.all(color: ink),
                                    ),
                                    child: _hex.text.toLowerCase() == hex
                                        ? Icon(
                                            CupertinoIcons.check_mark,
                                            size: 18,
                                            color:
                                                savedAccountColor(hex)!
                                                        .computeLuminance() >
                                                    .179
                                                ? CupertinoColors.black
                                                : CupertinoColors.white,
                                          )
                                        : null,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        if (_invalid || _failed)
                          Padding(
                            padding: const EdgeInsets.only(top: 16),
                            child: Semantics(
                              liveRegion: true,
                              child: Text(
                                _invalid
                                    ? (zh
                                          ? '请输入 # 后跟六位十六进制数字。'
                                          : 'Enter # followed by six hexadecimal digits.')
                                    : (zh
                                          ? '无法保存颜色。请重试，或关闭后刷新账户。'
                                          : 'Could not save the color. Retry, or close and refresh accounts.'),
                              ),
                            ),
                          ),
                        const SizedBox(height: 20),
                        CupertinoButton.filled(
                          key: const ValueKey('save-account-color'),
                          foregroundColor: const Color(0xff1e1e1e),
                          onPressed: _current && !_saving && _dirty
                              ? _save
                              : null,
                          child: Text(
                            _saving
                                ? (zh ? '正在保存…' : 'Saving…')
                                : (zh ? '保存颜色' : 'Save color'),
                          ),
                        ),
                        CupertinoButton(
                          key: const ValueKey('cancel-account-color'),
                          foregroundColor: ink,
                          onPressed: _saving ? null : _cancel,
                          child: Text(
                            _current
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
      ),
    );
  }
}
