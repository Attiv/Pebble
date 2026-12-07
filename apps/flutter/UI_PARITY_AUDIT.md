# Pebble UI 一致性审查报告：旧 Tauri UI → 当前 Flutter UI

> 审查日期：2026-12-06。审查对象：旧 Tauri 桌面 UI（React 19 + Tailwind v4，`old/src/`，从 git 恢复）与当前 Flutter UI（`flutter/lib/` 根下页面层；`lib/src/` 核心层不在审查范围）。
> 证据约定：每条结论给出 `路径:行号`；旧端路径相对 `old/src/`，Flutter 端相对 `flutter/lib/`。判定分四档：**一致 / 近似 / 不一致 / 缺失**。
> 品牌约束依据：`context/PRODUCT.md`——暖中性面 + 陶土 accent `#d4714e`、全平台 Cupertino 语言、不用 Material、与既有客户端 parity 为验收要求。

## 简报纠正（两处）

1. **旧设置是 12 个 Tab，不是 13 个。** `TAB_IDS` 数组与 `SettingsTab` 类型联合均为 12 项，全仓无第 13 个：`features/settings/SettingsView.tsx:16`、`stores/ui.store.ts:16`。本报告按 12 个对照。
2. **`context/.impeccable/review/` 截图并非旧 Tauri UI。** `phone-dark.png` 内文案自述「Flutter 界面基础结构已就绪」，`contacts-turn29/macos-contacts-light.png` 呈现的也是 Flutter 版联系人页（大标题导航栏 + 纯文字行）。本报告仅将其用作 **Flutter 现状** 的旁证（尤其深色纯黑背景、联系人行无头像两点），旧端结论全部以源码为准。

## 总体结论

Flutter 版在**品牌色与导航栏底色**上已对齐（accent `#d4714e`、`#f8f7f5/#1e1e1e`），功能覆盖也基本齐全（含设置 12 个 Tab 的绝大部分落点、8 个同名阅读主题、命令面板、看板、双语/AI 入口）。但**视觉体系层面尚未成文**：Flutter 侧没有设计令牌层——全仓 80 个 Dart 文件中 `Color(0x` 硬编码仅 33 次、显式 `BorderRadius` 仅 4 处、显式 `fontSize` 约 10 处，绝大多数度量继承 Cupertino 默认值（17px 基准的移动密度），而旧 UI 是一套 11–14px 的紧凑桌面密度。结果是：**每个界面「功能都在、长得都不太像」**——行高、字号、选中色、深色底色、动效、反馈组件（Toast/骨架屏）系统性偏移。其中感知最强的五项：深色主背景纯黑（旧 `#141414`）、邮件列表行密度与未读语义、侧边栏信息架构（账户/文件夹树消失）、全站零动效（`Curves.` 全仓 0 次）、无 Toast 反馈。

---

## 1. 令牌对照表

### 1.1 颜色（浅色）

| 旧令牌 | 旧值（证据） | Flutter 当前 | 判定 |
|---|---|---|---|
| `--color-sidebar-bg` | `#f8f7f5`（`styles/index.css:5`） | `barBackgroundColor` 浅色 `#f8f7f5`（`main.dart:135`）；但宽屏侧栏本体无独立底色定义，随 scaffold | 近似 |
| `--color-sidebar-hover` | `#eeedeb`（`styles/index.css:6`） | 未发现任何 hover 底色定义 | **缺失** |
| `--color-sidebar-active` | `#e5e4e2`（`styles/index.css:7`） | 侧栏选中/键盘选中行 = `CupertinoColors.tertiarySystemFill`（`main.dart:1514`、`mailbox_page.dart` 键盘选中同） | 不一致 |
| `--color-titlebar-bg` | `#f8f7f5`（`styles/index.css:8`） | `barBackgroundColor` 同上（`main.dart:134`） | 一致（但无独立标题栏组件，见 2.1） |
| `--color-main-bg` | `#ffffff`（`styles/index.css:9`） | `scaffoldBackgroundColor = CupertinoColors.systemBackground`，浅色即 `#ffffff`（`main.dart:131`） | 一致 |
| `--color-statusbar-bg` | `#f8f7f5`（`styles/index.css:10`） | 无状态栏组件 | **缺失** |
| `--color-border` | `#e5e4e2`（`styles/index.css:11`） | 普遍用 `CupertinoColors.separator`（半透明黑，浅色约 12% α）；`Color(0xffe5e4e2)` 全仓 0 次 | 不一致 |
| `--color-text-primary` | `#1a1a1a`（`styles/index.css:12`） | `CupertinoColors.label`（浅色纯黑 `#000000`） | 不一致（差值小） |
| `--color-text-secondary` | `#6b6b6b`（`styles/index.css:13`） | `CupertinoColors.secondaryLabel`（`#3c3c43` 60% α 合成） | 近似 |
| `--color-accent` | `#d4714e`（`styles/index.css:14`） | `primaryColor: Color(0xffd4714e)`（`main.dart:130`） | **一致** |
| `--color-bg`（卡片面） | `#ffffff`（`styles/index.css:15`） | 无独立卡片面令牌，随 `systemBackground`/组件默认 | 近似 |
| `--color-bg-hover` | `rgba(0,0,0,0.05)`（`styles/index.css:16`） | 未成文，各处零散用 systemFill 系 | **缺失** |
| `--color-bg-secondary` | `rgba(0,0,0,0.06)`（`styles/index.css:17`） | 同上 | **缺失** |
| `--color-scrollbar-thumb` / hover | `rgba(26,26,26,0.22)` / `0.38`（`styles/index.css:19`） | 平台默认滚动条，无定制 | **缺失**（且不可像素级，见 §4） |
| `--color-email-link` | `#1d4ed8`（`styles/index.css:21`） | 阅读主题默认链接色 `#ac4828`（`message_reading_theme.dart:99`）；旧默认主题 card 的正文链接实为 accent `#d4714e`（`lib/messageThemes.ts:225` 区） | 不一致 |

### 1.2 颜色（深色）

| 旧令牌 | 旧值（证据） | Flutter 当前 | 判定 |
|---|---|---|---|
| `--color-sidebar-bg` | `#1e1e1e`（`styles/index.css:29`，选择器 `[data-theme="dark"]` 在 `styles/index.css:28`） | `barBackgroundColor` 深色 `#1e1e1e`（`main.dart:136`，该字面量全仓出现 16 次，多为各编辑器页按钮前景色） | 一致 |
| `--color-sidebar-hover` | `#2a2a2a`（`styles/index.css:30`） | 未发现 | **缺失** |
| `--color-sidebar-active` | `#333333`（`styles/index.css:31`） | `tertiarySystemFill`（深色约 `#787880` 24% α） | 不一致 |
| `--color-main-bg` | `#141414`（`styles/index.css:33`） | `systemBackground` 深色 = **纯黑 `#000000`**（`main.dart:131`）；`Color(0xff141414)` 全仓 0 次 | **不一致（高感知）** |
| `--color-statusbar-bg` | `#1e1e1e`（`styles/index.css:34`） | 无状态栏 | **缺失** |
| `--color-border` | `#2e2e2e`（`styles/index.css:35`） | `separator`（深色 `#545458` 60% α）；`Color(0xff2e2e2e)` 全仓 0 次 | 不一致 |
| `--color-text-primary` | `#e0e0e0`（`styles/index.css:36`） | `label` 深色 = `#ffffff` | 不一致 |
| `--color-text-secondary` | `#aaaaaa`（`styles/index.css:37`） | `secondaryLabel` 深色合成色 | 近似 |
| `--color-bg`（卡片面） | `#1a1a1a`（`styles/index.css:39`） | 无对应语义；`secondarySystemBackground` 为 `#1c1c1e`，且未被用作主卡片面 | 不一致 |
| `--color-bg-hover` / `--color-bg-secondary` | `rgba(255,255,255,0.06)` / `0.08`（`styles/index.css:40`） | 未成文 | **缺失** |
| `--color-accent` | `#d4714e`（`styles/index.css:38`） | 同浅色 | **一致** |

### 1.3 字体

