import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_touch.dart';
import 'pebble_tokens.dart';

class PebbleEmptyState extends StatelessWidget {
  const PebbleEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    if (PebbleTouch.enabled) {
      return Center(child: SingleChildScrollView(padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: PebbleTouchState(icon: icon, title: title, detail: subtitle, actionLabel: actionLabel, onAction: onAction)));
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 34,
              color: PebbleColors.textSecondary.resolveFrom(context),
            ),
            const SizedBox(height: 12),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: PebbleColors.text.resolveFrom(context),
              ),
            ),
            if (subtitle != null) ...[
              const SizedBox(height: 6),
              Text(
                subtitle!,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: PebbleType.body,
                  color: PebbleColors.textSecondary.resolveFrom(context),
                ),
              ),
            ],
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 16),
              CupertinoButton.filled(
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 10,
                ),
                borderRadius: BorderRadius.circular(PebbleRadius.control),
                onPressed: onAction,
                child: Text(
                  actionLabel!,
                  style: const TextStyle(
                    fontSize: PebbleType.body,
                    color: Color(0xFFFFFFFF),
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

/// Shimmering placeholder bars (legacy 1.5s skeleton sweep), used while
/// content loads. Honors reduced-motion by rendering static bars.
class PebbleSkeleton extends StatefulWidget {
  const PebbleSkeleton({super.key, this.rows = 3});

  final int rows;

  @override
  State<PebbleSkeleton> createState() => _PebbleSkeletonState();
}

class _PebbleSkeletonState extends State<PebbleSkeleton>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
      _controller.value = 0.4;
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final base = PebbleColors.hover.resolveFrom(context);
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final alpha = 0.35 + 0.3 * _controller.value;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < widget.rows; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Container(
                  height: 12,
                  decoration: BoxDecoration(
                    color: base.withValues(alpha: alpha),
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
