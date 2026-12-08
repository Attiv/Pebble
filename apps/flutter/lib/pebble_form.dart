import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_tokens.dart';

/// 表单套件（2026-12-08）。
///
/// 此前各编辑页各自写「裸标签 + 默认边框输入框 + 蓝色文字按钮」，既不统一
/// 也没有层级。这里给所有设置/编辑页一套共用的分组卡片、行与输入框，
/// 页面只负责往里放内容。
///
/// 约定：强调色只出现在主操作与选中态；危险操作只有终局动作才用红色。

/// 分组标题 + 卡片 + 脚注。
class PebbleFormGroup extends StatelessWidget {
  const PebbleFormGroup({
    super.key,
    this.title,
    this.footnote,
    required this.children,
  });

  final String? title;
  final String? footnote;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final hair = PebbleColors.border.resolveFrom(context);
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) rows.add(Container(height: 0.5, color: hair));
      rows.add(children[i]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 20, 6, 8),
            child: Text(
              title!,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.4,
                color: secondary,
              ),
            ),
          ),
        Container(
          decoration: BoxDecoration(
            color: PebbleColors.card.resolveFrom(context),
            border: Border.all(color: hair),
            borderRadius: BorderRadius.circular(PebbleRadius.card),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(children: rows),
        ),
        if (footnote != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 8, 6, 0),
            child: Text(
              footnote!,
              style: TextStyle(fontSize: 13, height: 1.5, color: secondary),
            ),
          ),
      ],
    );
  }
}

/// 卡片内的一行：上方小标签 + 下方输入框。
class PebbleFormField extends StatelessWidget {
  const PebbleFormField({
    super.key,
    required this.label,
    required this.controller,
    this.fieldKey,
    this.placeholder,
    this.secret = false,
    this.enabled = true,
    this.keyboardType,
    this.onChanged,
    this.autocorrect = false,
    this.enableSuggestions = false,
    this.maxLength,
    this.textDirection,
    this.minLines,
    this.maxLines,
  });

  final String label;
  final TextEditingController controller;

  /// 透传给输入框的键，测试与选择器依赖它。
  final Key? fieldKey;
  final String? placeholder;
  final bool secret;
  final bool enabled;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onChanged;
  final bool autocorrect;
  final bool enableSuggestions;

  /// 原页面用到的输入长度上限与方向，透传给输入框。
  final int? maxLength;
  final TextDirection? textDirection;

  /// 多行输入（备注、正文等）原样透传，缺省单行。
  final int? minLines;
  final int? maxLines;

  @override
  Widget build(BuildContext context) {
    final ink = PebbleColors.text.resolveFrom(context);
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: secondary,
            ),
          ),
          const SizedBox(height: 6),
          Semantics(
            label: label,
            child: CupertinoTextField(
              key: fieldKey,
              controller: controller,
              enabled: enabled,
              obscureText: secret,
              autocorrect: autocorrect,
              enableSuggestions: enableSuggestions,
              enableIMEPersonalizedLearning: false,
              maxLength: maxLength,
              textDirection: textDirection,
              // 密码框不能多行；其余情况原样透传（缺省即单行）。
              minLines: secret ? null : minLines,
              maxLines: secret ? 1 : maxLines,
              keyboardType: keyboardType,
              placeholder: placeholder,
              placeholderStyle: TextStyle(
                fontSize: 14,
                color: PebbleColors.textTertiary.resolveFrom(context),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: PebbleColors.sunken.resolveFrom(context),
                borderRadius: BorderRadius.circular(PebbleRadius.control),
                border: Border.all(
                  color: PebbleColors.border.resolveFrom(context),
                ),
              ),
              style: TextStyle(fontSize: 15, color: ink),
              onChanged: onChanged,
            ),
          ),
        ],
      ),
    );
  }
}

/// 卡片内的一行：标题（可带说明）+ 尾随开关。
class PebbleFormSwitchRow extends StatelessWidget {
  const PebbleFormSwitchRow({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.subtitle,
  });

  final String label;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final ink = PebbleColors.text.resolveFrom(context);
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: TextStyle(fontSize: 15, color: ink)),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    style: TextStyle(fontSize: 12, color: secondary),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),
          CupertinoSwitch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}

