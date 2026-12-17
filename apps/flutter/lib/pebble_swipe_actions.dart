import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;

import 'pebble_tokens.dart';

/// 左滑操作条里的单个动作。
class PebbleSwipeAction {
  const PebbleSwipeAction({
    required this.icon,
    required this.label,
    required this.onPressed,
    this.color,
  });

  final IconData icon;
  final String label;
  final VoidCallback onPressed;

  /// 动作底色；为空时用强调色。
  final Color? color;
}

/// 左滑露出操作条（2026-12-08 新增，仅触屏平台启用）。
///
/// 桌面端保留 hover 操作，不套这个组件。横向拖动时内容整体左移，
/// 露出右端固定宽度的动作按钮；松手后露出比例超过阈值就停住，否则回弹。
/// 动作按钮宽度固定 76，五个以内不会挤。
class PebbleSwipeActions extends StatefulWidget {
  const PebbleSwipeActions({
    super.key,
    required this.child,
    required this.actions,
    this.enabled = true,
  });

  final Widget child;
  final List<PebbleSwipeAction> actions;
  final bool enabled;

  @override
  State<PebbleSwipeActions> createState() => _PebbleSwipeActionsState();
}

class _PebbleSwipeActionsState extends State<PebbleSwipeActions>
    with SingleTickerProviderStateMixin {
  static const double _actionWidth = 76;

  late final AnimationController _animation = AnimationController(
    vsync: this,
    duration: PebbleMotion.panelIn,
  );
  Tween<double>? _tween;
  double _extent = 0;

  @override
  void initState() {
    super.initState();
    _animation.addListener(() {
      final tween = _tween;
      if (tween == null || !mounted) return;
      setState(() => _extent = tween.transform(_animation.value));
    });
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  double get _maxExtent => widget.actions.length * _actionWidth;

  void _animateTo(double target) {
    _tween = Tween<double>(begin: _extent, end: target);
    _animation.forward(from: 0);
  }

  void _onDragUpdate(DragUpdateDetails details) {
    setState(() {
      _extent = (_extent - details.delta.dx).clamp(0.0, _maxExtent);
    });
  }

  void _onDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    if (velocity > 320) {
      _animateTo(0);
      return;
    }
    if (velocity < -320 || _extent > _maxExtent * 0.35) {
      _animateTo(_maxExtent);
      return;
    }
    _animateTo(0);
  }

  Widget _actionButton(PebbleSwipeAction action) {
    return Semantics(
      button: true,
      label: action.label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          _animateTo(0);
          action.onPressed();
        },
        child: SizedBox(
          width: _actionWidth,
          child: ColoredBox(
            color: action.color ?? PebbleColors.accent.resolveFrom(context),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(action.icon, size: 20, color: const Color(0xFFFFFFFF)),
                const SizedBox(height: 4),
                Text(
                  action.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFFFFFFFF),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled || widget.actions.isEmpty) return widget.child;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: (_) => _animation.stop(),
      onHorizontalDragUpdate: _onDragUpdate,
      onHorizontalDragEnd: _onDragEnd,
      child: Stack(
        children: [
          // The foreground may be transparent or lightly tinted for unread
          // mail. Paint only the portion physically uncovered by the gesture.
          if (_extent > 0)
            Positioned(
              right: 0,
              top: 0,
              bottom: 0,
              width: _extent,
              child: ClipRect(
                child: OverflowBox(
                  alignment: Alignment.centerRight,
                  minWidth: _maxExtent,
                  maxWidth: _maxExtent,
                  child: Row(
                    children: [for (final action in widget.actions) _actionButton(action)],
                  ),
                ),
              ),
            ),
          Transform.translate(
            offset: Offset(-_extent, 0),
            child: Semantics(
              // VoiceOver and TalkBack users do not need to perform the
              // horizontal gesture to discover the same actions.
              customSemanticsActions: _extent > 0 ? null : {
                for (final action in widget.actions)
                  CustomSemanticsAction(label: action.label): action.onPressed,
              },
              child: widget.child,
            ),
          ),
        ],
      ),
    );
  }
}
