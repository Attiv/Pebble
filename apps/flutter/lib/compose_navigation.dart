import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';

import 'compose_page.dart';
import 'mail_actions.dart';
import 'profile_editing_consent.dart';
import 'rust_api.dart';

Future<bool> authorizeCompose(
  BuildContext context,
  String directory,
  ProfileMailActions actions,
) async {
  final zh = Localizations.localeOf(context).languageCode == 'zh';
  return allowProfileChanges(
    context: context,
    actions: actions,
    directory: directory,
    isCurrent: () => context.mounted,
    explanation: zh ? '草稿和附件需要编辑当前资料库的权限；发送仍由你确认。可在「设置 → 本机资料库」撤销已记住的授权。' : 'Drafts and attachments need editing access to this library. Sending still requires your action. Revoke a remembered choice in Settings → Local library.',
  );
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
          returnAfterConfirmedSend: Platform.isMacOS,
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
