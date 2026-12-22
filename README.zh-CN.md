<p align="center">
  <img src="src/assets/app-icon.png" alt="Pebble logo" width="120">
</p>

<h1 align="center">Pebble</h1>

<p align="center">
  一个本地优先的桌面邮件客户端，让收件箱更安静、更清晰，也更可控。
</p>

<p align="center">
  <a href="README.md">English</a>
  ·
  <a href="https://github.com/QingJ01/Pebble/releases">发布版本</a>
  ·
  <a href="LICENSE">许可证</a>
</p>

<p align="center">
  <a href="https://github.com/QingJ01/Pebble/releases"><img src="https://img.shields.io/github/v/release/QingJ01/Pebble?style=flat-square&color=d4714e" alt="Release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-blue?style=flat-square" alt="License"></a>
  <a href="https://github.com/QingJ01/Pebble/actions"><img src="https://img.shields.io/github/actions/workflow/status/QingJ01/Pebble/ci.yml?style=flat-square&label=build" alt="Build"></a>
  <img src="https://img.shields.io/badge/platform-Windows%20%7C%20macOS%20%7C%20Linux-lightgrey?style=flat-square" alt="Platform">
</p>

## 项目简介

Pebble 是一个使用 Rust、Tauri 和 React 构建的桌面邮件客户端。它默认把邮件数据、搜索索引、附件、规则和应用设置保存在本机。

Pebble 的设计目标很直接：

- 邮箱应该清晰、快速、安静。
- 邮件工作流应该本地优先，而不是被云端仪表盘绑住。
- 隐私控制应该明确可见，并且可以按单封邮件临时放宽。
- 搜索、稍后提醒、规则和看板应该协同工作，而不是散落在不同工具里。

Pebble 目前支持 Gmail、IMAP、POP3，以及实验性的 Outlook 账户。

## 主要特性

### 本地优先与隐私

- 使用本地 SQLite 数据库存储邮件、文件夹、标签、规则和设置。
- 使用本地 Tantivy 全文索引提供快速搜索。
- 附件保存在应用数据目录下。
- OAuth token 和账号凭据会使用设备本地密钥加密。
- 不包含遥测。
- 网络请求只发生在你启用的功能中：邮件同步、翻译、可选的 WebDAV 设置备份。

### 邮件处理

- 多账户聚合收件箱。
- 支持 Gmail、IMAP、POP3 和实验性的 Outlook。
- 支持线程视图和普通邮件列表视图。
- 支持归档、删除、星标、标记已读、批量操作和恢复。
- 支持邮件稍后提醒。
- 支持全文搜索和高级过滤。
- 支持规则引擎，自动整理邮件。
- 邮件 CSS 渲染，支持内嵌样式。
- 可选允许无效 TLS 证书，兼容自建邮件服务器。

### 效率工具

- 本地通讯录，支持搜索、收藏、备注、多个带标签的邮箱地址，并可从邮件参与者一键创建或查看联系人。
- 收件人自动补全会优先显示已保存联系人，并保留最近联系过的地址。
- 支持导入和导出 vCard（`.vcf`），方便与其他通讯录迁移联系人。重新导入时按规范化邮箱合并；若本地姓名或备注非空，则优先保留本地内容。
- 看板视图，包含 Todo、Waiting、Done 三列。
- 命令面板和键盘优先导航。
- 内置翻译能力，支持双语阅读和自定义快捷键（`T` 翻译选中文字，`Ctrl+Shift+T` 切换双语对照）。
- 深色和浅色主题，支持壁纸背景。
- 内置英文和中文界面。
- 可选的本地文件导入/导出和 WebDAV 备份，用于同步联系人、设置、规则、看板卡片和看板备注。
- 支持自动定时 WebDAV 备份，间隔可配置。

### 平台集成

- macOS 原生红绿灯窗口控制按钮。
- Windows 端可注册为默认邮件客户端（设置 > 通用）。
- 托盘模式：窗口隐藏时仍会保持邮件同步运行。
- 支持启动时隐藏到系统托盘。
- 支持 `mailto:` 协议，可从外部应用唤起写信。

## 本 fork 相对上游的额外功能

本 fork 与上游共用 `v0.1.5`，此后各自演进。下面这些只在本分支里有，`QingJ01/Pebble` 没有；每条背后的来龙去脉写在 `CHANGELOG.md` 里。

### AI 助手

