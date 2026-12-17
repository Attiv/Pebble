import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_tokens.dart';
import 'pebble_touch.dart';

bool hasServerDrafts(String provider) =>
    const {'gmail', 'imap', 'outlook'}.contains(provider);

class DraftSource extends StatelessWidget {
  const DraftSource({
    super.key,
    required this.email,
    required this.server,
    this.onSwitch,
  });
  final String email;
  final bool server;
  final VoidCallback? onSwitch;

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = PebbleColors.text.resolveFrom(context);
    final muted = PebbleColors.textSecondary.resolveFrom(context);
    final paper = PebbleColors.card.resolveFrom(context);
    Widget tab(bool remote) {
      final selected = server == remote;
      return Expanded(
        child: Semantics(
          selected: selected,
          child: CupertinoButton(
            key: remote && !server
                ? const ValueKey('browse-server-drafts')
                : null,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
            minimumSize: Size(0, PebbleTouch.enabled ? 48 : 34),
            color: selected ? paper : null,
            disabledColor: selected ? paper : const Color(0x00000000),
            borderRadius: BorderRadius.circular(PebbleRadius.lg),
            onPressed: selected ? null : onSwitch,
            child: Text(
              remote ? (zh ? '服务器' : 'Server') : (zh ? '本机' : 'On device'),
              style: TextStyle(
                color: selected ? ink : muted,
                fontSize: 14,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            email,
            textDirection: TextDirection.ltr,
            style: TextStyle(color: muted, fontSize: 14),
          ),
          if (server || onSwitch != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: PebbleColors.secondaryFill.resolveFrom(context),
                borderRadius: BorderRadius.circular(PebbleRadius.control),
              ),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [tab(false), tab(true)],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class DraftListRow extends StatelessWidget {
  const DraftListRow({
    super.key,
    required this.to,
    required this.subject,
    required this.onOpen,
    this.onMore,
    this.preview,
    this.attachments = 0,
    this.remote = false,
  });
  final List<String> to;
  final String subject;
  final String? preview;
  final int attachments;
  final VoidCallback? onOpen, onMore;
  final bool remote;

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final ink = PebbleColors.text.resolveFrom(context);
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final accent = PebbleTouch.ink(
      PebbleColors.accent.resolveFrom(context),
      PebbleColors.card.resolveFrom(context),
    );
    final touch = PebbleTouch.enabled;
    final title = subject.trim().isEmpty
        ? (zh ? '无主题' : 'No subject')
        : subject;
    final body = preview == null
        ? ''
        : preview!.characters
              .take(160)
              .toString()
              .trim()
              .replaceAll(RegExp(r'\s+'), ' ');
    final action = remote
        ? (zh ? '恢复并继续写' : 'Recover & edit')
        : (zh ? '继续写' : 'Continue');
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: PebbleColors.border.resolveFrom(context),
            width: .5,
          ),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: CupertinoButton(
              alignment: AlignmentDirectional.centerStart,
              padding: const EdgeInsets.symmetric(vertical: 14),
              onPressed: onOpen,
              child: LayoutBuilder(
                builder: (context, box) {
                  final narrow =
                      box.maxWidth < (remote ? 320 : 236) ||
                      MediaQuery.textScalerOf(context).scale(14) > 18;
                  final label = Text(
                    action,
                    style: TextStyle(
                      fontSize: touch ? 14 : 13,
                      fontWeight: FontWeight.w600,
                      color: onOpen == null ? secondary : accent,
                    ),
                  );
                  final recipient = Text(
                    to.isEmpty
                        ? (zh ? '待添加收件人' : 'Add recipient')
                        : to.join(', '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: to.isEmpty ? secondary : ink,
                      fontSize: touch ? 16 : 14,
                      fontWeight: FontWeight.w600,
                    ),
                  );
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (narrow)
                        recipient
                      else
                        Row(
                          children: [
                            Expanded(child: recipient),
                            const SizedBox(width: 10),
                            label,
                          ],
                        ),
                      const SizedBox(height: 4),
                      Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: ink, fontSize: touch ? 15 : 14),
                      ),
                      if (body.isNotEmpty || attachments > 0) ...[
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                body,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: secondary,
                                  fontSize: touch ? 14 : 13,
                                ),
                              ),
                            ),
                            if (attachments > 0) ...[
                              const SizedBox(width: 8),
                              Icon(
                                CupertinoIcons.paperclip,
                                size: 15,
                                color: secondary,
                                semanticLabel: zh ? '附件' : 'Attachments',
                              ),
                              Text(
                                ' $attachments',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: secondary,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                      if (narrow) ...[const SizedBox(height: 8), label],
                    ],
                  );
                },
              ),
            ),
          ),
          if (onMore != null)
            CupertinoButton(
              minimumSize: const Size(48, 48),
              padding: EdgeInsets.zero,
              onPressed: onMore,
              child: Icon(
                CupertinoIcons.ellipsis,
                size: 21,
                color: secondary,
                semanticLabel: zh ? '更多操作：$title' : 'More actions: $title',
              ),
            ),
        ],
      ),
    );
  }
}
