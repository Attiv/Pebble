import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_tokens.dart';
import 'pebble_touch.dart';

/// Navigation bars retain their actual route title, back behavior and actions.
/// The caption below lives in the route's scroll view, not above the keyboard.
enum PebbleArea {
  accounts(CupertinoIcons.person_crop_rectangle, '邮箱账户', 'Mail accounts'),
  library(CupertinoIcons.archivebox, '资料库', 'Mail library'),
  device(CupertinoIcons.slider_horizontal_3, '本机设置', 'Device preferences'),
  contacts(CupertinoIcons.person_2, '通讯录', 'Address book'),
  writing(CupertinoIcons.pencil, '写作空间', 'Writing desk'),
  mail(CupertinoIcons.envelope, '邮件工作台', 'Mail workspace'),
  board(CupertinoIcons.square_grid_2x2, '看板工作台', 'Board workspace');

  const PebbleArea(this.icon, this.zh, this.en);
  final IconData icon;
  final String zh, en;
}

/// Keep settings forms on one reading axis even in a large desktop pane.
class _SettingsPaper extends InheritedWidget {
  const _SettingsPaper({required super.child});
  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_SettingsPaper>() != null;
  @override
  bool updateShouldNotify(_SettingsPaper oldWidget) => false;
}

class PebbleWorkspacePage extends StatelessWidget {
  const PebbleWorkspacePage({
    super.key,
    required this.area,
    this.navigationBar,
    required this.child,
    this.backgroundColor,
    this.resizeToAvoidBottomInset = true,
  });
  final PebbleArea area;
  final ObstructingPreferredSizeWidget? navigationBar;
  final Widget child;
  final Color? backgroundColor;
  final bool resizeToAvoidBottomInset;
  @override
  Widget build(BuildContext context) {
    final base = CupertinoTheme.of(context).scaffoldBackgroundColor;
    final preferences =
        area == PebbleArea.accounts ||
        area == PebbleArea.library ||
        area == PebbleArea.device;
    final grouped = area != PebbleArea.mail && area != PebbleArea.writing;
    final paper = (grouped ? PebbleColors.sidebar : PebbleColors.main)
        .resolveFrom(context);
    return CupertinoPageScaffold(
      navigationBar: navigationBar,
      backgroundColor: backgroundColor ?? (base.a == 0 ? base : paper),
      resizeToAvoidBottomInset: resizeToAvoidBottomInset,
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: area == PebbleArea.mail ? 980 : 840,
          ),
          child: FocusTraversalGroup(
            policy: ReadingOrderTraversalPolicy(),
            child: SizedBox.expand(
              child: preferences ? _SettingsPaper(child: child) : child,
            ),
          ),
        ),
      ),
    );
  }
}

class PebbleRouteIntro extends StatelessWidget {
  const PebbleRouteIntro(
    this.zh,
    this.en, {
    super.key,
    this.inset = false,
    this.area,
  });
  final String zh, en;
  final bool inset;
  final PebbleArea? area;
  @override
  Widget build(BuildContext context) {
    // The bar already identifies the route. At accessibility sizes or when
    // the keyboard is up, reserve the first viewport for actionable content.
    if (MediaQuery.viewInsetsOf(context).bottom > 0 ||
        MediaQuery.textScalerOf(context).scale(16) > 29) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: EdgeInsets.fromLTRB(inset ? 16 : 0, 4, inset ? 16 : 0, 16),
      child: Text(
        Localizations.localeOf(context).languageCode == 'zh' ? zh : en,
        style: TextStyle(
          color: PebbleColors.textSecondary.resolveFrom(context),
          fontSize: PebbleTouch.enabled ? 15 : 14,
          height: 1.45,
        ),
      ),
    );
  }
}

class PebbleSectionCard extends StatelessWidget {
  const PebbleSectionCard({
    super.key,
    required this.title,
    this.icon,
    required this.children,
  });
  final String title;
  final IconData? icon;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) {
    return PebbleLabeledSection(
      title: title,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }
}

