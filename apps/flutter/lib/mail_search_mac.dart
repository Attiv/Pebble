part of 'mail_search_page.dart';

abstract final class _MacSearchStyle {
  static Color primaryInk(BuildContext context) => CupertinoColors.white;
  static Color primaryFill(BuildContext context) =>
      PebbleTouch.ink(PebbleColors.accent.resolveFrom(context),CupertinoColors.white);
}

/// Two rails: a command field followed by query scope/options, then results.
/// The query controller, focus nodes and lazy message list belong to the page:
/// they must not be recreated when a window resizes or filters are expanded.
class _MacSearchHeader extends StatelessWidget {
  const _MacSearchHeader({
    required this.chinese,
    required this.field,
    required this.scope,
    required this.submit,
    required this.toggle,
    required this.advanced,
    required this.filters,
    required this.onRebuild,
    required this.controlsBusy,
    required this.rebuilding,
    required this.indexStatus,
    required this.hasAccounts,
    required this.validScope,
    required this.loading,
    required this.failed,
    required this.resultCount,
    required this.hasMore,
  });

  final bool chinese,
      advanced,
      controlsBusy,
      rebuilding,
      hasAccounts,
      validScope,
      loading,
      failed,
      hasMore;
  final int? resultCount;
  final String? indexStatus;
  final VoidCallback? onRebuild;
  final Widget field, scope, submit, toggle;
  final Widget? filters;