| 项 | 旧 | Flutter | 判定 |
|---|---|---|---|
| 字体族 | `-apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif`（`styles/index.css:55`） | 未设 `fontFamily`（`main.dart:128` 主题内无此项），用平台默认（Apple 平台为 SF、Windows 为 Segoe UI 等） | 近似（族接近，但未锁定） |
| 字号体系 | 紧凑桌面密度：分区标签 11、徽标 11/9.5、摘要 12、主题 12.5、正文行 13、标题 14–15（散见 `components/MessageItem.tsx:150`、`components/SidebarClassic.tsx:223` 等） | 几乎不显式设字号：全仓显式 `fontSize:` 约 10 处（`fontSize: 13` 仅 4 次），其余继承 Cupertino 默认（正文/ListTile 标题基准 17） | **不一致（高感知，全站密度大一号）** |
| 字重节奏 | 未读主题 600 / 已读 400、发件人恒 600、分区标签 600 + `letterSpacing 0.5px` 大写（`components/MessageItem.tsx:193`、`components/SidebarClassic.tsx:223`） | 字重多为默认，仅发件人未读 600（`mailbox_page.dart:1607` 区）等零星使用 | 不一致 |

### 1.4 圆角

| 旧节奏（证据） | Flutter 现状 | 判定 |
|---|---|---|
| 4px：chip、焦点环、骨架块（`styles/index.css:420`、`styles/index.css:1029`）；6px：侧栏行、按钮（`components/SidebarClassic.tsx:181`）；7px：工具按钮、联系人行（`styles/index.css:1715`）；8px：输入框、卡片、对话框（`styles/index.css:1620`）；10px：附件瓦片（`styles/index.css:2041`）；12px：命令面板、消息面（`features/command-palette/CommandPalette.tsx:102`）；999px：滚动条 thumb、药丸（`styles/index.css:181`） | 显式 `BorderRadius.circular` 全仓仅 4 处（12×2、6、10 各 1–2 处）；其余全部借组件默认（`CupertinoListSection.insetGrouped` 默认 10、按钮默认 8 等），无自有圆角令牌 | 不一致（局部偶合、无体系） |

### 1.5 间距节奏

| 旧 | Flutter | 判定 |
|---|---|---|
| 侧栏行内边距 `6px 10px`、列表行 `10px 14px`、工具行 `12px 18px`、设置内容 `32px`、详情页边距随主题 14–28px（`components/SidebarClassic.tsx:181`、`components/MessageItem.tsx:84`、`styles/index.css:1611`、`features/settings/SettingsView.tsx:104`） | 事实标准是 **20**：`EdgeInsets.all(20)` 出现在 36/80 个文件；列表行横 20 纵 12（`mailbox_page.dart:1593`）；但未成文为常量，各页自选 | 不一致（整体更宽松，且无规范） |

### 1.6 图标体系（lucide → CupertinoIcons）

旧端统一 lucide 16px（侧栏/工具栏）/13–14px（行内）（`components/SidebarClassic.tsx:37`、`components/MessageItem.tsx:175`）。Flutter 端 `CupertinoIcons.` 全仓 58 次、36 种，无其他图标包。主要对应与缺口：

| 旧 lucide | 用途 | Flutter 对应 | 判定 |
|---|---|---|---|
| Inbox / Send / FileEdit / Trash2 / Archive / Folder / Search | 文件夹与导航 | `tray` / —（发送为文字按钮）/ `square_pencil` / `trash` / `archivebox` / `folder` / `search` | 多数有；Send 图标缺失 |
| LayoutGrid / Settings / ContactRound | 底部工具区 | `square_grid_2x2` / `settings_solid` / `person_2` | 近似 |
| Star / Paperclip / Check / X / ChevronDown·Right / RefreshCw | 通用 | `star·star_fill` / `paperclip` / `check_mark` / —（多为文字）/ `chevron_forward` 等 / `refresh` | 多数有 |
| Clock（稍后）/ Layers（全部账户）/ PenLine（FAB） | 侧栏与 FAB | 未发现 `clock` 使用；全部账户用 `tray_2`；无 FAB | **缺口** |
| Reply / ReplyAll / Forward（图标工具栏） | 详情工具栏 | 详情页回复类为纯文字按钮（`message_detail_page.dart` 正文下方 Wrap） | **缺口（呈现方式）** |
| Sparkles（AI）/ Languages（双语）/ Palette（主题）/ CalendarSearch（会议诊断） | 详情头部 | 无对应字形；主题按钮借用 `textformat`（`message_detail_page.dart:1390`，语义错位）；AI/翻译为文字按钮 | **缺口** |
| Shield（隐私）/ SlidersHorizontal（高级搜索）/ AppWindow（托盘）/ Bell | 杂项 | 均无对应使用 | **缺口** |

影响：中。CupertinoIcons 字形集先天比 lucide 小一圈，缺口项需自绘（SVG 路径转 CustomPainter/图标字体）或接受文字替代。改法与工作量见 §3 清单第 14 项。

### 1.7 动效参数

| 旧（证据） | Flutter 现状 | 判定 |
|---|---|---|
| `viewEnter` 视图入场：0.32s `cubic-bezier(0.22,1,0.36,1)`，`translateY(18px) scale(0.988)→1`（`styles/index.css:225`、`styles/index.css:272`；`app/Layout.tsx:150` 每次切换视图重播） | 无。页面切换为默认 `CupertinoPageRoute`（全仓 27 处，无 duration/curve 参数）；`Curves.` 全仓 **0 次** | **缺失** |
| `panelSlideIn` 面板入场：0.24s（设置）/0.3s（详情/写信/联系人）同曲线，`translateX(26px)→0`（`styles/index.css:230`、`styles/index.css:265`、`styles/index.css:278`） | 无 | **缺失** |
| `fadeIn` 0.2s ease-out（`styles/index.css:220`、`styles/index.css:261`）；详情头部 0.24s、正文 0.3s+60ms 延迟（`styles/index.css:285`、`styles/index.css:289`） | 无 | **缺失** |
| `rowReveal` 列表行入场：0.28s ease-out，`translateX(-8px)→0`，阶梯延迟按 nth-child 硬编码 25/50/75/100ms、第 6 项起 150ms（`styles/index.css:245`、`styles/index.css:292`） | 无（列表行无入场动画） | **缺失** |
| `unreadDotIn` 未读点：0.26s 同曲线 `scale(0.4)→1`，hover 时点放大 1.4（`styles/index.css:367`、`styles/index.css:380`） | 无 | **缺失** |
| `popIn` 弹层：0.22s / popover 0.18s 同曲线（`styles/index.css:235`、`styles/index.css:309`、`styles/index.css:351`）；`backdropIn` 0.18s（`styles/index.css:240`） | 对话框/弹层为 Cupertino 系统默认转场 | 近似（形态在、参数异） |
| 按压反馈：`transform 0.16s ease` 过渡组 + FAB hover `scale(1.08)`（`styles/index.css:317`、`components/ComposeFAB.tsx:39`）；行 hover 过渡 0.12–0.2s（`components/MessageItem.tsx:86`） | `CupertinoButton` 默认仅透明度按压；无 scale、无自定义 hover 过渡；`AnimatedContainer` 全仓 0 次 | **缺失** |
| 侧栏折叠：`width 150ms ease`（`components/SidebarClassic.tsx:199`） | 宽屏侧栏 250↔68 切换无动画（无 `AnimatedContainer`） | **缺失** |
| `shimmer` 骨架 1.5s 线性（`styles/index.css:250`、`styles/index.css:419`）；`spin` 0.8s（`styles/index.css:255`） | 无骨架屏；加载为 `CupertinoActivityIndicator` 系统转速 | 缺失 / 近似 |
| 减动效：`[data-motion="disabled"]` 与 `prefers-reduced-motion` 全局压到 0.01ms（`styles/index.css:402`、`styles/index.css:1017`）；旧设置内有动画开关（`features/settings/AppearanceTab.tsx:11`） | 未发现对应处理 | **缺失（未核实 Flutter 侧系统级减动效的实际表现）** |

---

## 2. 逐界面对照

### 2.1 外壳：标题栏 / 状态栏 / FAB / 命令面板

**标题栏**
- 差异：旧为独立 36px 标题栏（`components/TitleBar.tsx:28`），含品牌块（20px 图标 + `Pebble` 14px/600，`components/TitleBar.tsx:41`、`components/TitleBar.tsx:44`）、整条拖拽区、Windows 自绘窗口按钮（44×36，关闭 hover 红底，`components/TitleBar.tsx:54`、`components/TitleBar.tsx:80`；macOS 用原生红绿灯）。Flutter 无标题栏组件：宽屏把 `Pebble` 以 22px/w600 放进侧栏顶部（`main.dart:1411` 区），窄屏用各页 `CupertinoNavigationBar`（底色已对齐 `#f8f7f5/#1e1e1e`）。
- 影响：中（桌面品牌位置、字号、窗口拖拽区与旧不同）。
- 改法：桌面宽屏外壳顶部恢复 36px 标题栏行（品牌 14px/600 + 拖拽区；Windows 自绘窗口按钮，macOS 让位红绿灯）。
- 工作量：M。

