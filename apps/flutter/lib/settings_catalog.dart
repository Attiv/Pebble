import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_touch.dart';
import 'pebble_tokens.dart';

/// An index of user tasks. Phone: a native drill-in. Large windows: a contents
/// column that stays in place, with the selected workspace alongside.
enum SettingsChapter {
  accounts(
    '邮箱与服务',
    'Accounts and services',
    '登录、备份、隐私、AI 与翻译',
    'Sign-in, backups, privacy, AI and translation',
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
    '语言、主题、阅读体验与快捷键',
    'Language, theme, reader and shortcuts',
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

class SettingsCatalog extends StatefulWidget {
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
  State<SettingsCatalog> createState() => _SettingsCatalogState();
}

class _SettingsCatalogState extends State<SettingsCatalog> {
  String query = '';

  bool matches(SettingsChapter item) {
    if (!widget.items.contains(item)) return false;
    if (query.isEmpty) return true;
    final extra = switch (item) {
      SettingsChapter.accounts => '账户 标签 密码 添加 规则 网络 代理 webdav gmail outlook smtp imap password rules proxy',
      SettingsChapter.display => '中文 英文 系统 背景 图片 english chinese background',
      SettingsChapter.library => '授权 只读 权限 pending read only',
      SettingsChapter.system => '托盘 登录 自启 tray login',
      SettingsChapter.alerts => '推送 push',
      SettingsChapter.about => '日志 版本 检查更新 logs update',
      SettingsChapter.sync => '收信 轮询 前台 自动 下载 poll foreground',
    };
    return '${item.zh} ${item.en} ${item.zhHint} ${item.enHint} $extra'
        .toLowerCase()
        .contains(query);
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final wide = widget.sidebar;
    final muted = PebbleColors.textSecondary.resolveFrom(context);
    final line = PebbleColors.border.resolveFrom(context);
    final ink = PebbleColors.text.resolveFrom(context);
    final accent = PebbleTouch.ink(
      PebbleColors.accent.resolveFrom(context),
      PebbleColors.sidebar.resolveFrom(context),
    );
    Widget row(SettingsChapter item) {
      final active = wide && item == widget.selected;
      return Semantics(
        selected: wide ? active : null,
        child: CupertinoButton(
          key: ValueKey('settings-chapter-${item.name}'),
          minimumSize: Size(0, PebbleTouch.enabled ? 48 : 40),
          padding: EdgeInsets.symmetric(
            horizontal: wide ? 11 : 14,
            vertical: wide ? 10 : 13,
          ),
          color: active
              ? PebbleColors.sidebarActive.resolveFrom(context)
              : null,
          foregroundColor: ink,
          borderRadius: BorderRadius.circular(PebbleRadius.lg),
          onPressed: () {
            FocusScope.of(context).unfocus();
            widget.onChoose(item);
          },
          child: Row(
            children: [
              Icon(
                item.icon,
                size: wide ? 17 : 20,
                color: active ? accent : muted,
              ),
              SizedBox(width: wide ? 10 : 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.label(zh),
                      style: TextStyle(
                        fontSize: wide ? 14 : 16,
                        fontWeight: active || !wide
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: active ? accent : ink,
                      ),
                    ),
                    if (!wide || query.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        item.hint(zh),
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.35,
                          color: muted,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (!wide)
                Icon(CupertinoIcons.chevron_forward, size: 14, color: muted),
            ],
          ),
        ),
      );
    }

    Widget group(String name, List<SettingsChapter> chapters) {
      final items = chapters.where(matches).toList();
      if (items.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(bottom: PebbleSpace.groupGap),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(wide ? 11 : 4, 0, 4, 7),
              child: Semantics(
                header: true,
                child: Text(
                  name,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: muted,
                  ),
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                color: wide ? null : PebbleColors.card.resolveFrom(context),
                borderRadius: BorderRadius.circular(PebbleRadius.xxl),
              ),
              child: Column(
                children: [
                  for (final (i, item) in items.indexed) ...[
                    if (!wide && i > 0)
                      Padding(
                        padding: const EdgeInsetsDirectional.only(start: 48),
                        child: Container(height: .5, color: line),
                      ),
                    row(item),
                  ],
                ],
              ),
            ),
          ],
        ),
      );
    }

    return ListView(
      key: PageStorageKey('settings-index-$wide'),
      primary: false,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: EdgeInsets.fromLTRB(wide ? 12 : 16, 20, wide ? 12 : 16, 24),
      children: [
        Padding(
          padding: EdgeInsets.only(left: wide ? 10 : 0, bottom: 16),
          child: Semantics(
            header: true,
            child: Text(
              zh ? '设置' : 'Settings',
              style: TextStyle(
                color: ink,
                fontSize: wide ? 21 : 26,
                fontWeight: FontWeight.w700,
                letterSpacing: -.4,
              ),
            ),
          ),
        ),
        CupertinoSearchTextField(
          key: const ValueKey('settings-filter'),
          placeholder: zh ? '搜索设置' : 'Search settings',
          style: TextStyle(color: ink, fontSize: wide ? 14 : 16),
          onChanged: (value) =>
              setState(() => query = value.trim().toLowerCase()),
        ),
        const SizedBox(height: PebbleSpace.groupGap),
        if (query.isNotEmpty)
          if (!widget.items.any(matches))
            Text(
              zh ? '没有匹配的设置' : 'No matching settings',
              style: TextStyle(color: muted, fontSize: 14),
            )
          else
            group(zh ? '相关设置' : 'Matches', widget.items)
        else ...[
          group(zh ? '邮箱' : 'Mail', [
            SettingsChapter.accounts,
            SettingsChapter.sync,
            SettingsChapter.alerts,
          ]),
          group(zh ? '此设备' : 'On this device', [
            SettingsChapter.display,
            SettingsChapter.library,
            SettingsChapter.system,
          ]),
          group(zh ? '支持' : 'Support', [SettingsChapter.about]),
        ],
      ],
    );
  }
}
