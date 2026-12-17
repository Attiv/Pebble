// Frozen pre-redesign catalogue; synthetic screenshot comparison only.
import 'package:cupertino_ui/cupertino_ui.dart';

/// An index of user tasks. Phone: a native drill-in. Large windows: a contents
/// column that stays in place, with the selected workspace alongside.
enum SettingsChapter {
  accounts(
    '邮箱与服务',
    'Accounts and services',
    '邮箱身份、登录和服务连接',
    'Mailbox identity, sign-in and connected services',
    CupertinoIcons.person_2,
  ),
  library(
    '本机资料库',
    'Local library',
    '编辑权限与安全状态',
    'Access and local profile status',
    CupertinoIcons.lock_shield,
  ),
  sync(
    '邮件同步',
    'Mail sync',
    '同步方式、状态和重试',
    'Sync mode, status and retries',
    CupertinoIcons.arrow_2_circlepath,
  ),
  alerts(
    '通知与推送',
    'Notifications',
    '本机提醒、系统许可与后台投递',
    'Local alerts, system access and remote delivery',
    CupertinoIcons.bell,
  ),
  display(
    '外观与阅读',
    'Appearance and reading',
    '主题、阅读体验与快捷键',
    'Theme, reader preferences and shortcuts',
    CupertinoIcons.textformat,
  ),
  system(
    '窗口与系统',
    'Window and system',
    '启动、窗口与系统集成',
    'Startup, windows and system integration',
    CupertinoIcons.macwindow,
  ),
  about(
    '关于与检查',
    'About and diagnostics',
    '版本、更新与诊断',
    'Version, updates and diagnostics',
    CupertinoIcons.info_circle,
  );

  const SettingsChapter(this.zh, this.en, this.zhHint, this.enHint, this.icon);
  final String zh, en, zhHint, enHint;
  final IconData icon;
  String label(bool useZh) => useZh ? zh : en;
  String hint(bool useZh) => useZh ? zhHint : enHint;
}

class SettingsCatalog extends StatelessWidget {
  const SettingsCatalog({
    super.key,
    required this.items,
    required this.onChoose,
    this.selected,
    this.sidebar = false,
  });
  final List<SettingsChapter> items;
  final ValueChanged<SettingsChapter> onChoose;
  final SettingsChapter? selected;
  final bool sidebar;
  @override
  Widget build(BuildContext c) {
    final zh = Localizations.localeOf(c).languageCode == 'zh',
        ink = CupertinoColors.label.resolveFrom(c),
        muted = CupertinoColors.secondaryLabel.resolveFrom(c);
    final line = CupertinoColors.separator.resolveFrom(c),
        accent = CupertinoTheme.of(c).primaryColor;
    Widget section(String title, List<SettingsChapter> chapters) {
      final visible = chapters.where(items.contains).toList();
      if (visible.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(bottom: 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
              child: Text(
                title,
                style: TextStyle(
                  color: muted,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                color: CupertinoColors.secondarySystemGroupedBackground
                    .resolveFrom(c),
                borderRadius: BorderRadius.circular(13),
              ),
              child: Column(
                children: [
                  for (final (i, x) in visible.indexed) ...[
                    if (i > 0)
                      Padding(
                        padding: const EdgeInsetsDirectional.only(start: 52),
                        child: ColoredBox(
                          color: line,
                          child: const SizedBox(
                            height: .5,
                            width: double.infinity,
                          ),
                        ),
                      ),
                    Semantics(
                      selected: sidebar ? x == selected : null,
                      button: true,
                      child: CupertinoButton(
                        key: ValueKey('settings-chapter-${x.name}'),
                        padding: EdgeInsets.zero,
                        onPressed: () => onChoose(x),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: sidebar && x == selected
                                ? accent.withValues(alpha: .10)
                                : null,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(
                              13,
                              sidebar ? 11 : 14,
                              12,
                              sidebar ? 11 : 14,
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  x.icon,
                                  size: 21,
                                  color: sidebar && x == selected
                                      ? accent
                                      : muted,
                                ),
                                const SizedBox(width: 13),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        x.label(zh),
                                        style: TextStyle(
                                          color: ink,
                                          fontSize: 16,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      if (!sidebar) ...[
                                        const SizedBox(height: 3),
                                        Text(
                                          x.hint(zh),
                                          style: TextStyle(
                                            color: muted,
                                            fontSize: 13,
                                            height: 1.25,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                if (!sidebar)
                                  Icon(
                                    CupertinoIcons.chevron_forward,
                                    size: 15,
                                    color: muted,
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      );
    }

    return ListView(
      key: PageStorageKey('settings-index-$sidebar'),
      padding: EdgeInsets.fromLTRB(
        sidebar ? 12 : 18,
        18,
        sidebar ? 12 : 18,
        30,
      ),
      children: [
        section(zh ? '邮箱' : 'MAIL', [
          SettingsChapter.accounts,
          SettingsChapter.sync,
          SettingsChapter.alerts,
        ]),
        section(zh ? '此设备' : 'ON THIS DEVICE', [
          SettingsChapter.library,
          SettingsChapter.display,
          SettingsChapter.system,
        ]),
        section(zh ? '支持' : 'SUPPORT', [SettingsChapter.about]),
      ],
    );
  }
}