- 独立的 AI 配置（设置 › AI），与翻译引擎完全隔离：自己的供应商、密钥和存储。支持 OpenAI 兼容接口，也可自定义请求字段和响应路径。
- 阅读视图的邮件摘要卡片，输出界面语言或你指定的语言，支持复制和重新生成。
- 写信侧助手：按语气和长度改写、校对、代写、翻译。结果先进审阅对话框，确认后才写回正文。
- Flutter 阅读器里，摘要与翻译直接以面板形式出现在邮件正文上方（双语对照、复制、重新生成、关闭），不再跳到另一个页面把邮件顶掉。
- 摘要与翻译的语言在「设置 › AI 助手设置 / 翻译服务设置」里选：中文、英文、日文、韩文，摘要还能选「原文」（用邮件本身的语言写摘要）。阅读时点一下就按设置生成，面板里只显示当前用的语言。
- 这两个服务设置页重做了：服务类型、模型、语言都改成可点选的胶囊；保存按钮和结果提示固定在页面底部（不再藏在长表单最下面），有未保存改动时按钮上会标「未保存」，保存成功或失败都当场显示原因。

### 阅读

- 8 套邮件主题——Card、Mailbox、Letter、Console、Claude、微信、Telegram、iMessage——每套同时决定排版和配色，四套品牌皮肤各自带暗色调色板。
- 转发与引用邮件折叠成卡片，包括 Outlook 那种 `<hr>` 加表头的写法；更早的转发链收在下一层。
- 正文链接的右键菜单：复制地址、在浏览器打开、写邮件。在 shadow root 里同样有效——系统原生菜单到不了那里。
- 会议邀请以卡片呈现：时间、地点、组织者、是否取消，并可把原始 `.ics` 交给系统日历。Outlook 用网页链接发来的邀请会直说，而不是装成会议。
- CID 内嵌图片正常显示，加载时给出状态而不是空白框。
- `Esc` 先关掉当前打开的那封信，再管其它事。

### 写信

- 回复和转发把原邮件留在编辑器旁边（宽屏在右，窄屏在上），转发链渲染成只读卡片，不再把表格压平进编辑器。草稿自动保存也会带上引用／转发原文。
- 发送不再是一点就走的动作：邮件会在本地停留五秒，标题栏显示倒计时，点「撤销发送」或按 `Esc` 就能把它取回来。这段时间编辑区冻结，发出去的一定是屏幕上那一份。

### 界面

- `apps/flutter/` 中的 Flutter 迁移预览可按账户和文件夹浏览已有本地邮件，支持聚合收件箱、跨账户或单账户星标邮件、只读「稍后处理」列表、摘要分页与失败重试，也可查询已有的本地全文索引，并只读查看看板的「待办」「等待」「完成」三列。iOS/macOS/Android 原生阅读器可显示经过安全过滤的正文、隐私摘要和附件信息。三个平台均可通过系统选择器保存或分享不超过 25 MiB 的本地附件。逐封邮件的已读、星标及归档／恢复修改仅在明确授权编辑资料库后开放。远程图片默认拦截，明确允许后仅在本次阅读中加载；脚本、其他外部资源与阅读器内跳转仍被禁用。阅读样式会按资料库保存在当前设备上。网页链接需确认目标后交给系统外部应用。授权后支持带进度的手动同步，也可单独开启仅本次会话有效、每 60 秒检查所有账户的前台同步；后台同步／通知、完整账户设置、直接打开附件及 Windows/Linux 正文阅读仍使用原客户端。
- 一个全局动效开关；关掉后所有动画和错峰延迟一并停止。
- 侧边栏账户列表：每个头像上带未读角标，每个邮箱可一键「全部标为已读」——Gmail 与 IMAP 走批量接口，供应商不可达时入队重试。
- 记住窗口位置和大小；若没有仍在使用的显示器包含它，就退回默认位置。
- macOS 26 上自绘窗口缩放手柄；应用图标上的未读角标（Dock、启动器、Windows 任务栏叠加），窗口收进托盘时数字依然准确。
- 列表未读点、悬停操作区、浮层的进入动效，全部受那个动效开关管理。
- 邮件行改为「首字母头像（账户色）+ 未读淡底」；窄屏摘要两行、正文 16pt，桌面端仍是紧凑度量。
- iOS 与 Android 上左滑邮件行露出归档、星标、删除；桌面端保留悬停操作。
- 邮件列表按「今天 / 昨天 / 更早」分组，每组标题带未读数。
- `Cmd+W` 把 Pebble 收到托盘而不是退出——同步和通知照常继续；退出仍用 `Cmd+Q` 或托盘菜单。应用图标角标在启动和窗口回到前台时按已存未读数刷新，不再等同步跑完。
- 新邮件会发系统通知；首次运行默认开启（仍需在系统设置里允许），可在「设置 › 通知」里关掉。
- 邮件正文按内容撑高，滚动的是整个阅读页，而不是正文在自己的框里滚；滚轮与翻页键会交给页面，鼠标停在正文上照样能滚。

