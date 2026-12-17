import 'package:cupertino_ui/cupertino_ui.dart';

import 'mail_actions.dart';

enum _EditChoice { once, remember }

final _pending = Expando<Map<String, Future<bool>>>();

/// Coalesces simultaneous requests for this exact writer and library; a
/// remembered decision still goes through native validation and the writer lease.
Future<bool> allowProfileChanges({
  required BuildContext context,
  required ProfileMailActions actions,
  required String directory,
  required bool Function() isCurrent,
  VoidCallback? onUnavailable,
  String? explanation,
}) async {
  bool current() => context.mounted && isCurrent();
  if (!current()) return false;
  final pending = _pending[actions] ??= {};
  Future<bool> run() async {
    if (actions.authorized ||
        (actions.supportsRememberedEditing &&
            await actions.authorize(
              expectedDirectory: directory,
              restoreOnly: true,
            ))) {
      if (!current()) return false;
      final opened = await actions.authorize(expectedDirectory: directory);
      if (!opened && current()) onUnavailable?.call();
      return opened;
    }
    if (!current()) return false;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final choice = await showCupertinoDialog<_EditChoice>(
      context: context,
      barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
      builder: (dialog) => CupertinoAlertDialog(
        title: Text(zh ? '允许编辑此资料库？' : 'Allow editing this profile?'),
        content: Text(
          explanation ??
              (zh
                  ? '请先关闭使用同一资料库的其他客户端。编辑只适用于当前资料库，不会自动发送邮件。可在「设置 → 本机资料库」撤销已记住的授权。'
                  : 'Close the other client using this profile first. This allows changes to this library, but does not send mail automatically. Revoke a remembered choice in Settings → Local library.'),
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog),
            child: Text(zh ? '取消' : 'Cancel'),
          ),
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog, _EditChoice.once),
            child: Text(
              actions.supportsRememberedEditing
                  ? (zh ? '仅本次' : 'Just this time')
                  : (zh ? '允许编辑' : 'Allow editing'),
            ),
          ),
          if (actions.supportsRememberedEditing)
            CupertinoDialogAction(
              isDefaultAction: true,
              onPressed: () => Navigator.pop(dialog, _EditChoice.remember),
              child: Text(
                zh ? '允许并在此设备记住' : 'Allow and remember on this device',
              ),
            ),
        ],
      ),
    );
    if (choice == null || !current()) return false;
    final opened = await actions.authorize(expectedDirectory: directory);
    if (!opened) {
      if (current()) onUnavailable?.call();
      return false;
    }
    if (choice == _EditChoice.remember && current()) {
      var saved = false;
      try {
        saved = await actions.rememberEditing(directory);
      } catch (_) {}
      if (!saved && current()) {
        await showCupertinoDialog<void>(
          context: context,
          builder: (dialog) => CupertinoAlertDialog(
            title: Text(
              zh ? '本次已允许，未能记住' : 'Editing allowed for this session only',
            ),
            content: Text(
              zh ? '未能安全储存许可。此会话仍可编辑；下次会再次询问。' : 'The device could not securely save this choice. You can still edit this session.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(dialog),
                child: Text(zh ? '好' : 'OK'),
              ),
            ],
          ),
        );
      }
    }
    return opened;
  }

  final shared = pending[directory] ??= run().whenComplete(() {
    pending.remove(directory);
  });
  return await shared && current();
}