**状态栏**
- 差异：旧为常驻 24px 底部状态栏（`components/StatusBar.tsx:207`）：左侧同步状态文案与旋转图标（`components/StatusBar.tsx:182`、`components/StatusBar.tsx:265`）、待写队列与失败提示（`components/StatusBar.tsx:284`）、离线/错误条（`components/StatusBar.tsx:215`），右侧后台运行开关与通知指示（`components/StatusBar.tsx:315`、`components/StatusBar.tsx:333`）。Flutter **完全没有**状态栏；同步/错误状态散落在各页内联文本行（如 `mailbox_page.dart:1098`）。
- 影响：高（用户随时可见的「在同步/出错了」全局信号消失）。
- 改法：宽屏外壳底部加 24px 状态条，接入既有同步状态与 pending ops 数据；窄屏可省略。
- 工作量：M。

**写信 FAB**
- 差异：旧为 48px accent 圆形按钮，`bottom:48px; right:24px`，PenLine 20px，阴影 `0 4px 12px rgba(0,0,0,0.2)`，hover `scale(1.08)`（`components/ComposeFAB.tsx:21`、`components/ComposeFAB.tsx:29`、`components/ComposeFAB.tsx:39`）；在写信视图或已选中邮件时隐藏（`components/ComposeFAB.tsx:12`）。Flutter 无 FAB，写信入口是收件箱页内的列表行（`mailbox_page.dart:995` 区结构中的 insetGrouped 分区）。
- 影响：中（桌面高频入口的位置与形态变化）。
- 改法：宽屏外壳叠加同规格 FAB（含 hover scale 与隐藏规则）。
- 工作量：S。

**命令面板**
- 差异：旧为浮层面板：遮罩 `rgba(0,0,0,0.5)`、距顶 20vh、宽 max 480px、圆角 12、阴影 `0 25px 50px -12px rgba(0,0,0,0.25)`，输入区 16px 内边距/15px 字，条目 `10px 16px` + 11px 分类 + 快捷键徽标，列表 maxHeight 320（`features/command-palette/CommandPalette.tsx:86`、`features/command-palette/CommandPalette.tsx:102`、`features/command-palette/CommandPalette.tsx:130`、`features/command-palette/CommandPalette.tsx:156`）。Flutter 有 `ShellCommandPalette`（`shell_commands.dart:244`，快捷键 `Ctrl+K` 见 `shortcut_bindings.dart:11`），键盘行为（↑↓/Enter/Esc）基本对齐，但呈现为**全屏页**：导航栏「命令」+ `CupertinoSearchTextField` + 内容限宽 680 的 ListTile 列表（`shell_commands.dart:340`、`shell_commands.dart:360`）。
- 影响：中（唤起后的空间感与密度完全不同）。
- 改法：桌面端改为居中浮层（480px、距顶 20vh、圆角 12、条目紧凑行 + 快捷键徽标），移动端保留全屏。
- 工作量：M。

### 2.2 侧边栏

- 差异（结构）：旧侧栏 200px（折叠 48px）两态、宽度 150ms 过渡（`components/SidebarClassic.tsx:199`），自上而下为：搜索按钮行 → `Mail` 分区标签（11px/600 大写、字距 0.5px，`components/SidebarClassic.tsx:223`）→ 账户列表 → 文件夹区 → 分隔线 → 底部工具区（联系人/稍后/看板/设置，`components/SidebarClassic.tsx:335`）。Flutter 宽屏侧栏为 250px（折叠 68px），只有 5 个目的地行（收件箱/看板/搜索/联系人/设置，`main.dart:224`），行高 48、圆角 10、图标 18（`main.dart:1514`）；**没有文件夹树、没有账户列表、没有搜索行、没有稍后入口**（文件夹改到收件箱页内用 ActionSheet 选择，`mailbox_page.dart` 的 `_chooseFolder`）。窄屏为底部 `CupertinoTabBar` 五 Tab（`main.dart:1357`）——旧桌面源码无对应物，此项仅宽屏计差异。
- 差异（账户行）：旧账户行有 24px 圆形首字母头像（折叠 26px）、选中时 accent 22% 底、未读数是压在头像左上角的 accent 药丸角标（14px 高、9.5px/700、上限 `99+`，`components/SidebarAccountList.tsx:22`、`components/SidebarAccountList.tsx:81`、`components/SidebarAccountList.tsx:166`）；文件夹未读为行尾 accent 纯数字 11px/600（`components/SidebarClassic.tsx:429`）。Flutter 账户被搬进收件箱页的 `CupertinoListTile` 列表：`person_crop_circle` 图标 + 未读纯文本（>999 显示 `999+`，无药丸、无圆点，`mailbox_page.dart` 账户列表区）。
- 差异（文件夹形态）：旧有 Classic（扁平聚合列表，Starred 插在 drafts 前，`components/SidebarClassic.tsx:238`、`components/SidebarClassic.tsx:262`）与 Grouped（按账户分组、组头 11px/600 + 折叠箭头、子行缩进 26px、折叠状态持久化，`components/SidebarGrouped.tsx:171`、`components/SidebarGrouped.tsx:175`、`components/SidebarGrouped.tsx:51`）两种可切换形态（`components/Sidebar.tsx:5`）。Flutter 两者皆无。
- 影响：**高**（这是全站最大的信息架构差异：账户与文件夹从「常驻可见」变为「页内列表 + 弹层选择」）。
- 改法：宽屏侧栏按旧规格重构：200/48 两态，下半部嵌入账户列表（头像 + 药丸角标）与文件夹树（先做 Classic 扁平形态，Grouped 作为设置项跟进），5 个目的地保留在顶/底工具区；选中色改用令牌 `#e5e4e2/#333333`。
- 工作量：L。

### 2.3 收件箱：工具行 / 列表行 / 线程行

**工具行**
- 差异：旧工具行 = 42px 搜索框（圆角 8、1px 边框、聚焦时 accent 46% 边框 + 2.5px 14% 光晕，`styles/index.css:1611`、`styles/index.css:1623`、`styles/index.css:1634`）+ 上下文按钮（垃圾箱时 Empty Trash、MarkAllRead、批量选择、列表/会话视图切换，图标 16px，`features/inbox/InboxView.tsx:187`）。Flutter 收件箱页**没有搜索框**（搜索是独立 Tab，`mail_search_page.dart:553` 的默认样式 `CupertinoSearchTextField`），页内是 Sliver 导航栏（文件夹名为大标题）+ Wrap 工具按钮 + 写信/草稿列表行 + 账户列表 + 文件夹按钮（`mailbox_page.dart:995`、`mailbox_page.dart:1000`）。
- 影响：高（收件箱内直接搜索的肌肉记忆断裂）。
- 改法：宽屏收件箱顶部恢复 42px 搜索框行（聚焦环按旧参数），回车/输入跳搜索页并带词；工具按钮收敛为图标行。
- 工作量：M。

**双栏**
- 差异：旧为同页双栏，详情打开时列表宽 `clamp(260px, 32%, 360px)`、右框分隔（`features/inbox/InboxView.tsx:252`）；未打开详情时不渲染占位。Flutter 详情一律 `CupertinoPageRoute` push 全屏页（桌面端在详情内有上/下一封导航，聊胜于无）。
- 影响：高（桌面浏览效率与空间感）。
- 改法：宽屏（建议 ≥1100px）在收件箱内做主从双栏，右侧复用详情内容组件，列表宽按旧 clamp。
- 工作量：L。

