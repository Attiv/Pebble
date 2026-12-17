// Task navigation and form primitives for settings that have several distinct jobs.
import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_tokens.dart';
import 'pebble_secondary.dart';
import 'pebble_touch.dart';

typedef ToolDestination = ({String id, String label, IconData icon});
Color _ink(BuildContext c) => PebbleColors.text.resolveFrom(c);
Color _muted(BuildContext c) => PebbleColors.textSecondary.resolveFrom(c);
Color _accent(BuildContext c) => PebbleColors.accent.resolveFrom(c);

class ToolWorkspace extends StatelessWidget {
  const ToolWorkspace({
    super.key,
    required this.items,
    required this.selected,
    required this.onSelect,
    required this.child,
    required this.navLabel,
    this.contentKey,
  });
  final List<ToolDestination> items;
  final String selected, navLabel;
  final String? contentKey;
  final ValueChanged<String>? onSelect;
  final Widget child;
  @override
  Widget build(BuildContext c) => SafeArea(
    child: SingleChildScrollView(
      key: PageStorageKey('tool-scroll-${contentKey ?? selected}'),
      padding: EdgeInsets.fromLTRB(
        PebbleTouch.enabled ? 16 : 24,
        16,
        PebbleTouch.enabled ? 16 : 24,
        32,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingsTasks(
            label: navLabel,
            items: items,
            selected: selected,
            onSelect: onSelect,
          ),
          child,
        ],
      ),
    ),
  );
}

/// A local task switcher. No second sidebar inside the settings split view.
/// At large type it becomes a vertical list rather than truncating actions.
class SettingsTasks extends StatelessWidget {
  const SettingsTasks({
    super.key,
    required this.items,
    required this.label,
    required this.selected,
    required this.onSelect,
  });
  final List<ToolDestination> items;
  final String selected, label;
  final ValueChanged<String>? onSelect;