/// Drag indication is ornamental. The sheet's original close/cancel controls
/// remain available to VoiceOver, TalkBack and keyboard users.
class PebbleEditorHeading extends StatelessWidget {
  const PebbleEditorHeading(
    this.text, {
    super.key,
    this.icon = CupertinoIcons.pencil,
    this.section,
  });
  final String text;
  final IconData icon;
  final String? section;
  @override
  Widget build(BuildContext context) {
    final muted = PebbleColors.textSecondary.resolveFrom(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        children: [
          if (MediaQuery.textScalerOf(context).scale(16) < 24) ...[
            ExcludeSemantics(child: Icon(icon, size: 21, color: muted)),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    text,
                    style: TextStyle(
                      fontSize:
                          PebbleTouch.enabled || _SettingsPaper.of(context)
                          ? 20
                          : 18,
                      height: 1.24,
                      fontWeight: FontWeight.w600,
                      color: PebbleColors.text.resolveFrom(context),
                    ),
                  ),
                ),
                if (section != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      section!,
                      style: TextStyle(fontSize: 13, color: muted),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A shortcut binding, not a button. Screen readers announce the text once.
class PebbleKeycap extends StatelessWidget {
  const PebbleKeycap(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(
      color: PebbleColors.sunken.resolveFrom(context),
      borderRadius: BorderRadius.circular(6),
      border: Border.all(color: PebbleColors.border.resolveFrom(context)),
    ),
    child: Text(
      text,
      textAlign: TextAlign.end,
      style: TextStyle(
        fontFamily: 'monospace',
        fontSize: 13,
        fontWeight: FontWeight.w600,
        color: PebbleColors.text.resolveFrom(context),
      ),
    ),
  );
}

/// One reading grid for compact groups and wide preference panes. The label
/// becomes a real left column only when space and type size allow it.
class PebbleLabeledSection extends StatelessWidget {
  const PebbleLabeledSection({
    super.key,
    this.title,
    required this.child,
    this.footnote,
  });
  final String? title, footnote;
  final Widget child;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final settings = _SettingsPaper.of(context);
      final wide =
          !settings &&
          box.maxWidth >= 620 &&
          !PebbleTouch.enabled &&
          MediaQuery.textScalerOf(context).scale(16) < 21 &&
          title != null;
      final caption = Semantics(
        header: true,
        child: Text(
          title ?? '',
          style: TextStyle(
            fontSize: wide ? 14 : 15,
            height: 1.36,
            fontWeight: FontWeight.w600,
            color: PebbleColors.text.resolveFrom(context),
          ),
        ),
      );
      final group = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!wide && title != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
              child: caption,
            ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            decoration: BoxDecoration(
              color: PebbleColors.card.resolveFrom(context),
              border: settings
                  ? Border.all(
                      color: PebbleColors.border.resolveFrom(context),
                      width: .5,
                    )
                  : null,
              borderRadius: BorderRadius.circular(
                settings ? PebbleRadius.xxl : PebbleRadius.card,
              ),
            ),
            child: child,
          ),
          if (footnote != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
              child: Text(
                footnote!,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.45,
                  color: PebbleColors.textSecondary.resolveFrom(context),
                ),
              ),
            ),
        ],
      );
      return Padding(
        padding: const EdgeInsets.only(bottom: PebbleSpace.groupGap),
        child: wide
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 140,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 14),
                      child: caption,
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(child: group),
                ],
              )
            : group,
      );
    },
  );
}