**列表行（MessageItem vs MailboxMessageRow）**
- 旧行：固定高 76px、内边距 `10px 14px`、底边框（`components/MessageItem.tsx:84`）。三行：①发件人 13px/600（恒定）+ 未读圆点 6px（accent，位于发件人名后，`components/MessageItem.tsx:166`）+ 行尾 13px 图标组（看板 accent、星标填充 `#f59e0b`、附件次级色）+ 时间 11px 次级色（今天显示 `HH:mm`、非今天显示月日，`components/MessageItem.tsx:175`、`components/MessageItem.tsx:27`）；②主题 12.5px 单行，未读 600 / 已读 400（`components/MessageItem.tsx:193`）；③摘要 12px 次级色单行 + 标签 chip（10px、圆角 3、标签色 13%/26% 透明底，`components/MessageItem.tsx:205`）。联合收件箱时左侧有 3px 账户色条（`components/MessageItem.tsx:118`）。选中底 = sidebar-active 色，hover = bg-hover（`styles/index.css:969`）；hover 浮出操作条（归档/垃圾举报/看板/星标，浮层带边框阴影，`components/MessageItem.tsx:228`）；行入场 rowReveal 阶梯（§1.7）。无右键菜单。
- Flutter 行：内边距横 20 纵 12、0.5px separator（`mailbox_page.dart:1593`）；未读圆点 7px 位于**行首**（`mailbox_page.dart:1607`）；发件人未读 600 / 已读 normal（**与旧相反**——旧是主题变字重、发件人恒 600）；主题、摘要均 `maxLines: 2`（旧均单行），行高不固定；日期 13px 次级色、仅日期无时间（`mailbox_page.dart:1642`）；星标/附件 16px 次级色行末；无账户色条（跨账户时多一行邮箱文本）、无 hover 操作条、无标签 chip 同等呈现（标签为独立文本行 13px）。
- 影响：**高**（列表密度约降四成、未读扫读语义反转、时间信息丢失时分）。
- 改法：按旧规格重写 `MailboxMessageRow`：固定 76px 基线（允许无障碍字号下增长）、字号 13/12.5/12、未读语义对齐（发件人恒 600 + 主题 600 + 名后 6px 圆点）、时间格式对齐、桌面 hover 操作条、选中色令牌化。
- 工作量：M。

**线程行**
- 差异：旧 `ThreadItem` 与普通行同度量同三行，计数为参与者后纯文本 `(n)`（>1 才显示）、参与者取前 3 个 + `+N`、无 hover 操作（`components/ThreadItem.tsx:33`、`components/ThreadItem.tsx:88`）。会话内 `ThreadView` 为折叠气泡流：每条一卡（圆角 8、边框），仅最后一条默认展开，打开自动滚到底（`features/inbox/ThreadView.tsx:40`、`components/ThreadMessageBubble.tsx:28`）。Flutter 会话是独立页 `mail_threads_page.dart`：列表行主题/参与者/摘要各 `maxLines: 2` 的自定义行（`mail_threads_page.dart:636`），会话内逐条复用 `MailboxMessageRow` + 展开按钮（`mail_threads_page.dart:718`），无折叠气泡形态。
- 影响：中。
- 改法：会话内改折叠气泡（默认仅末条展开），列表行随 2.3 列表行一并紧凑化。
- 工作量：M。

### 2.4 邮件详情与阅读主题

**头部**
- 一致点（难得）：Flutter `MessageHeader` 的头像尺寸/圆角按主题逐项复刻了旧值——letter 56、card 36、mailbox 32、claude 38、console/wechat 40、telegram/imessage 44，圆角 card/console 10、claude 12、wechat 6、其余圆形（`message_header.dart:141`、`message_header.dart:149`；旧值见 §2.4 主题表）。
- 差异：标题字号 Flutter 为 20–26（letter/claude 26、card 24、mailbox 20、其余 22，`message_header.dart:197`），旧为 15–22（card 19、mailbox 15、letter/claude 22、wechat 17.5、telegram 16、imessage 17）——全线偏大 3–5px。头部动作簇（旧：稍后/主题/双语/AI 四个图标按钮，`components/MessageDetail.tsx:360`）在 Flutter 分散为导航栏单个 `textformat` 按钮 + 控件区文字按钮。
- 影响：中。改法：标题字号按旧表回填（头部已有主题 switch，加字号字段即可）。工作量：S。

**操作工具栏**
- 差异：旧为头部下方单行图标工具栏，9 个 16px 图标按钮（`padding:6px 8px`、圆角 4），顺序 回复→回复全部→转发→星标→归档→（垃圾箱时）恢复→删除（带确认）→会议诊断→看板（`components/MessageActionToolbar.tsx:105`、`components/MessageActionToolbar.tsx:195`）。Flutter 无此工具栏：回复类是正文**下方**的纯文字按钮组，标记类在页面**最底部**的图标栏（`message_flag_actions.dart:86`），其余（隐私、看板、备注、会议）散在正文上方的 `_MessageControls` 文字区（`message_detail_page.dart:1791`）。且主题文件头注释自承这是已知欠账：「mail-action toolbar layouts await scoped mail services」（`message_reading_theme.dart:2`）。
- 影响：高（回复/归档/删除等高频动作的位置与形态全变）。
- 改法：头部下方恢复单行图标工具栏（顺序、尺寸按旧），底部图标栏可保留为移动端形态。
- 工作量：M。

**正文与主题模型（核心差异）**
- 旧模型：每主题是一整套版式——布局（stacked/columns）、工具栏位置（inline/below/sidebar）、头部卡与满幅、头像规格、标题/发件人/meta 字号、正文面（背景/内边距/圆角/边框/阴影）、正文字号 13.5–16.5 与行高 1.55–1.85、链接色与 accent、以及暗色变体或 `lightSheet` 纸面策略（`lib/messageThemes.ts:225` 起各主题定义；默认 `card`，`lib/messageThemes.ts:76`）。
- Flutter 模型：只剩 10 个字段（page/paper/ink/link/font/headingFont/width/padding/radius/leading，`message_reading_theme.dart:94`），且**正文字号写死 17**、不随主题（`message_html_view.dart:133`）。逐主题对照：

| 主题 | 旧关键值（证据） | Flutter 值（证据） | 判定 |
|---|---|---|---|
| card（默认） | 页 `var(--color-bg-hover)`、面 `#ffffff` 内边距 `20px 22px` 圆角 12、正文 14px/1.65、链接 = accent（`lib/messageThemes.ts:225`） | 页 `#f2f2f4`、面 `#ffffff`、padding 20、radius 12、leading 1.65（`message_reading_theme.dart:3`），但正文 17px、链接 `#ac4828` | 近似（字号、链接色差） |
| mailbox | 宽 none、面透明、正文 13.5px/1.55、页随应用（adaptive）（`lib/messageThemes.ts:299`） | width 860、padding 0、radius 0、leading 1.55（`message_reading_theme.dart:4`），但 darkPage 写死 `#000000`、正文 17px | 不一致 |
| letter | 页 `#f4efe6`、纸 `#fffdf8`、墨 `#3b3229`、链接 `#a2603a`、衬线、宽 640、padding 28（面内 34/38）、圆角 3、行高 1.85、正文 15px（`lib/messageThemes.ts:373`） | 字段几乎逐项对齐（`message_reading_theme.dart:13`），仅正文 17px（旧 15）、面内边距合并为 28 | **近似（全表最接近）** |
| console | 双栏 sidebar 布局、暗面 `#171b22`、标题区 `#12151b`、正文 `#dfe6ef` 14px/1.7、链接/accent `#5aa9ff`，另有 lightSheet 白纸变体（`lib/messageThemes.ts:472`） | 页 `#0f1115`，但 paper 默认 `#ffffff` + ink `#202124`（即旧 lightSheet 色板）、link `#1670bf`（`message_reading_theme.dart:29`）；宽屏分栏与整页暗色覆写另在 `message_detail_page.dart:1555`、`message_detail_page.dart:1716` 实现 | 不一致（默认形态取了纸面变体，暗面未实现；**未核实**旧端 lightSheet 的默认开关状态） |
| claude | 页 `#f6f3ec`、面 `#fffdfa` 内边距 `30px 32px` 圆角 14、正文 15px/1.72、链接 `#bc5f3e`、accent `#d97757`（`lib/messageThemes.ts:547`） | 页/面/ink 对齐，padding 26、radius 12（默认）、link `#ac4828`（`message_reading_theme.dart:39`） | 近似（链接色、圆角、内边距小差） |
| wechat | 页 `#ededed`、面 `#ffffff` 内边距 16、正文 **16.5px**/1.78、链接 `#576b95`、accent `#07c160`；暗色面 `#2c2c2c`、字 `#e0e0e0`（`lib/messageThemes.ts:645`） | 页/darkPage `#111111`/ink/link/行高对齐（`message_reading_theme.dart:53`），但 paper 不随明暗切换（恒浅面）、正文 17px | 近似（暗色面不一致） |
| telegram | 页 `#f4f4f5`、面 `#ffffff`、正文 14.5px/1.6、链接 `#3390ec`；暗页 `#0e1621`、暗面 `#182533`（`lib/messageThemes.ts:747`） | link 为 `#1670bf`（旧 `#3390ec`）、darkPage `#0e1621` 对齐、paper 恒白（`message_reading_theme.dart:66`） | 不一致（链接色、暗色面） |
| imessage | 页 `#f2f2f7`、面圆角 18、正文 15px/1.6、链接 `#007aff`；暗面 `#1c1c1e`、字 `#e5e5ea`（`lib/messageThemes.ts:846`） | 页/radius/leading 对齐，link `#0066d6`、darkPage `#000000`、paper 恒白（`message_reading_theme.dart:76`） | 近似（链接色小差、暗色面不一致） |

