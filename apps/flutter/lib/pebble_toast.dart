import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_tokens.dart';

/// Toast kinds, coloured after the legacy UI's type edge.
enum PebbleToastKind { info, success, error }

/// Global toast surface matching the legacy UI (UI_PARITY_AUDIT.md §2.11):
/// bottom-right stack (bottom 56, right 24), 280–420 wide, a 3px type
/// coloured left edge, 200ms entrance, 3s lifetime (5s for errors).
///
/// Mount one [PebbleToastHost] above the app content; call
/// [PebbleToast.show] from anywhere. The inline status texts pages already
/// render stay untouched — toasts are an additional, transient channel.
abstract final class PebbleToast {
  static _PebbleToastHostState? _host;

  static void show(
    String message, {
    PebbleToastKind kind = PebbleToastKind.info,
  }) {
    _host?.add(message, kind);
  }
}

class PebbleToastHost extends StatefulWidget {
  const PebbleToastHost({super.key, required this.child});

  final Widget child;

  @override
  State<PebbleToastHost> createState() => _PebbleToastHostState();
}

class _ToastEntry {
  _ToastEntry(this.id, this.message, this.kind);

  final int id;
  final String message;
  final PebbleToastKind kind;
  Timer? timer;
  var leaving = false;
}

class _PebbleToastHostState extends State<PebbleToastHost> {
  final _entries = <_ToastEntry>[];
  var _nextId = 0;

  @override
  void initState() {
    super.initState();
    PebbleToast._host = this;
  }

  @override
  void dispose() {
    if (identical(PebbleToast._host, this)) PebbleToast._host = null;
    for (final entry in _entries) {
      entry.timer?.cancel();
    }
    super.dispose();
  }

  void add(String message, PebbleToastKind kind) {
    if (!mounted) return;
    final entry = _ToastEntry(_nextId++, message, kind);
    setState(() => _entries.add(entry));
    entry.timer = Timer(
      kind == PebbleToastKind.error
          ? const Duration(seconds: 5)
          : const Duration(seconds: 3),
      () => _dismiss(entry),
    );
  }

  void _dismiss(_ToastEntry entry) {
    if (!mounted || entry.leaving) return;
    setState(() => entry.leaving = true);
    Timer(const Duration(milliseconds: 200), () {
      if (mounted) setState(() => _entries.remove(entry));
    });
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        Positioned(
          right: 24,
          bottom: 56,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final entry in _entries)
                _ToastCard(
                  key: ValueKey('pebble-toast-${entry.id}'),
                  entry: entry,
                  onClose: () => _dismiss(entry),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ToastCard extends StatelessWidget {
  const _ToastCard({super.key, required this.entry, required this.onClose});

  final _ToastEntry entry;
  final VoidCallback onClose;

  Color get _edge => switch (entry.kind) {
    PebbleToastKind.success => PebbleColors.success,
    PebbleToastKind.error => PebbleColors.danger,
    PebbleToastKind.info => PebbleColors.accent,
  };

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: entry.leaving ? 0 : 1),
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : PebbleMotion.fadeIn,
      curve: PebbleMotion.curve,
      child: Container(
        margin: const EdgeInsets.only(top: 8),
        constraints: const BoxConstraints(minWidth: 280, maxWidth: 420),
        decoration: BoxDecoration(
          color: PebbleColors.card.resolveFrom(context),
          borderRadius: BorderRadius.circular(PebbleRadius.card),
          boxShadow: PebbleShadows.popover,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(PebbleRadius.card),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const SizedBox(width: 14),
              Icon(
                switch (entry.kind) {
                  PebbleToastKind.success => CupertinoIcons.checkmark_circle,
                  PebbleToastKind.error =>
                    CupertinoIcons.exclamationmark_circle,
                  PebbleToastKind.info => CupertinoIcons.info_circle,
                },
                size: 19,
                color: _edge,
              ),
              Flexible(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      entry.message,
                      style: TextStyle(
                        color: PebbleColors.text.resolveFrom(context),
                        fontSize: PebbleType.body,
                      ),
                    ),
                  ),
                ),
              ),
              CupertinoButton(
                padding: EdgeInsets.zero,
                minimumSize: const Size(48, 48),
                onPressed: onClose,
                child: Icon(
                  CupertinoIcons.xmark,
                  size: 14,
                  semanticLabel:
                      Localizations.localeOf(context).languageCode == 'zh'
                      ? '关闭'
                      : 'Close',
                  color: PebbleColors.textSecondary.resolveFrom(context),
                ),
              ),
            ],
          ),
        ),
      ),
      builder: (context, value, child) => Opacity(
        opacity: value,
        child: Transform.translate(
          offset: Offset(0, (1 - value) * 8),
          child: child,
        ),
      ),
    );
  }
}
