import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_tokens.dart';

/// Search stays first. The mailbox and advanced controls wrap naturally when
/// content, translations, or accessibility sizes outgrow a single line.
class PebbleMobileSearchHeader extends StatelessWidget {
  const PebbleMobileSearchHeader({
    super.key,
    required this.field,
    required this.scope,
    required this.submit,
    required this.filters,
  });
  final Widget field, scope, submit, filters;
  @override
  Widget build(BuildContext context) {
    final hair = PebbleColors.border.resolveFrom(context);
    final scaled = MediaQuery.textScalerOf(context).scale(16) / 16;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: PebbleColors.main.resolveFrom(context),
        border: Border(bottom: BorderSide(color: hair, width: .6)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(2, 6, 2, 2),
        child: LayoutBuilder(
          builder: (context, box) {
            final stack = box.maxWidth < 225 * scaled;
            final send = DecoratedBox(
              decoration: BoxDecoration(
                color: PebbleColors.sidebarActive.resolveFrom(context),
                borderRadius: BorderRadius.circular(PebbleRadius.control),
              ),
              child: submit,
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (stack) ...[
                  field,
                  const SizedBox(height: 8),
                  send,
                ] else
                  Row(
                    children: [
                      Expanded(child: field),
                      const SizedBox(width: 8),
                      send,
                    ],
                  ),
                const SizedBox(height: 8),

                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [scope, filters],
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