- 主题选择器：旧为头部 Palette 按钮的 296px 浮层，每项带 56×42 主题缩略图预览，选中不关层便于对照（`components/MessageThemePicker.tsx:215`、`components/MessageThemePicker.tsx:55`）。Flutter 为 `CupertinoActionSheet` 纯文字列表 + 对勾（`message_detail_page.dart:1057`），无预览。
- 附件：旧为正文底部（或双栏侧栏）的卡片行：32px 类型色瓦片 + 13px 文件名 + 11px 大小 + 下载状态机（`components/AttachmentList.tsx:135`、`styles/index.css:2542`）。Flutter 附件位于头部控件区内（`message_detail_page.dart:1885`）；**其内部度量未核实**。
- 隐私横幅：旧为琥珀色横幅（`rgba(245,158,11,0.08)` 底、Shield 14px、Load images/Trust images/Trust sender 三按钮，`components/PrivacyBanner.tsx:26`）；Flutter 为控件区文字按钮，无横幅形态。
- AI 摘要/双语：旧 AI 摘要是正文上方折叠卡（`features/ai/AiSummaryCard.tsx:30`），双语是正文内段落对（译文 14/1.7 + 原文 12/1.6 左 2px 边，`features/translate/BilingualView.tsx:13`）；Flutter 为文字按钮跳 `assistant_page` 独立页。
- 影响：高（阅读是核心场景；字号与暗色面偏差每封邮件可见）。
- 改法：①给 `MessageReadingTheme` 补 `fontSize` 字段按旧表回填（13.5–16.5）；②paper 增加暗色变体（wechat/telegram/imessage/console 按旧暗面值）；③链接色逐主题修正（card→accent、telegram→`#3390ec`、claude→`#bc5f3e`、imessage→`#007aff`）；④主题选择器桌面端改浮层 + 缩略图。
- 工作量：①③ S；② M；④ M。

### 2.5 写信

- 形态：旧为外壳主区域内的全屏视图，表单 `max-width:920px` 居中（带原文回复时 1180px）（`features/compose/ComposeView.tsx:571`、`styles/index.css:1046`）。Flutter 为 rootNavigator push 的全屏页，限宽 720（`compose_page.dart:855`、`compose_navigation.dart:39`）。影响：中。
- 字段：旧字段行有 52px 右对齐标签 + 行底分隔线（`features/compose/ComposeToolbar.tsx:155`），Cc/Bcc 默认隐藏、点按钮展开（`features/compose/ComposeView.tsx:746`）。Flutter 无标签列，`CupertinoTextField`（padding 12）纵排，Cc/Bcc 常驻（`compose_page.dart:785`、`compose_page.dart:909`）。影响：中。
- 编辑器：旧为 Tiptap 富文本（14px/1.7、内边距 `18px 22px`、最小高 320、圆角 8 带边框，`styles/index.css:1195`、`styles/index.css:1269`），另有 Markdown / HTML 源码双模式与 HTML 分屏预览（`features/compose/ComposeView.tsx:937`、`features/compose/ComposeView.tsx:1021`）。Flutter 默认是纯文本 `CupertinoTextField`（minLines 10、无字号指定），点「启用格式」才切 flutter_quill，且无字号/字体选择（`compose_body_editor.dart:389`、`compose_body_editor.dart:409`）；无 Markdown/HTML 源码模式。影响：**高**。
- 工具栏：旧为 28×28 图标按钮（图标 15、圆角 6），富文本/Markdown 各 12 钮（`features/compose/ComposeToolbar.tsx:55`、`features/compose/ComposeToolbar.tsx:135`）。Flutter 为最小 44×44 的**文字**按钮 Wrap（`compose_body_editor.dart:313`）。影响：中。
- 附件：旧为编辑器上方横排 chip（图标 + 名 ≤150px + 大小 + ×，12px、圆角 4），支持拖放与粘贴图片（`features/compose/ComposeView.tsx:947`、`features/compose/ComposeView.tsx:985`）。Flutter 为正文下方 ListTile 纵列 + 文字「移除」，添加是文字按钮（`compose_page.dart:956`）。影响：中。
- 发送：旧为顶栏右 accent 实心按钮（`7px 20px`、圆角 6、Send 图标 14），发送后变「撤销发送 · Ns」并出现 2px accent 进度条（`features/compose/ComposeView.tsx:628`、`features/compose/ComposeView.tsx:612`）。Flutter 为导航栏纯文字「发送」，点击**先弹确认框**（旧无），5 秒撤销窗口内按钮变「撤销」，无进度条（`compose_page.dart:475`、`compose_page.dart:836`、`compose_page.dart:48`）。影响：中。
- 模板/签名与 AI：旧在工具栏下拉内（`features/compose/ComposeView.tsx:856`、`features/ai/ComposeAiAssistant.tsx:313`）；Flutter 分别为独立全屏页 `compose_tools_page` 与助手页（`compose_page.dart:945`、`compose_page.dart:986`）——功能更全、路径更深。影响：低–中。
- 改法：默认启用 Quill 并套旧度量（14/1.7、padding 18/22、图标工具栏 28×28）；发送按钮实心化、去掉发送确认框、补撤销进度条；附件改 chip 横排。Markdown/HTML 模式列为功能缺口单独立项。
- 工作量：M（度量与发送）/ L（含编辑器默认切换与模式补齐）。

### 2.6 看板

- 差异：旧三列 flex 等分、列宽 min 240 / max 380、列间距 8、容器 padding 16（`features/kanban/KanbanView.tsx:125`、`features/kanban/KanbanColumn.tsx:23`）；列头 14px/600 + 计数药丸（12px、圆角 10、次级底，`features/kanban/KanbanColumn.tsx:32`）；卡片是真卡片——padding `10px 12px`、圆角 8、1px 边框、无阴影，主题 600 单行 + 发件人 12 + 日期 11 + × 与可选备注块（`features/kanban/KanbanCard.tsx:22`、`features/kanban/KanbanCard.tsx:69`）；拖拽用 dnd-kit（5px 激活距离、拖中 opacity 0.5，`features/kanban/KanbanView.tsx:26`）。
- Flutter：列集合一致（三列 todo/waiting/done，`board_page.dart:33`），宽屏三列 Expanded 等分无最大宽（`board_page.dart:591`）；列头无计数；**卡片直接复用 `MailboxMessageRow`，无卡片容器、无圆角、无边框**，下方另挂一行操作区（44px 拖拽手柄 + 「卡片操作」文字按钮），长按拖拽（`board_page.dart:1107`、`board_page.dart:1147`）。窄屏分段控件切单列是移动形态，旧无对应，不计差异。
- 影响：高（看板的视觉身份基本消失，与邮件列表无区别）。
- 改法：写看板专用卡片组件（按旧度量），列头加计数药丸，列宽约束 240–380。
- 工作量：M。

### 2.7 联系人

- 差异：旧为列表+详情双栏（左 `minmax(270px,340px)` + 右 1fr，外壳圆角 9、浅阴影，`styles/index.css:2143`）；页眉 25px 标题 + 计数徽章 + 导入 vCard/导出/新建三按钮，搜索框高 36、最大宽 520（`features/contacts/ContactsView.tsx:238`、`features/contacts/ContactsView.tsx:300`）；列表行 grid `34px/1fr/18px`、padding `9px 10px`、圆角 7，含 **32px 圆形首字母头像**（accent 底/字、11px/700）、姓名 13/600 + 邮箱 11、星标 14（`styles/index.css:2167`、`styles/index.css:2193`、`features/contacts/ContactListItem.tsx:29`）；无字母分组（此点两端一致）。编辑为 620px 模态对话框（遮罩 `rgba(18,18,18,0.42)` + blur 3px，`styles/index.css:2676`），字段序：姓名→邮箱组→备注→收藏。
- Flutter：单列大标题页，内容限宽 800（`contacts_page.dart:449`）；行**无头像**，仅姓名（默认字号 600、最多 2 行）+ 邮箱 15px 72% 透明 + 星标 18，行纵 padding 14（`contacts_page.dart:559`）——`contacts-turn29/macos-contacts-light.png` 截图即此形态。编辑为全屏页限宽 680，字段序：姓名→备注→收藏→邮箱组（`contact_editor.dart:341`、`contact_editor.dart:368`）。
- 影响：高（密度与结构双差，宽屏详情双栏缺失）。
- 改法：行加 32px 首字母头像圆、字号回 13/11、行 padding 回 `9px 10px`；宽屏恢复左列表右详情双栏；编辑页在宽屏改模态呈现，字段序对齐旧。
- 工作量：M（行与编辑）/ L（含双栏）。

