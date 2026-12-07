import 'package:cupertino_ui/cupertino_ui.dart';

import 'mail_actions.dart';

Future<bool> allowProfileChanges({
  required BuildContext context,
  required ProfileMailActions actions,
  required String directory,
  required bool Function() isCurrent,
}) async {
  if (!context.mounted || !isCurrent()) return false;
  if (!actions.authorized) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final allow = await showCupertinoDialog<bool>(
      context: context,
      barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
      builder: (dialog) => CupertinoAlertDialog(
        title: Text(zh ? '允许编辑此资料库？' : 'Allow editing this profile?'),
        content: Text(
          zh ? '请先关闭使用同一资料库的原客户端。更改保存在当前资料库，已有邮件更改会在应用运行时重试。' : 'Close the other client using this profile first. Changes are saved to this profile, and saved mail changes are retried while the app runs.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(zh ? '取消' : 'Cancel'),
          ),
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog, isCurrent()),
            child: Text(zh ? '允许编辑' : 'Allow editing'),
          ),
        ],
      ),
    );
    if (allow != true || !isCurrent()) return false;
  }
  return await actions.authorize(expectedDirectory: directory) && isCurrent();
}
