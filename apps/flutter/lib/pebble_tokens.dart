import 'package:cupertino_ui/cupertino_ui.dart';

/// Pebble 设计令牌层 —— 数值对齐旧 Tauri UI（old/src/styles/index.css 与组件实测）。
/// 页面层一律经此取值，不再散写 Color(0x…) 字面量或借 Cupertino 系统语义色作品牌面色。
/// 规范来源：apps/flutter/UI_PARITY_AUDIT.md §3.2。
abstract final class PebbleColors {
  /// Active palette, set by the app root from UiThemePreferences
  /// before the tree builds. Token getters resolve through it.
  static PebblePalette palette = PebblePalette.native;
  static bool get _warm => palette == PebblePalette.warm;

  // 强调色（随调色板与亮度解析）
  static const _accentNative = CupertinoDynamicColor.withBrightness(
    color: Color(0xFF007AFF),
    darkColor: Color(0xFF0A84FF),
  );
  static const _accentWarm = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFC85F38),
    darkColor: Color(0xFFE8835F),
  );
  static CupertinoDynamicColor get accent =>
      _warm ? _accentWarm : _accentNative;

  // A 原生深邃：冷灰蓝分层，侧栏最深
  static const sidebarNL = Color(0xFFF5F5F7);
  static const sidebarND = Color(0xFF161617);
  static const sidebarHoverNL = Color(0xFFECECF0);
  static const sidebarHoverND = Color(0xFF232326);
  static const sidebarActiveNL = Color(0x24007AFF);
  static const sidebarActiveND = Color(0x380A84FF);
  static const mainNL = Color(0xFFFFFFFF);
  static const mainND = Color(0xFF1C1C1E);
  static const cardNL = Color(0xFFFFFFFF);
  static const cardND = Color(0xFF2C2C2E);
  static const borderNL = Color(0x14000000);
  static const borderND = Color(0x14FFFFFF);
  static const textNL = Color(0xFF1D1D1F);
  static const textND = Color(0xFFF5F5F7);
  static const textSecondaryNL = Color(0xFF6E6E73);
  static const textSecondaryND = Color(0xFFA1A1A6);

  // B 暖陶重塑：暖炭分层，陶土提亮
  static const sidebarWL = Color(0xFFF7F1EA);
  static const sidebarWD = Color(0xFF1A1512);
  static const sidebarHoverWL = Color(0xFFF0E6DA);
  static const sidebarHoverWD = Color(0xFF251E19);
  static const sidebarActiveWL = Color(0x26C85F38);
  static const sidebarActiveWD = Color(0x33E8835F);
  static const mainWL = Color(0xFFFFFBF7);
  static const mainWD = Color(0xFF201B18);
  static const cardWL = Color(0xFFFFFFFF);
  static const cardWD = Color(0xFF2A2320);
  static const borderWL = Color(0xFFEDE3D8);
  static const borderWD = Color(0x17E8D5C3);
  static const textWL = Color(0xFF241C15);
  static const textWD = Color(0xFFF3EDE8);
  static const textSecondaryWL = Color(0xFF7A6A5C);
  static const textSecondaryWD = Color(0xFFB8A99C);

  // 旧名兼容（指向 A 组）
  static const sidebarL = sidebarNL;
  static const sidebarHoverL = sidebarHoverNL;
  static const sidebarActiveL = sidebarActiveNL;
  static const mainL = mainNL;
  static const cardL = cardNL;
  static const borderL = borderNL;
  static const textL = textNL;
  static const textSecondaryL = textSecondaryNL;
  static const sidebarD = sidebarND;
  static const sidebarHoverD = sidebarHoverND;
  static const sidebarActiveD = sidebarActiveND;
  static const mainD = mainND;
  static const cardD = cardND;
  static const borderD = borderND;
  static const textD = textND;
  static const textSecondaryD = textSecondaryND;

  static const hoverL = Color(0x0D000000);
  static const secondaryFillL = Color(0x0F000000);
  static const hoverD = Color(0x0FFFFFFF);
  static const secondaryFillD = Color(0x14FFFFFF);

  // 语义
  static const star = Color(0xFFF59E0B);
  static const danger = Color(0xFFEF4444);
  static const warning = Color(0xFFD97706);
  static const success = Color(0xFF16A34A);

  // 动态色（随调色板与亮度解析）
  static CupertinoDynamicColor get sidebar =>
      CupertinoDynamicColor.withBrightness(
        color: _warm ? sidebarWL : sidebarNL,
        darkColor: _warm ? sidebarWD : sidebarND,
      );
  static CupertinoDynamicColor get sidebarHover =>
      CupertinoDynamicColor.withBrightness(
        color: _warm ? sidebarHoverWL : sidebarHoverNL,
        darkColor: _warm ? sidebarHoverWD : sidebarHoverND,
      );
  static CupertinoDynamicColor get sidebarActive =>
      CupertinoDynamicColor.withBrightness(
        color: _warm ? sidebarActiveWL : sidebarActiveNL,
        darkColor: _warm ? sidebarActiveWD : sidebarActiveND,
      );
  static CupertinoDynamicColor get main => CupertinoDynamicColor.withBrightness(
    color: _warm ? mainWL : mainNL,
    darkColor: _warm ? mainWD : mainND,
  );
  static CupertinoDynamicColor get card => CupertinoDynamicColor.withBrightness(
    color: _warm ? cardWL : cardNL,
    darkColor: _warm ? cardWD : cardND,
  );
  static CupertinoDynamicColor get border =>
      CupertinoDynamicColor.withBrightness(
        color: _warm ? borderWL : borderNL,
        darkColor: _warm ? borderWD : borderND,
      );
  static CupertinoDynamicColor get text => CupertinoDynamicColor.withBrightness(
    color: _warm ? textWL : textNL,
    darkColor: _warm ? textWD : textND,
  );
  static CupertinoDynamicColor get textSecondary =>
      CupertinoDynamicColor.withBrightness(
        color: _warm ? textSecondaryWL : textSecondaryNL,
        darkColor: _warm ? textSecondaryWD : textSecondaryND,
      );
  // 新增层级（2026-12-08 重设计）：下沉面（搜索框/输入框/填充块）、
  // 未读淡底（5–6% 强调色）、三级文字（时间戳、分组标题）。
  static const sunkenNL = Color(0xFFF5F5F7);
  static const sunkenND = Color(0xFF18181A);
  static const sunkenWL = Color(0xFFFBF5EE);
  static const sunkenWD = Color(0xFF1C1714);
  static const unreadTintNL = Color(0x08007AFF);
  static const unreadTintND = Color(0x1A0A84FF);
  static const unreadTintWL = Color(0x09C85F38);
  static const unreadTintWD = Color(0x1AE8835F);
  static const textTertiaryNL = Color(0xFF6C6C73);
  static const textTertiaryND = Color(0xFFAEAEB6);
  static const textTertiaryWL = Color(0xFF776957);
  static const textTertiaryWD = Color(0xFFB6A594);

  static CupertinoDynamicColor get sunken =>
      CupertinoDynamicColor.withBrightness(
        color: _warm ? sunkenWL : sunkenNL,
        darkColor: _warm ? sunkenWD : sunkenND,
      );
  static CupertinoDynamicColor get unreadTint =>
      CupertinoDynamicColor.withBrightness(
        color: _warm ? unreadTintWL : unreadTintNL,
        darkColor: _warm ? unreadTintWD : unreadTintND,
      );
  static CupertinoDynamicColor get textTertiary =>
      CupertinoDynamicColor.withBrightness(
        color: _warm ? textTertiaryWL : textTertiaryNL,
        darkColor: _warm ? textTertiaryWD : textTertiaryND,
      );

  static const hover = CupertinoDynamicColor.withBrightness(
    color: hoverL,
    darkColor: hoverD,
  );
  static const secondaryFill = CupertinoDynamicColor.withBrightness(
    color: secondaryFillL,
    darkColor: secondaryFillD,
  );
}