  @override
  Widget build(BuildContext c) => LayoutBuilder(
    builder: (context, box) {
      final scale = MediaQuery.textScalerOf(c).scale(14);
      final stacked = box.maxWidth / items.length < 6 * scale;
      final icons = stacked || box.maxWidth / items.length > 10 * scale;
      Widget task(ToolDestination item) {
        final active = item.id == selected;
        final ink = active
            ? PebbleTouch.ink(_accent(c), PebbleColors.card.resolveFrom(c))
            : _muted(c);
        return Semantics(
          selected: active,
          child: CupertinoButton(
            key: ValueKey('section-${item.id}'),
            minimumSize: Size(44, PebbleTouch.enabled ? 48 : 44),
            padding: EdgeInsets.symmetric(
              horizontal: stacked ? 12 : 5,
              vertical: 8,
            ),
            borderRadius: BorderRadius.circular(PebbleRadius.lg),
            color: active ? PebbleColors.card.resolveFrom(c) : null,
            foregroundColor: ink,
            onPressed: onSelect == null ? null : () => onSelect!(item.id),
            child: Row(
              mainAxisAlignment: stacked
                  ? MainAxisAlignment.start
                  : MainAxisAlignment.center,
              children: [
                if (icons) ...[
                  Icon(item.icon, size: 17),
                  const SizedBox(width: 8),
                ],
                Flexible(
                  child: Text(
                    item.label,
                    textAlign: stacked ? TextAlign.start : TextAlign.center,
                    style: TextStyle(
                      color: ink,
                      fontSize: 14,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      }

      return Semantics(
        container: true,
        label: label,
        child: Container(
          margin: const EdgeInsets.only(bottom: 20),
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: PebbleColors.sunken.resolveFrom(c),
            borderRadius: BorderRadius.circular(PebbleRadius.xxl),
          ),
          child: stacked
              ? Column(children: [for (final item in items) task(item)])
              : Row(
                  children: [
                    for (final item in items) Expanded(child: task(item)),
                  ],
                ),
        ),
      );
    },
  );
}

class ToolTitle extends StatelessWidget {
  const ToolTitle(this.title, this.detail, {this.icon, super.key});
  final String title, detail;
  final IconData? icon;
  @override
  Widget build(BuildContext c) => Padding(
    padding: const EdgeInsets.only(bottom: PebbleSpace.groupGap),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            if (icon != null && MediaQuery.textScalerOf(c).scale(16) < 24) ...[
              ExcludeSemantics(child: Icon(icon, size: 21, color: _muted(c))),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Semantics(
                header: true,
                child: Text(
                  title,
                  style: TextStyle(
                    color: _ink(c),
                    fontSize: 21,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -.3,
                  ),
                ),
              ),
            ),
          ],
        ),
        if (detail.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            detail,
            style: TextStyle(color: _muted(c), fontSize: 14, height: 1.42),
          ),
        ],
      ],
    ),
  );
}

class ToolSection extends StatelessWidget {
  const ToolSection(this.title, this.children, {this.note, super.key});
  final String title;
  final String? note;
  final List<Widget> children;
  @override
  Widget build(BuildContext c) {
    return PebbleLabeledSection(
      title: title,
      footnote: note,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

class ToolHint extends StatelessWidget {
  const ToolHint(this.message, {super.key});
  final String message;
  @override
  Widget build(BuildContext c) => Text(
    message,
    style: TextStyle(fontSize: 13, height: 1.45, color: _muted(c)),
  );
}

class ToolCommand extends StatelessWidget {
  const ToolCommand(
    this.id,
    this.label,
    this.icon,
    this.onPressed, {
    this.primary = false,
    this.destructive = false,
    super.key,
  });
  final String id, label;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool primary, destructive;
  @override
  Widget build(BuildContext c) {
    final brand = PebbleTouch.ink(_accent(c), CupertinoColors.white);
    final fg = onPressed == null
        ? _muted(c)
        : primary
        ? CupertinoColors.white
        : destructive
        ? CupertinoColors.destructiveRed.resolveFrom(c)
        : _ink(c);
    final desktop =
        MediaQuery.sizeOf(c).width >= 670 &&
        MediaQuery.textScalerOf(c).scale(15) < 24;
    final button = Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: CupertinoButton(
        key: ValueKey(id),
        minimumSize: Size(44, PebbleTouch.enabled ? 48 : 44),
        color: primary ? brand : null,
        foregroundColor: fg,
        padding: EdgeInsets.symmetric(
          horizontal: primary ? 14 : 1,
          vertical: 7,
        ),
        alignment: AlignmentDirectional.centerStart,
        borderRadius: BorderRadius.circular(10),
        onPressed: onPressed,
        child: Row(
          children: [
            Icon(icon, size: 18, color: fg),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: primary ? FontWeight.w600 : FontWeight.w500,
                  color: fg,
                ),
              ),
            ),
            if (primary && !desktop) ...[
              const SizedBox(width: 6),
              Icon(CupertinoIcons.arrow_right, size: 15, color: fg),
            ],
          ],
        ),
      ),
    );
    if (primary && desktop) {
      return Align(
        alignment: AlignmentDirectional.centerStart,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 240),
          child: button,
        ),
      );
    }
    return button;
  }
}

class ToolFact extends StatelessWidget {
  const ToolFact(this.label, this.value, {super.key});
  final String label, value;
  @override
  Widget build(BuildContext c) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Text(label, style: TextStyle(color: _muted(c), fontSize: 14)),
        ),
        const SizedBox(width: 12),
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.end,
            style: TextStyle(
              color: _ink(c),
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    ),
  );
}

/// A secondary explanation or network override, not an automatic consent step.
class SettingsDisclosure extends StatefulWidget {
  const SettingsDisclosure({
    super.key,
    required this.label,
    required this.summary,
    required this.children,
  });
  final String label;
  final String? summary;
  final List<Widget> children;
  @override
  State<SettingsDisclosure> createState() => _SettingsDisclosureState();
}

class _SettingsDisclosureState extends State<SettingsDisclosure> {
  bool opened = false;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Semantics(
        expanded: opened,
        child: CupertinoButton(
          minimumSize: Size(44, PebbleTouch.enabled ? 48 : 44),
          alignment: AlignmentDirectional.centerStart,
          padding: const EdgeInsets.symmetric(vertical: 10),
          onPressed: () => setState(() => opened = !opened),
          child: Row(
            children: [
              Icon(
                opened
                    ? CupertinoIcons.chevron_down
                    : CupertinoIcons.chevron_right,
                size: 13,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  widget.label,
                  style: TextStyle(
                    color: _ink(context),
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (widget.summary != null)
                Flexible(
                  child: Text(
                    widget.summary!,
                    textAlign: TextAlign.end,
                    style: TextStyle(color: _muted(context), fontSize: 13),
                  ),
                ),
            ],
          ),
        ),
      ),
      if (opened) ...widget.children,
    ],
  );
}
