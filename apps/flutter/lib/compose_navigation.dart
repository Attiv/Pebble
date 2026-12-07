import 'package:cupertino_ui/cupertino_ui.dart';

import 'compose_page.dart';
import 'mail_actions.dart';
import 'rust_api.dart';

Future<bool> authorizeCompose(
  BuildContext context,
  String directory,
  ProfileMailActions actions,
) async {
  if (!actions.authorized) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final allow = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: Text(zh ? '允许编辑此资料库？' : 'Allow editing this profile?'),
        content: Text(
          zh ? '请先关闭使用此资料库的原客户端。草稿、附件和发送操作需要编辑权限，已有待处理邮件更改也会重试。' : 'Close the other client using this profile first. Drafts, attachments and sending need editing access. Existing saved mail changes will also retry.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: Text(zh ? '取消' : 'Cancel'),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: Text(zh ? '允许编辑' : 'Allow editing'),
          ),
        ],
      ),
    );
    if (allow != true || !context.mounted) return false;
  }
  return actions.authorize(expectedDirectory: directory);
}

Future<bool> openComposePage({
  required BuildContext context,
  required String directory,
  required AccountSummary account,
  required ProfileMailActions actions,
  ComposeDraft initial = emptyComposeDraft,
  ReplyIntent? intent,
  String? folderId,
  String? messageId,
  bool Function()? isCurrent,
}) async {
  bool current() => context.mounted && isCurrent?.call() != false;
  try {
    if (!await authorizeCompose(context, directory, actions) || !current()) {
      return false;
    }
    final draft = intent == null
        ? initial
        : await actions.prepareReply(
            directory: directory,
            accountId: account.id,
            folderId: folderId,
            messageId: messageId!,
            intent: intent,
            isCurrent: current,
          );
    if (!context.mounted || !current()) {
      if (intent != null) {
        for (final attachment in draft.attachments) {
          try {
            await actions.cleanupComposeFile(
              directory: directory,
              accountId: account.id,
              attachmentId: attachment.id,
            );
          } catch (_) {}
        }
      }
      return false;
    }
    await Navigator.of(context, rootNavigator: true).push<void>(
      CupertinoPageRoute(
        builder: (_) => ComposePage(
          directory: directory,
          account: account,
          actions: actions,
          initial: draft,
          intent: intent,
        ),
      ),
    );
    return true;
  } catch (_) {
    if (!context.mounted || !current()) return false;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    await showCupertinoDialog<void>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: Text(zh ? '无法打开写信窗口' : 'Compose unavailable'),
        content: Text(
          zh
              ? '请检查资料库权限和邮件状态后重试。'
              : 'Check profile access and the message state, then retry.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context),
            child: Text(zh ? '关闭' : 'Close'),
          ),
        ],
      ),
    );
    return false;
  }
}