enum PebblePalette { native, warm }

/// Compact typography for supporting controls; content uses PebbleDensity.
abstract final class PebbleType {
  static const double caption = 12; // 分区标签、徽标、时间戳
  static const double badge = 11; // 头像角标
  static const double snippet = 13; // 摘要、次级行
  static const double subject = 13.5; // 列表主题行
  static const double body = 14; // 列表主行、常规正文
  static const double bodyLarge = 15; // 详情发件人
  static const double title = 15; // 工具栏、列头
  static const double titleLarge = 17; // 对话框标题、写信标题
  static const double mailBody = 14; // 邮件正文默认值（各阅读主题另有覆盖 13.5–16.5）
  static const FontWeight regular = FontWeight.w400;
  static const FontWeight medium = FontWeight.w500;
  static const FontWeight semibold = FontWeight.w600;
  static const FontWeight bold = FontWeight.w700;
}

/// 间距与度量（px）
abstract final class PebbleSpace {
  static const double xs = 2,
      sm = 4,
      md = 8,
      lg = 12,
      xl = 16,
      xxl = 20,
      huge = 32;
  static const double sidebarWidth = 232, sidebarCollapsedWidth = 48;
  static const double titleBarHeight = 44, statusBarHeight = 24;
  static const double sidebarRowPaddingH = 10, sidebarRowPaddingV = 6;
  static const double listRowHeight = 76,
      listRowPaddingH = 14,
      listRowPaddingV = 10;
  static const double searchFieldHeight = 42;
  static const double toolbarPaddingH = 18, toolbarPaddingV = 12;
  static const double pagePadding = 20;
  static const double settingsContentMaxWidth = 640;
  static const double listPaneMin = 260, listPaneMax = 360; // 宽比 32%

