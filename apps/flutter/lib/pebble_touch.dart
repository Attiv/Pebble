import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;

import 'pebble_tokens.dart';

/// Platform, not window width: resizing the desktop app must never opt into
/// the phone visual language. iPad keeps the same typographic identity.
abstract final class PebbleTouch {
  static bool get enabled =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  static double get target => !enabled
      ? 32
      : defaultTargetPlatform == TargetPlatform.android
      ? 48
      : 44;

  static Color wash(BuildContext context, Color color, [double alpha = .12]) =>
      Color.alphaBlend(
        color.withValues(alpha: alpha),
        PebbleColors.card.resolveFrom(context),
      );

  // Preserve the chosen hue, including custom account colors, while ensuring
  // initials, actions and small labels remain legible on their actual surface.
  static Color ink(Color hue, Color surface) {
    double ratio(Color a, Color b) {
      final aL = a.computeLuminance(), bL = b.computeLuminance();
      return aL > bL ? (aL + .05) / (bL + .05) : (bL + .05) / (aL + .05);
    }

    if (ratio(hue, surface) >= 4.5) return hue;
    const black = Color(0xFF000000), white = Color(0xFFFFFFFF);
    final target = ratio(black, surface) > ratio(white, surface)
        ? black
        : white;
    for (var i = 1; i <= 12; i++) {
      final candidate = Color.lerp(hue, target, i / 12)!;
      if (ratio(candidate, surface) >= 4.5) return candidate;
    }
    return target;
  }
}

/// An inset ink stamp echoes a physical letter without adding decorative
/// semantics or motion to otherwise quiet reading surfaces.
class PebblePostmark extends StatelessWidget {
  const PebblePostmark({super.key, required this.icon});
  final IconData icon;
  @override
  Widget build(BuildContext context) {
    final accent = PebbleColors.accent.resolveFrom(context);
    final paper = PebbleTouch.wash(context, accent, .08);
    return ExcludeSemantics(
      child: Container(
        width: 60,
        height: 60,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: paper, shape: BoxShape.circle),
        child: Icon(icon, color: PebbleTouch.ink(accent, paper), size: 28),
      ),
    );
  }
}

class PebbleTouchState extends StatelessWidget {
  const PebbleTouchState({
    super.key,
    required this.icon,
    required this.title,
    this.detail,
    this.actionLabel,
    this.onAction,
  });
  final IconData icon;
  final String title;
  final String? detail, actionLabel;
  final VoidCallback? onAction;
  @override
  Widget build(BuildContext context) {
    final primary = PebbleColors.text.resolveFrom(context);
    final accent = PebbleColors.accent.resolveFrom(context);
    final secondary = PebbleTouch.ink(
      PebbleColors.textSecondary.resolveFrom(context),
      PebbleColors.main.resolveFrom(context),
    );
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 338),
      child: SingleChildScrollView(
        primary: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            PebblePostmark(icon: icon),
            const SizedBox(height: 15),
            Semantics(
              header: true,
              child: Text(
                title,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  height: 1.18,
                  letterSpacing: -.55,
                  color: primary,
                ),
              ),
            ),
            if (detail != null && detail!.isNotEmpty) ...[
              const SizedBox(height: 9),
              Text(
                detail!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 15, height: 1.46, color: secondary),
              ),
            ],
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 22),
              CupertinoButton(
                color: accent,
                minimumSize: const Size(48, 48),
                borderRadius: BorderRadius.circular(PebbleRadius.control),
                padding: const EdgeInsets.symmetric(
                  horizontal: 22,
                  vertical: 12,
                ),
                onPressed: onAction,
                child: Text(
                  actionLabel!,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: PebbleTouch.ink(const Color(0xffffffff), accent),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class PebbleActiveTabIcon extends StatelessWidget {
  const PebbleActiveTabIcon(this.icon, {super.key});
  final IconData icon;
  @override
  Widget build(BuildContext context) {
    final accent = PebbleColors.accent.resolveFrom(context);
    final background = PebbleTouch.wash(context, accent);
    return Container(
      width: 50,
      height: 29,
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(11),
      ),
      alignment: Alignment.center,
      child: Icon(icon, size: 21, color: PebbleTouch.ink(accent, background)),
    );
  }
}