/// 卡片内的一行可点操作：标题 + 右侧值 + 图标。
class PebbleFormActionRow extends StatelessWidget {
  const PebbleFormActionRow({
    super.key,
    required this.label,
    required this.onPressed,
    this.actionKey,
    this.value,
    this.icon,
    this.destructive = false,
  });

  final String label;

  /// 透传给按钮的键，测试与选择器依赖它。
  final Key? actionKey;
  final VoidCallback? onPressed;
  final String? value;
  final IconData? icon;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final ink = PebbleColors.text.resolveFrom(context);
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final tertiary = PebbleColors.textTertiary.resolveFrom(context);
    return CupertinoButton(
      key: actionKey,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      minimumSize: const Size(0, 48),
      alignment: AlignmentDirectional.centerStart,
      onPressed: onPressed,
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 15,
                color: onPressed == null
                    ? tertiary
                    : destructive
                    ? PebbleColors.danger
                    : ink,
              ),
            ),
          ),
          if (value != null) ...[
            Text(value!, style: TextStyle(fontSize: 14, color: secondary)),
            const SizedBox(width: 6),
          ],
          Icon(icon ?? CupertinoIcons.chevron_forward, size: 15, color: tertiary),
        ],
      ),
    );
  }
}

/// 卡片外的一句说明。
class PebbleFormNote extends StatelessWidget {
  const PebbleFormNote(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(6, 8, 6, 0),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 13,
        height: 1.5,
        color: PebbleColors.textSecondary.resolveFrom(context),
      ),
    ),
  );
}

/// 弹层里的统一标题。
class PebbleFormTitle extends StatelessWidget {
  const PebbleFormTitle(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Semantics(
    header: true,
    child: Text(
      text,
      style: TextStyle(
        fontSize: 17,
        fontWeight: FontWeight.w600,
        color: PebbleColors.text.resolveFrom(context),
      ),
    ),
  );
}

/// 页面里的操作按钮。`primary` 用强调色填充，其余是卡片外的次级按钮。
class PebbleFormButton extends StatelessWidget {
  const PebbleFormButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.buttonKey,
    this.primary = false,
    this.destructive = false,
    this.busy = false,
  });

  final String label;

  /// 透传给内部 `CupertinoButton` 的键；测试按它取按钮本体。
  final Key? buttonKey;
  final VoidCallback? onPressed;
  final bool primary;
  final bool destructive;

  /// 正在执行：按钮禁用并显示指示器。
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final ink = PebbleColors.text.resolveFrom(context);
    final child = busy
        ? const CupertinoActivityIndicator()
        : Text(
            label,
            style: TextStyle(
              fontSize: 15,
              fontWeight: primary ? FontWeight.w600 : FontWeight.w500,
            ),
          );
    if (primary) {
      return SizedBox(
        width: double.infinity,
        child: CupertinoButton.filled(
          key: buttonKey,
          onPressed: busy ? null : onPressed,
          borderRadius: BorderRadius.circular(PebbleRadius.control),
          child: child,
        ),
      );
    }
    return SizedBox(
      width: double.infinity,
      child: CupertinoButton(
        key: buttonKey,
        onPressed: busy ? null : onPressed,
        color: PebbleColors.sunken.resolveFrom(context),
        borderRadius: BorderRadius.circular(PebbleRadius.control),
        foregroundColor: onPressed == null
            ? PebbleColors.textTertiary.resolveFrom(context)
            : destructive
            ? PebbleColors.danger
            : ink,
        child: child,
      ),
    );
  }
}

/// 操作结果/错误提示行（朗读器实时播报）。
class PebbleFormStatus extends StatelessWidget {
  const PebbleFormStatus(this.text, {super.key, this.error = false});

  final String text;
  final bool error;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(6, 10, 6, 0),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 13,
          height: 1.5,
          color: error
              ? PebbleColors.danger
              : PebbleColors.textSecondary.resolveFrom(context),
        ),
      ),
    ),
  );
}

/// 表单页统一的内容容器：限宽、居中、留出底部安全间距。
class PebbleFormBody extends StatelessWidget {
  const PebbleFormBody({
    super.key,
    required this.children,
    this.maxWidth = 680,
    this.padding = const EdgeInsets.fromLTRB(20, 12, 20, 32),
  });

  final List<Widget> children;
  final double maxWidth;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: ListView(
          padding: padding,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ],
        ),
      ),
    ),
  );
}