### 账号与网络

- Outlook / Exchange Online 的 IMAP 支持 OAuth2 token 登录（XOAUTH2）：自建单租户应用、租户可改、token 过期自动续期。
- iCloud 邮箱一键预设，并提示改用应用专用密码。
- Gmail API 请求会限速，失败会明确报错而不是显示成空邮箱；文件夹同步边抓边存。
- 切换网络或代理后不再「卡住收不到信」：邮件请求一律有超时，不会在断掉的连接上一直等；网络变化（包括切换 Wi‑Fi、VPN/代理接口启停）会立刻触发同步，恢复触发在失败退避期间也能直接探测。
- 「信任发件人」现在对所有邮箱生效，并有一次迁移把旧的按账号记录合并掉。

### 其它

- 搜索、稍后提醒和看板跟随侧边栏选中的账户。
- 双语翻译：原文每段只印一次，且译入读者语言而不是反方向。
- AI 设置里的模型字段变成可选可输入的下拉框。

上游在 `v0.1.5` 之后自己做的事——两套侧边栏样式、附件类型图标、收件人折叠、排版一轮——从 `v0.1.10` 起已经合进本分支。本 fork 默认用「经典」侧边栏，因为上面说的那份账户列表就在它里面。

## 截图

<table>
  <tr>
    <td><img src="site/screenshots/inbox.png" alt="收件箱"><br><b>收件箱</b></td>
    <td><img src="site/screenshots/kanban.png" alt="看板"><br><b>看板</b></td>
  </tr>
  <tr>
    <td><img src="site/screenshots/dark.png" alt="深色模式"><br><b>深色模式</b></td>
    <td><img src="site/screenshots/settings.png" alt="设置"><br><b>设置</b></td>
  </tr>
</table>

## 技术栈

| 层级 | 技术 |
| --- | --- |
| 桌面框架 | Tauri 2 |
| 后端 | Rust |
| 前端 | React 19、TypeScript |
| 状态管理 | Zustand、TanStack Query |
| 数据库 | SQLite / rusqlite |
| 搜索 | Tantivy |
| 样式 | Tailwind CSS 和应用 CSS |
| 国际化 | i18next |

## 开始使用

### 安装