### 2.8 搜索

- 差异：旧搜索在独立视图内：42px 搜索框 + 可折叠筛选面板（4 列网格、7 个筛选项、控件高 34 圆角 7，`styles/index.css:1846`、`features/search/SearchFilters.tsx:63`），输入 300ms 防抖自动搜（`features/search/SearchView.tsx:68`）；结果行是专用 `SearchResultItem`（主题→发件人→摘要的顺序），命中词以 `<mark>` 高亮（accent 底、白字、圆角 2，`features/search/SearchResultItem.tsx:5`）；选中后同页分栏打开详情（`features/search/SearchView.tsx:185`）。
- Flutter：独立 Tab 页，`CupertinoSearchTextField` 回车提交；高级筛选为 5 个纵排文本框（日期为手填 `YYYY-MM-DD` 文本）+ 附件三态按钮 + ActionSheet 选文件夹（`mail_search_page.dart:553`、`mail_search_page.dart:612`）；结果行**直接复用 `MailboxMessageRow`**，**无关键词高亮**（文件内无任何高亮实现）；另有旧端没有的「重建本地搜索索引」按钮（`mail_search_page.dart:667`）。
- 影响：高（高亮缺失最刺眼；筛选形态与密度差）。
- 改法：结果行支持 TextSpan 高亮（accent 底白字、圆角 2）；宽屏筛选改网格面板；输入恢复防抖自动搜；「重建索引」收进设置/长按菜单。
- 工作量：M。

### 2.9 设置（旧 12 Tab → Flutter 落点）

旧架构：左栏 180px Tab 列（选中 = hover 底 + 右侧 2px accent 边 + 600 字重）+ 内容区 padding 32、maxWidth 640（远端写回 980）（`features/settings/SettingsView.tsx:44`、`features/settings/SettingsView.tsx:83`、`features/settings/SettingsView.tsx:104`）。Flutter 架构：外壳「设置」Tab 直接是单页长滚动 `MailEditingSettings`（`main.dart:1185`、`mail_editing_settings.dart:371`），子页靠 push 页与 modal popup 打开，无 Tab 栏。

| 旧 Tab（证据） | Flutter 落点（证据） | 判定 |
|---|---|---|
| accounts 账户（`features/settings/SettingsView.tsx:112`） | `account_names_page.dart` + 8 个账户编辑器以 modal popup 呈现（`account_names_page.dart:444` 起） | 功能在、形态异 |
| general 通用（`features/settings/GeneralTab.tsx:21`） | 分散在 `mail_editing_settings.dart` 内嵌段：默认邮件应用（:386）、窗口与托盘（:428）、同步频率（:564）、登录项（:384） | 部分（通知测试等逐项**未核实**） |
| proxy 代理（`features/settings/ProxyTab.tsx:209`） | `profile_management_page.dart` 全局代理 + `account_proxy_editor.dart` | 基本对齐 |
| appearance 外观（`features/settings/AppearanceTab.tsx:11`：主题/语言/侧栏样式/动画开关/背景图/邮件主题） | `background_image_settings_page.dart` 仅背景图；深浅跟随系统无页内选择、侧栏样式无对应、动画开关无对应 | **缺口大** |
| privacy 隐私（`features/settings/PrivacyTab.tsx:59`） | `profile_management_page.dart`「隐私、规则与网络」含可信发件人（:314） | 基本对齐（默认隐私三档模式**未核实**） |
| rules 规则（`features/settings/RulesTab.tsx:280`） | 同页规则列表 + `rule_editor_page.dart` | 对齐 |
| remoteWrites 远端写回（`features/settings/PendingOpsTab.tsx:148`） | 同页「待处理邮件更改」（`profile_management_page.dart:437`） | 对齐（筛选维度**未核实**） |
| translation 翻译（`features/settings/TranslateTab.tsx:160`） | `service_settings_page.dart`（ai:false 模式，:432） | 对齐 |
| ai AI（`features/settings/AiTab.tsx:122`） | `service_settings_page.dart`（ai:true 模式） | 对齐 |
| shortcuts 快捷键（`features/settings/ShortcutsTab.tsx:130`） | `shortcut_settings_page.dart` | 对齐（冲突提示**未核实**） |
| cloudSync 设置备份（`features/settings/CloudSyncTab.tsx:255`） | `backup_page.dart`「备份与 WebDAV」（:639） | 对齐 |
| about 关于（`features/settings/AboutTab.tsx:153`） | `about_page.dart`「关于与检查」（:222） | 对齐 |

- 影响：中（功能基本齐，但「找设置项」的路径与旧完全不同；外观 Tab 的缺口会让老用户找不到主题/侧栏样式开关——其中侧栏样式在新侧栏重构后才有意义）。
- 改法：桌面宽屏设置恢复左栏分组导航（12 项映射到现有子页内容），移动端保留单页列表。
- 工作量：M。

### 2.10 稍后 / 星标 / 草稿

- 稍后：旧为独立视图，自绘行（主题 13/500 + 发件人地址 12 + 恢复时间行 11px 带 Clock 图标 + 「取消提醒」边框按钮），空状态为 40px Clock 图标 + 文案（`features/snoozed/SnoozedView.tsx:113`、`features/snoozed/SnoozedView.tsx:148`、`features/snoozed/SnoozedView.tsx:164`）。Flutter 无独立稍后页：仅是收件箱文件夹 ActionSheet 的一个选项，行内有恢复时间行（13px）。影响：中。改法：随侧栏重构恢复独立入口与专用行。工作量：M。
- 星标：旧为独立视图，复用 MessageItem，选中后列表收窄 340px 并同页开详情分栏（`features/starred/StarredView.tsx:141`）。Flutter 同为文件夹选项、无分栏。影响：中。改法：随 2.3 双栏一并解决。工作量：含在 2.3。
- 草稿：旧草稿是侧栏文件夹角色项；Flutter 为独立页 `drafts_page.dart`（分组 ListTile 式行：主题/收件人各 2 行，无日期/摘要）+ 服务器草稿页 `remote_drafts_page.dart`（`drafts_page.dart:193`、`remote_drafts_page.dart:197`）。影响：低–中。改法：草稿行改用统一邮件行组件。工作量：S。

### 2.11 对话框 / Toast / 骨架屏 / 空状态 / 加载

- 对话框：旧 `ConfirmDialog` 为自绘 380px、圆角 8、标题 15/600、正文 13/1.5、按钮 `7px 16px` 圆角 6、危险确认 `#ef4444`（`components/ConfirmDialog.tsx:105`、`components/ConfirmDialog.tsx:121`、`components/ConfirmDialog.tsx:150`）。Flutter 统一用 `CupertinoAlertDialog`（全仓 65 处）。判定：**近似可接受**——与 PRODUCT 的 Cupertino 语言一致，差异主要是宽度与按钮形态随系统风格。影响：低。
- Toast：旧为右下浮层（`bottom:56px; right:24px`，min 280 / max 420，左 3px 类型色边，`toast-in` 0.2s 入场，默认 3s、错误 5s，`components/ToastContainer.tsx:30`、`components/ToastContainer.tsx:48`、`stores/toast.store.ts:27`）。Flutter **完全没有** Toast（grep 命中 0），操作结果靠页面内联文本行（如 `compose_page.dart:1020` 的「草稿已保存。」）。影响：**高**（保存/发送/同步等结果反馈模式根本不同）。改法：实现全局 `PebbleToast`（规格按旧）并接入发送/保存/同步/删除等结果点。工作量：M。
- 骨架屏：旧有 shimmer 骨架两套（列表行：32px 圆头像块 + 三行文本块；详情：标题/头像/正文行，`components/Skeleton.tsx:25`、`components/Skeleton.tsx:75`，动画见 §1.7）。Flutter 无骨架屏（grep 命中 0），只有 `CupertinoActivityIndicator`。影响：中。改法：实现行骨架 + 详情骨架组件（渐变位移动画 1.5s 线性）。工作量：M。
- 空状态：旧成套规范——大图标（32–48px、`strokeWidth 1.2`）+ 标题 + 副文案 + 可选 accent 主按钮（如无账户时 Mail 48px + 16px 标题 + 13px 提示 + 实心按钮，`features/inbox/InboxView.tsx:124`；空列表 Inbox 32px + 14px 文案，`components/MessageList.tsx:111`）。Flutter 均为纯文本一行（如 `contacts_page.dart:650`、`drafts_page.dart:240`、搜索无结果 `mail_search_page.dart:700`）。影响：中。改法：统一 `PebbleEmptyState` 组件（图标 40、标题 14、副文 13、主按钮 accent 实心）。工作量：S。
- 加载：旧 Spinner 20px、0.8s 线性旋转 + fade-in（`components/Spinner.tsx:9`、`styles/index.css:423`）；Flutter 系统菊花。判定近似，影響低，不单独改造。