/// A single list row, usable with touch, keyboard and VoiceOver.
class PebbleActionLine extends StatelessWidget {
  final Key? buttonKey;
  const PebbleActionLine({
    super.key,
    this.buttonKey,
    required this.title,
    this.subtitle,
    this.note,
    required this.onPressed,
    this.leading,
    this.destructive = false,
    this.disclose = true,
  });
  final String title;
  final String? subtitle, note;
  final VoidCallback? onPressed;
  final Widget? leading;
  final bool destructive, disclose;
  @override
  Widget build(BuildContext context) {
    final ink = destructive
        ? CupertinoColors.destructiveRed.resolveFrom(context)
        : PebbleColors.text.resolveFrom(context);
    final muted = PebbleColors.textSecondary.resolveFrom(context);
    return CupertinoButton(
      key: buttonKey,
      onPressed: onPressed,
      alignment: AlignmentDirectional.centerStart,
      minimumSize: const Size(44, 48),
      padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 3),
      child: Row(
        children: [
          if (leading != null) ...[
            ExcludeSemantics(child: leading!),
            const SizedBox(width: 11),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: PebbleTouch.enabled ? 16 : 14,
                    fontWeight: FontWeight.w500,
                    color: onPressed == null ? muted : ink,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 3),
                  Text(
                    subtitle!,
                    style: TextStyle(fontSize: 13, height: 1.35, color: muted),
                  ),
                ],
                if (note != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(
                      note!,
                      style: TextStyle(
                        color: muted,
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (disclose) ...[
            const SizedBox(width: 10),
            ExcludeSemantics(
              child: Icon(
                CupertinoIcons.chevron_forward,
                size: 14,
                color: muted,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Opaque editor surface: readable over a busy inbox, no duplicative glass panels.
class PebbleEditorSurface extends StatelessWidget {
  const PebbleEditorSurface({
    super.key,
    required this.child,
    this.settings = false,
  });
  final bool settings;
  final Widget child;
  @override
  Widget build(BuildContext context) => CupertinoPopupSurface(
    isSurfacePainted: false,
    blurSigma: 0,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: (settings ? PebbleColors.sidebar : PebbleColors.card)
            .resolveFrom(context),
        borderRadius: BorderRadius.circular(
          settings ? PebbleRadius.card : PebbleRadius.panel,
        ),
        border: Border.all(
          width: .6,
          color: PebbleColors.border.resolveFrom(context),
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(
          settings ? PebbleRadius.card : PebbleRadius.panel,
        ),
        child: settings ? _SettingsPaper(child: child) : child,
      ),
    ),
  );
}

class PebbleStateNote extends StatelessWidget {
  const PebbleStateNote({
    super.key,
    this.title,
    required this.message,
    this.live = false,
  });
  final String? title;
  final String message;
  final bool live;
  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: live,
    child: Container(
      alignment: AlignmentDirectional.centerStart,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsetsDirectional.fromSTEB(12, 4, 4, 4),
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(
            width: 3,
            color: PebbleColors.accent.resolveFrom(context),
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (title != null) ...[
            Text(
              title!,
              style: TextStyle(
                color: PebbleColors.text.resolveFrom(context),
                fontWeight: FontWeight.w600,
                fontSize: 16,
              ),
            ),
            const SizedBox(height: 4),
          ],
          Text(
            message,
            style: TextStyle(
              color: PebbleColors.text.resolveFrom(context),
              height: 1.45,
              fontSize: 15,
            ),
          ),
        ],
      ),
    ),
  );
}

/// Page-local jump links. These do not create another route or hide fields.
class PebbleSectionLinks extends StatelessWidget {
  const PebbleSectionLinks(this.sections, {super.key});
  final List<(String, GlobalKey)> sections;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Wrap(
      spacing: 12,
      runSpacing: 0,
      children: [
        for (final section in sections)
          CupertinoButton(
            minimumSize: Size(44, PebbleTouch.target),
            padding: const EdgeInsets.symmetric(horizontal: 2),
            onPressed: () {
              final anchor = section.$2.currentContext;
              if (anchor != null) {
                Scrollable.ensureVisible(
                  anchor,
                  alignment: .04,
                  duration: MediaQuery.disableAnimationsOf(context)
                      ? Duration.zero
                      : const Duration(milliseconds: 220),
                );
              }
            },
            child: Text(
              section.$1,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: CupertinoTheme.of(context).primaryColor,
              ),
            ),
          ),
      ],
    ),
  );
}

class PebbleSectionCaption extends StatelessWidget {
  const PebbleSectionCaption(this.title, {super.key});
  final String title;
  @override
  Widget build(BuildContext context) => Semantics(
    header: true,
    child: Container(
      padding: const EdgeInsets.only(top: 18, bottom: 8),
      alignment: AlignmentDirectional.centerStart,
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(
            width: .65,
            color: PebbleColors.border.resolveFrom(context),
          ),
        ),
      ),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w600,
          color: PebbleColors.text.resolveFrom(context),
        ),
      ),
    ),
  );
}