你可以从 [发布版本](https://github.com/QingJ01/Pebble/releases) 页面下载预构建的桌面安装包。

Arch Linux 用户可以通过 AUR 安装 `pebble-bin`：

```bash
yay -S pebble-bin
# 或者
paru -S pebble-bin
```

### 环境要求

- Rust stable
- Node.js 18 或更新版本
- pnpm 8 或更新版本
- 当前平台所需的 Tauri 系统依赖

### 配置文件存储

默认情况下，Pebble 会把数据库、搜索索引、附件、日志、导入的背景图以及本地界面偏好存放在系统应用数据目录下。

你可以在 Pebble 启动前选择自定义或便携配置目录：

- 设置 `PEBBLE_PROFILE_DIR` 为一个绝对路径。
- 在 `pebble.exe` 旁边放置 `pebble-profile.txt`；第一行可以是绝对路径，也可以是相对于可执行文件目录的路径。
- 在 `pebble.exe` 旁边创建 `pebble-profile` 目录，让 Pebble 数据保存在应用旁边。

选中的目录会在下次启动时生效。

### 开发环境

```bash
git clone https://github.com/QingJ01/Pebble.git
cd Pebble

pnpm install
cp .env.example .env

pnpm dev
```

`pnpm dev` 会启动 Vite 前端开发服务，并运行 Tauri 桌面应用。

### 构建

```bash
pnpm build
pnpm build:windows
pnpm build:macos
pnpm build:linux
```

桌面端构建产物会输出到 `target/release/` 和 `target/release/bundle/`。
macOS 构建产物默认不签名，除非你自行配置签名流程。
将未签名的 macOS 构建复制到 `/Applications` 后，请先执行下面的命令再打开应用：

```bash
sudo xattr -cr /Applications/Pebble.app
```

## OAuth 配置

Pebble 可以通过 OAuth 连接 Gmail 和 Outlook。IMAP 账户使用应用内配置的 IMAP/SMTP 凭据。

复制 `.env.example` 为 `.env`，然后填写你需要的提供商配置。

| 变量 | 说明 |
| --- | --- |
| `GOOGLE_CLIENT_ID` | Google OAuth 客户端 ID，推荐使用 Desktop app 类型。 |
| `GOOGLE_CLIENT_SECRET` | 可选。若 Google 登录时报 `client_secret is missing`，再填写该项。 |
| `MICROSOFT_CLIENT_ID` | Microsoft public/native app 客户端 ID。 |
| `MICROSOFT_CLIENT_SECRET` | 可选。public/native Microsoft 应用通常应留空。 |

## 常用命令

| 命令 | 用途 |
| --- | --- |
| `pnpm dev` | 以开发模式运行 Tauri 桌面应用。 |
| `pnpm dev:frontend` | 只启动 Vite 前端开发服务。 |
| `pnpm test` | 使用 Vitest 运行前端测试。 |
| `pnpm build:frontend` | 类型检查并构建前端。 |
| `pnpm build` | 为当前平台构建桌面应用。 |
| `pnpm build:windows` | 构建 Windows NSIS 安装包。 |
| `pnpm build:macos` | 构建未签名的 macOS `.app` 和 `.dmg` 包。 |
| `pnpm build:linux` | 构建 Linux `.AppImage`、`.deb` 和 `.rpm` 包。 |
| `cargo test -p pebble-mail` | 运行邮件模块测试。 |
| `cargo check` | 检查 Rust 工作区。 |

## 项目结构

```text
Pebble/
|-- src/                    React 前端
|   |-- components/         通用 UI 组件
|   |-- features/           收件箱、写信、搜索、看板、设置等功能
|   |-- hooks/              React hooks 和查询工具
|   |-- lib/                IPC API、i18n、通用工具
|   `-- stores/             Zustand 状态管理
|-- src-tauri/              Tauri 应用和 IPC 命令
|-- crates/                 Rust 工作区
|   |-- pebble-core/        共享类型和错误定义
|   |-- pebble-store/       SQLite 持久化
|   |-- pebble-mail/        邮件提供商和同步逻辑
|   |-- pebble-search/      Tantivy 搜索索引
|   |-- pebble-crypto/      凭据加密
|   |-- pebble-oauth/       OAuth 2.0 和 PKCE
|   |-- pebble-rules/       规则引擎
|   |-- pebble-translate/   翻译提供商
|   `-- pebble-privacy/     HTML 清理和追踪保护
|-- tests/                  前端测试
`-- site/                   静态项目站点和截图
```

## 快捷键

| 快捷键 | 操作 |
| --- | --- |
| `J` / `K` | 在邮件列表中上下移动 |
| `Enter` | 打开选中的邮件 |
| `E` | 归档 |
| `S` | 切换星标 |
| `R` | 回复 |
| `A` | 回复全部 |
| `F` | 转发 |
| `C` | 写新邮件 |
| `/` | 聚焦搜索 |
| `T` | 翻译选中文字 |
| `Ctrl+Shift+T` | 切换双语对照 |
| `Esc` | 关闭、取消或返回 |

快捷键可以在设置中查看和自定义。

## Pebble Web

想要自托管的网页版？**[Pebble Web](https://github.com/QingJ01/Pebble-Web)** 提供与桌面版相同的功能，通过 Docker 部署，任何浏览器即可访问。

```bash
curl -fsSL https://raw.githubusercontent.com/QingJ01/Pebble-Web/main/docker-compose.yml -o docker-compose.yml && docker compose up -d
```

Pebble Web 共享相同的 Rust 核心代码和 React 前端。部署到你自己的服务器，随时随地访问邮件。

## 当前状态

Pebble 正在持续开发中。它可以用于日常测试，但邮件客户端会处理敏感数据，不同邮件服务商的行为也存在差异。测试新版本时，请为重要邮件保留备份，并在服务商网页端核对关键操作。

## 参与贡献

欢迎提交 issue 和 pull request。

代码改动请尽量保持聚焦；涉及行为变化时，请补充相应测试。提交前建议运行相关检查：

```bash
pnpm test
pnpm build:frontend
cargo check
```

## 许可证

Pebble 使用 [GNU Affero General Public License v3.0](LICENSE) 许可证。

---

<p align="center">
  由 <a href="https://github.com/QingJ01">QingJ</a> 构建。
  <br>
  友情链接：<a href="https://linux.do">LINUX DO</a>
</p>