---

## 3. 优先级改造清单与 Dart 设计令牌规范

### 3.1 优先级清单（按用户感知度排序）

| # | 改造项 | 对应章节 | 工作量 |
|---|---|---|---|
| 1 | 落地设计令牌层（§3.2），深色主背景 `#000000` → `#141414`，各级面色/边框/文字色按令牌替换 | 1.1–1.2 | S |
| 2 | 邮件列表行按旧度量重写：76px 三行、13/12.5/12 字号、未读语义（发件人恒 600 + 主题 600 + 名后 6px 圆点）、时间格式（今天时分/非今天月日）、选中色、hover 操作条 | 2.3 | M |
| 3 | 阅读主题补 `fontSize` 字段并按旧表回填（13.5–16.5）；链接色逐主题修正；paper 补暗色面（wechat `#2c2c2c`、telegram `#182533`、imessage `#1c1c1e`、console 暗面 `#171b22`） | 2.4 | S–M |
| 4 | 全局 Toast 系统（旧规格：右下、3px 类型色边、3s/5s）接入发送/保存/同步/删除结果点 | 2.11 | M |
| 5 | 宽屏侧栏重构：200/48 两态 + 账户列表（头像 + 药丸角标）+ 文件夹树（先 Classic）+ 底部工具区；选中色令牌化；折叠宽度动画 150ms | 2.2 | L |
| 6 | 底部状态栏 24px（同步状态/待写队列/离线与错误/托盘开关） | 2.1 | M |
| 7 | 宽屏收件箱双栏（列表 `clamp(260px, 32%, 360px)` + 详情同屏）+ 42px 搜索工具行 | 2.3 | L |
| 8 | 详情页头部单行图标工具栏（9 钮，旧顺序）+ 标题字号回填 | 2.4 | M |
| 9 | 看板专用卡片组件（圆角 8、边框、10/12 内边距）+ 列头计数药丸 + 列宽 240–380 | 2.6 | M |
| 10 | 搜索结果关键词高亮（accent 底白字）+ 筛选网格面板 + 防抖自动搜 | 2.8 | M |
| 11 | 联系人行（32px 首字母头像、13/11 字号）与宽屏双栏、编辑模态化 | 2.7 | M–L |
| 12 | 动效包：viewEnter（320ms 品牌曲线）、panelSlideIn（240/300ms）、rowReveal 阶梯（25–150ms）、未读点入场、按压 scale 0.94/160ms；同时补减动效处理 | 1.7 | M |
| 13 | 写信：Quill 默认启用 + 旧度量（14/1.7、padding 18/22、28×28 图标工具栏）、发送按钮实心化 + 去确认框 + 撤销进度条、附件 chip 化 | 2.5 | M–L |
| 14 | 图标缺口补齐：建 `PebbleIcons` 映射表；缺口字形（Sparkles、Languages、Palette、Clock、Layers、Send 等）用 SVG 路径自绘或图标字体引入 | 1.6 | M |
| 15 | 设置宽屏 Tab 化（左栏 180px、12 项映射现有子页）+ 外观 Tab 补主题模式/动画开关入口 | 2.9 | M |
| 16 | 空状态组件 + 骨架屏组件（shimmer 1.5s）统一接入 | 2.11 | M |
| 17 | 写信 FAB（48px、bottom 48/right 24、hover scale 1.08）与命令面板桌面浮层化（480px、距顶 20vh） | 2.1 | S / M |
| 18 | 桌面标题栏 36px（品牌 14px/600 + 拖拽区；Windows 窗口按钮复刻） | 2.1 | M |
| 19 | 稍后独立视图与专用行；草稿行改用统一邮件行组件 | 2.10 | M / S |

### 3.2 可直接落地的 Dart 设计令牌规范

新建 `lib/pebble_tokens.dart`（页面层），所有页面逐步改用；数值全部来自旧 `styles/index.css` 与组件实测。

```dart
import 'package:flutter/cupertino.dart';

/// 颜色 —— 对齐 old/src/styles/index.css:4-48
abstract final class PebbleColors {
  static const accent = Color(0xFFD4714E);
  // 浅色
  static const sidebarL = Color(0xFFF8F7F5);
  static const sidebarHoverL = Color(0xFFEEEDEB);
  static const sidebarActiveL = Color(0xFFE5E4E2);
  static const mainL = Color(0xFFFFFFFF);
  static const cardL = Color(0xFFFFFFFF);
  static const borderL = Color(0xFFE5E4E2);
  static const textL = Color(0xFF1A1A1A);
  static const textSecondaryL = Color(0xFF6B6B6B);
  static const hoverL = Color(0x0D000000); // rgba(0,0,0,0.05)
  static const secondaryFillL = Color(0x0F000000); // rgba(0,0,0,0.06)
  // 深色
  static const sidebarD = Color(0xFF1E1E1E);
  static const sidebarHoverD = Color(0xFF2A2A2A);
  static const sidebarActiveD = Color(0xFF333333);
  static const mainD = Color(0xFF141414);
  static const cardD = Color(0xFF1A1A1A);
  static const borderD = Color(0xFF2E2E2E);
  static const textD = Color(0xFFE0E0E0);
  static const textSecondaryD = Color(0xFFAAAAAA);
  static const hoverD = Color(0x0FFFFFFF); // rgba(255,255,255,0.06)
  static const secondaryFillD = Color(0x14FFFFFF); // rgba(255,255,255,0.08)
  // 语义
  static const star = Color(0xFFF59E0B);
  static const danger = Color(0xFFEF4444);
  static const warning = Color(0xFFD97706);
  // 动态色（随亮度解析）
  static const sidebar = CupertinoDynamicColor.withBrightness(color: sidebarL, darkColor: sidebarD);
  static const sidebarHover = CupertinoDynamicColor.withBrightness(color: sidebarHoverL, darkColor: sidebarHoverD);
  static const sidebarActive = CupertinoDynamicColor.withBrightness(color: sidebarActiveL, darkColor: sidebarActiveD);
  static const main = CupertinoDynamicColor.withBrightness(color: mainL, darkColor: mainD);
  static const card = CupertinoDynamicColor.withBrightness(color: cardL, darkColor: cardD);
  static const border = CupertinoDynamicColor.withBrightness(color: borderL, darkColor: borderD);
  static const text = CupertinoDynamicColor.withBrightness(color: textL, darkColor: textD);
  static const textSecondary = CupertinoDynamicColor.withBrightness(color: textSecondaryL, darkColor: textSecondaryD);
  static const hover = CupertinoDynamicColor.withBrightness(color: hoverL, darkColor: hoverD);
  static const secondaryFill = CupertinoDynamicColor.withBrightness(color: secondaryFillL, darkColor: secondaryFillD);
}

/// 字号 —— 旧 UI 紧凑桌面密度（px）
abstract final class PebbleType {
  static const double caption = 11; // 分区标签、徽标、时间戳
  static const double badge = 9.5; // 头像角标
  static const double snippet = 12; // 摘要、次级行
  static const double subject = 12.5; // 列表主题行
  static const double body = 13; // 列表主行、常规正文
  static const double bodyLarge = 13.5; // 详情发件人
  static const double title = 14; // 工具栏、列头
  static const double titleLarge = 15; // 对话框标题、写信标题
  static const double mailBody = 14; // 邮件正文默认值（各阅读主题另有覆盖 13.5–16.5）
  static const FontWeight regular = FontWeight.w400;
  static const FontWeight medium = FontWeight.w500;
  static const FontWeight semibold = FontWeight.w600;
  static const FontWeight bold = FontWeight.w700;
}

/// 间距与度量（px）
abstract final class PebbleSpace {
  static const double xs = 2, sm = 4, md = 8, lg = 12, xl = 16, xxl = 20, huge = 32;
  static const double sidebarWidth = 200, sidebarCollapsedWidth = 48;
  static const double titleBarHeight = 36, statusBarHeight = 24;
  static const double sidebarRowPaddingH = 10, sidebarRowPaddingV = 6;
  static const double listRowHeight = 76, listRowPaddingH = 14, listRowPaddingV = 10;
  static const double searchFieldHeight = 42;
  static const double toolbarPaddingH = 18, toolbarPaddingV = 12;
  static const double pagePadding = 20;
  static const double settingsContentMaxWidth = 640;
  static const double listPaneMin = 260, listPaneMax = 360; // 宽比 32%
}

/// 圆角（px）
abstract final class PebbleRadius {
  static const double xs = 4; // chip、焦点环、骨架块
  static const double sm = 6; // 侧栏行、按钮
  static const double md = 7; // 工具按钮、联系人行、筛选控件
  static const double lg = 8; // 输入框、卡片、对话框
  static const double xl = 10; // 附件瓦片、编辑器对话框
  static const double xxl = 12; // 命令面板、消息面
  static const double pill = 999;
}

/// 动效 —— 曲线为旧 cubic-bezier(0.22, 1, 0.36, 1)
abstract final class PebbleMotion {
  static const curve = Cubic(0.22, 1, 0.36, 1);
  static const Duration hover = Duration(milliseconds: 150);
  static const Duration press = Duration(milliseconds: 160);
  static const Duration fadeIn = Duration(milliseconds: 200);
  static const Duration panelIn = Duration(milliseconds: 240);
  static const Duration panelInSlow = Duration(milliseconds: 300);
  static const Duration viewEnter = Duration(milliseconds: 320);
  static const Duration rowReveal = Duration(milliseconds: 280);
  static const Duration dotIn = Duration(milliseconds: 260);
  static const Duration sidebarResize = Duration(milliseconds: 150);
  static const double pressScale = 0.94;
  static const double fabHoverScale = 1.08;
  // rowReveal 阶梯延迟：第 n 行 = min(25 * (n - 1), 100)，第 6 行起 150ms
  static Duration rowDelay(int index) => Duration(
      milliseconds: index <= 0 ? 0 : (index >= 5 ? 150 : 25 * index));
}

/// 阴影
abstract final class PebbleShadows {
  static const fab = [BoxShadow(color: Color(0x33000000), blurRadius: 12, offset: Offset(0, 4))];
  static const panel = [BoxShadow(color: Color(0x40000000), blurRadius: 50, offset: Offset(0, 25))];
  static const dialog = [BoxShadow(color: Color(0x4D000000), blurRadius: 60, offset: Offset(0, 20))];
  static const popover = [BoxShadow(color: Color(0x26000000), blurRadius: 12, offset: Offset(0, 4))];
}
```