  @override
  Widget build(BuildContext context) {
    String label(String en, String zh) => chinese ? zh : en;
    final ink = PebbleColors.text.resolveFrom(context);
    final muted = PebbleColors.textSecondary.resolveFrom(context);
    final rule = PebbleColors.border.resolveFrom(context);
    final n = resultCount;
    final hasResults = !loading && !failed && n != null && n > 0;
    Widget heading(String text) => Semantics(
      header: true,
      child: Text(
        text,
        style: TextStyle(
          fontSize: 24,
          height: 1.18,
          letterSpacing: -.6,
          fontWeight: FontWeight.w700,
          color: ink,
        ),
      ),
    );
    final caption = TextStyle(fontSize: 13, height: 1.4, color: muted);
    final maintenance = onRebuild == null
        ? null
        : CupertinoButton(
            key: const ValueKey('rebuild-search-index'),
            sizeStyle: CupertinoButtonSize.small,
            foregroundColor: muted,
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
            onPressed: controlsBusy ? null : onRebuild,
            child: _MacToolLabel(
              icon: CupertinoIcons.arrow_clockwise,
              label: rebuilding
                  ? label('Rebuilding index…', '正在重建索引…')
                  : label('Rebuild index', '重建索引'),
            ),
          );
    return ColoredBox(
      color: PebbleColors.main.resolveFrom(context),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(22, 18, 22, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            heading(label('Search mail', '搜索邮件')),
            const SizedBox(height: 14),
            LayoutBuilder(
              builder: (context, box) {
                final scaled = MediaQuery.textScalerOf(context).scale(14) / 14;
                if (box.maxWidth < 350 * scaled) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      field,
                      const SizedBox(height: 6),
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: submit,
                      ),
                    ],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: field),
                    const SizedBox(width: 8),
                    submit,
                  ],
                );
              },
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                scope,
                Semantics(expanded: advanced, child: toggle),
              ],
            ),
            if (filters != null) ...[
              const SizedBox(height: 12),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: PebbleColors.sunken.resolveFrom(context),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      filters!,
                      if (maintenance != null) ...[
                        const SizedBox(height: 6),
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: maintenance,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
            if (indexStatus != null)
              Semantics(
                liveRegion: true,
                child: Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(indexStatus!, style: caption),
                ),
              ),
            const SizedBox(height: 16),
            ColoredBox(color: rule, child: const SizedBox(height: 1)),
            if (hasResults) ...[
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Semantics(
                  liveRegion: true,
                  child: OverflowBar(
                    alignment: MainAxisAlignment.spaceBetween,
                    overflowAlignment: OverflowBarAlignment.start,
                    children: [
                      Text(
                        chinese
                            ? '搜索结果 · $n${hasMore ? '+' : ''} 封'
                            : '$n${hasMore ? '+' : ''} ${n == 1 && !hasMore ? 'result' : 'results'}',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: ink,
                        ),
                      ),
                      Text(
                        label('Sorted by relevance', '按相关性排序'),
                        style: caption,
                      ),
                    ],
                  ),
                ),
              ),
            ] else if (loading) ...[
              Semantics(
                liveRegion: true,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Wrap(
                    spacing: 10,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      const CupertinoActivityIndicator(),
                      Text(
                        label('Searching this library…', '正在搜索本机资料库…'),
                        style: caption,
                      ),
                    ],
                  ),
                ),
              ),
            ] else ...[
              _MacSearchState(
                icon: !hasAccounts
                    ? CupertinoIcons.tray
                    : (failed || !validScope)
                    ? CupertinoIcons.exclamationmark_circle
                    : (n == 0
                          ? CupertinoIcons.search
                          : CupertinoIcons.doc_text_search),
                title: !hasAccounts
                    ? label('No mailboxes to search', '还没有可搜索的邮箱')
                    : !validScope
                    ? label('Choose a mailbox', '请选择邮箱')
                    : failed
                    ? label('Search unavailable', '暂时无法搜索')
                    : n == 0
                    ? label('No matching messages', '没有找到匹配的邮件')
                    : label('Find a message', '查找邮件'),
                detail: !hasAccounts
                    ? label(
                        'Add an account to search its downloaded mail.',
                        '添加账户后，就能搜索已下载到本机的邮件。',
                      )
                    : !validScope
                    ? label(
                        'Select an available mailbox or search all mailboxes.',
                        '请选择一个可用邮箱，或搜索所有邮箱。',
                      )
                    : failed
                    ? label(
                        onRebuild == null
                            ? 'Check your filters and use YYYY-MM-DD for dates.'
                            : 'Check your filters and dates (YYYY-MM-DD). If this continues, rebuild the local index under Filters.',
                        onRebuild == null
                            ? '请检查筛选条件和日期格式（YYYY-MM-DD）。'
                            : '请检查筛选条件和日期格式（YYYY-MM-DD）。如仍失败，请在筛选条件中重建索引。',
                      )
                    : n == 0
                    ? label(
                        'Try a shorter phrase, change the mailbox, or use fewer filters.',
                        '试试较短的关键词，切换邮箱，或减少筛选条件。',
                      )
                    : label(
                        'Search by subject, sender, or a phrase from the message.',
                        '输入主题、发件人，或邮件正文里的一句话。',
                      ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _MacSearchState extends StatelessWidget {
  const _MacSearchState({
    required this.icon,
    required this.title,
    required this.detail,
  });
  final IconData icon;
  final String title, detail;
  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 32),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ExcludeSemantics(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: PebbleColors.sunken.resolveFrom(context),
                    borderRadius: BorderRadius.circular(PebbleRadius.card),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(11),
                    child: Icon(
                      icon,
                      size: 26,
                      color: PebbleColors.textSecondary.resolveFrom(context),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                title,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: PebbleColors.text.resolveFrom(context),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                detail,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.45,
                  color: PebbleColors.textSecondary.resolveFrom(context),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _MacToolLabel extends StatelessWidget {
  const _MacToolLabel({
    required this.icon,
    required this.label,
    this.disclosure = false,
  });
  final IconData icon;
  final String label;
  final bool disclosure;
  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      ExcludeSemantics(child: Icon(icon, size: 15)),
      const SizedBox(width: 6),
      Flexible(
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 13),
        ),
      ),
      if (disclosure) ...[
        const SizedBox(width: 5),
        const ExcludeSemantics(
          child: Icon(CupertinoIcons.chevron_down, size: 10),
        ),
      ],
    ],
  );
}