  /// 触控目标下限（2026-12-08）：任何可点元素在手机上不小于 44×44。
  static const double touchTarget = 44;
  static const double groupGap = 20;
  static const double gutter = 16;
}

/// 密度分档（2026-12-08 重设计）。
///
/// 手机按触控重排信息，桌面保留紧凑但把过小的字号抬到 12 以上。
/// 页面层通过这里的取值器拿字号与度量，不再直接写死 13/12.5/11。
abstract final class PebbleDensity {
  static const double breakpoint = 900;

  /// 窄屏（手机 / 窄窗口）走触控密度。
  static bool isCompact(BuildContext context) =>
      MediaQuery.sizeOf(context).width < breakpoint;

  static double sender(BuildContext context) => isCompact(context) ? 16 : 14;
  static double subject(BuildContext context) => isCompact(context) ? 15 : 13.5;
  static double snippet(BuildContext context) => isCompact(context) ? 14 : 12.5;
  static double meta(BuildContext context) => isCompact(context) ? 13 : 12;
  static double avatar(BuildContext context) => isCompact(context) ? 40 : 32;
  static double rowPaddingH(BuildContext context) =>
      isCompact(context) ? 16 : 14;
  static double rowPaddingV(BuildContext context) =>
      isCompact(context) ? 12 : 11;
  static double rowMinHeight(BuildContext context) =>
      isCompact(context) ? 88 : 72;
  static int snippetLines(BuildContext context) => isCompact(context) ? 2 : 1;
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

  // 2026-12-08 起新界面只用这四档；上面的旧档位保留给尚未重做的页面。
  static const double control = 10; // 按钮、输入框、搜索框
  static const double card = 14; // 卡片、分组列表
  static const double panel = 20; // 面板、弹层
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
  static Duration rowDelay(int index) =>
      Duration(milliseconds: index <= 0 ? 0 : (index >= 5 ? 150 : 25 * index));
}

/// 阴影
abstract final class PebbleShadows {
  static const fab = [
    BoxShadow(color: Color(0x33000000), blurRadius: 12, offset: Offset(0, 4)),
  ];
  static const panel = [
    BoxShadow(color: Color(0x40000000), blurRadius: 50, offset: Offset(0, 25)),
  ];
  static const dialog = [
    BoxShadow(color: Color(0x4D000000), blurRadius: 60, offset: Offset(0, 20)),
  ];
  static const popover = [
    BoxShadow(color: Color(0x26000000), blurRadius: 12, offset: Offset(0, 4)),
  ];
}