接入方式：`CupertinoThemeData(scaffoldBackgroundColor: PebbleColors.main, barBackgroundColor: PebbleColors.sidebar, primaryColor: PebbleColors.accent)` 替换 `main.dart:129` 现有主题；页面内颜色一律经 `PebbleColors.xxx.resolveFrom(context)` 或 `CupertinoDynamicColor.resolve` 取值，禁止再写 `Color(0x…)` 字面量与 `CupertinoColors.systemBackground/secondaryLabel/separator` 作为品牌面色（系统语义色仅保留给开关、警告等系统控件）。

---

## 4. 「一模一样」在 Flutter 里做不到像素级的项与近似方案

| 项 | 为何做不到 | 近似方案 |
|---|---|---|
| Web 滚动条造型 | 旧为 WebKit 私有样式：10px 宽、thumb 带 3px 透明边 + `background-clip: content-box` 的内嵌胶囊、仅 hover/focus 时变色（`styles/index.css:165`、`styles/index.css:178`）。Flutter 桌面滚动条走平台 `Scrollbar`（macOS 更是系统覆盖式滚动条，随系统设置显隐），无法复刻该造型 | 用 `CupertinoScrollbar` 并把 thumb 颜色/圆角调至令牌值；接受显隐行为随系统 |
| 背景图玻璃层混合比 | 旧为 `color-mix(面色 76%/78%/68%, transparent)` + `backdrop-filter: blur(18px) saturate(1.02)` 的精确合成（`styles/index.css:83`、`styles/index.css:88`、`styles/index.css:98`）。Flutter 无 `color-mix` 语义，`BackdropFilter` 的模糊 + 饱和度叠加顺序与浏览器合成管线不同，且当前 Flutter 实现里 `BackdropFilter` **0 处使用**、背景图模式下只是把 scaffold 设透明（`main.dart:131`） | `BackdropFilter(ImageFilter.compose(blur 18, saturation 1.02))` + alpha 分别取 0.76/0.78/0.68 的令牌色叠加；视觉接近即可，逐像素不承诺 |
| Tiptap（ProseMirror）编辑器内部 | 旧编辑器的光标、选区、IME 组字、占位符、排版基线由浏览器排版引擎决定（`features/compose/ComposeView.tsx:3`）；flutter_quill 是自绘排版，内部行为不可能像素一致 | 对齐外度量（字号 14、行高 1.7、内边距 18/22、工具栏 28×28）与内容语义，编辑区内部接受差异 |
| 字体渲染 | 旧 Web 渲染与 Flutter 的 Skia/Impeller 渲染在同字号下字重观感、抗锯齿、基线位置有细微差；旧栈还含 `"Segoe UI", Roboto` 等平台回退（`styles/index.css:55`） | 锁定字体族顺序、字号字重按令牌；渲染差接受 |
| 邮件 HTML 正文排版 | 旧走 Shadow DOM + 浏览器排版（`components/ShadowDomEmail.tsx:155`）；Flutter 主路径 WebView 在 Apple 平台同为 WebKit、接近，但在 Android WebView 与 Windows/Linux 回退 `HtmlWidget`（`message_html_view.dart:421`）时排版引擎不同 | Apple 平台以 WebView 为准对齐 CSS；回退路径只保证内容完整与主题色，不承诺排版一致 |
| 系统弹层组件 | 旧对话框/弹层是自绘 Web 组件（380px ConfirmDialog 等）；Flutter 的 `CupertinoAlertDialog`/`CupertinoActionSheet` 是按 iOS 规范绘制的另一套造型。按 PRODUCT「Cupertino 语言优先」原则，此处**主动不追旧像素** | 保留 Cupertino 系统弹层；仅自绘组件（Toast、命令面板、主题选择器）按旧规格做 |
| 窗口控制按钮 | 旧 Windows 自绘 44×36 按钮、关闭 hover 红底（`components/TitleBar.tsx:80`）；Flutter 桌面窗口 chrome 由各 OS 决定，macOS 红绿灯位置与样式不可改 | Windows 端自绘标题栏时可复刻；macOS 遵循系统，只对齐标题栏高度与底色 |
| hover/focus 的精确触发 | Web 的 `:hover`/`:focus-within` 与 Flutter `MouseRegion`/手势竞技场在嵌套与时序上行为不同（如行 hover 时圆点放大、操作条浮出） | 用 `MouseRegion` + 状态机近似实现，接受触发边界差异 |
| 焦点环造型 | 旧为全局 `2px solid accent + offset 2px + 圆角 4`（`styles/index.css:1029`）；Flutter 的焦点高亮由各控件自理，无全局 outline 机制 | 在自绘组件（列表行、侧栏行、按钮）内统一用令牌画焦点环；系统控件接受默认 |

---

## 附录：未核实清单（本次未取证，结论留空）

1. Flutter `MessageAttachments`（`message_detail_page.dart:1885` 引用）的内部度量与下载状态呈现。
2. 旧 console 阅读主题 `lightSheet` 在旧端的默认开关状态（影响 §2.4 console 行的最终判定）。
3. Flutter 设置中 general 的逐项覆盖（测试通知、启动隐藏到托盘等）、privacy 默认模式三档、remoteWrites 的筛选维度、shortcuts 的冲突提示——仅确认了落点页面，未逐项比对。
4. Flutter 侧系统级减动效（`MediaQuery.disableAnimations` 等）在现有页面中的实际表现。
5. 旧端 `old/tests/` 与 `old/packages/shared` 未审（任务范围为 `src/`）；如其中含 UI 规范或快照测试，改造验收时应纳入回归。
6. 窄屏（手机）形态：旧桌面源码无对应物，本报告未对 Flutter 窄屏 TabBar 形态做旧端对照；其验收基准应为 PRODUCT 的 Cupertino 语言与移动端既有客户端，不在本报告范围。

*报告完。所有源码引用均未改动，仅新增本文件。*
