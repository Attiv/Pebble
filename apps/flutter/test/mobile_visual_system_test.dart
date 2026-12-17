import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mobile_search_header.dart';
import 'package:pebble/pebble_empty_state.dart';
import 'package:pebble/pebble_tokens.dart';
import 'package:pebble/pebble_touch.dart';
import 'package:pebble/pebble_swipe_actions.dart';

void main() {
  testWidgets(
    'mobile status is platform-gated, not width-gated',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 610);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        const CupertinoApp(
          home: PebbleEmptyState(
            icon: CupertinoIcons.envelope,
            title: 'Empty inbox',
            subtitle: 'Mail arrives here.',
          ),
        ),
      );
      expect(
        find.byType(PebblePostmark),
        defaultTargetPlatform == TargetPlatform.macOS
            ? findsNothing
            : findsOneWidget,
      );
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets(
    'short mobile status remains actionable with large text and dark appearance',
    (tester) async {
      var pressed = false;
      await tester.pumpWidget(
        CupertinoApp(
          theme: const CupertinoThemeData(brightness: Brightness.dark),
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: Center(
              child: SizedBox(
                width: 280,
                height: 158,
                child: PebbleTouchState(
                  icon: CupertinoIcons.envelope,
                  title: 'No mail in this folder',
                  detail: 'Try checking a different mailbox.',
                  actionLabel: 'Choose mailbox',
                  onAction: () => pressed = true,
                ),
              ),
            ),
          ),
        ),
      );
      final button = find.byType(CupertinoButton);
      await tester.ensureVisible(button);
      expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
      await tester.tap(button);
      await tester.pump();
      expect(pressed, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('narrow search can stack controls without losing hit targets', (
    tester,
  ) async {
    var submits = 0;
    Widget action(String label, VoidCallback callback) =>
        CupertinoButton(onPressed: callback, child: Text(label));
    await tester.pumpWidget(
      CupertinoApp(
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Center(
            child: SizedBox(
              width: 280,
              child: PebbleMobileSearchHeader(
                field: const CupertinoSearchTextField(),
                scope: action('All mailboxes', () {}),
                submit: action('Search', () => submits++),
                filters: action('Filters', () {}),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.widgetWithText(CupertinoButton, 'Search'));
    await tester.pump();
    expect(submits, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('transparent mail row exposes actions only after a swipe', (
    tester,
  ) async {
    var archived = false;
    await tester.pumpWidget(
      CupertinoApp(
        home: Center(
          child: SizedBox(
            width: 320,
            child: PebbleSwipeActions(
              actions: [
                PebbleSwipeAction(
                  icon: CupertinoIcons.tray,
                  label: 'Archive',
                  onPressed: () => archived = true,
                ),
              ],
              child: const SizedBox(
                width: 320,
                height: 84,
                child: Text('A letter'),
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text('Archive'), findsNothing);
    await tester.drag(find.byType(PebbleSwipeActions), const Offset(-95, 0));
    await tester.pumpAndSettle();
    expect(find.text('Archive'), findsOneWidget);
    await tester.tap(find.text('Archive'));
    await tester.pumpAndSettle();
    expect(archived, isTrue);
    expect(find.text('Archive'), findsNothing);
  });

  test('initials and actions meet a 4.5 to 1 contrast threshold on both palette families', () {
    for (final paper in [
      PebbleColors.cardNL,
      PebbleColors.cardND,
      const Color(0xfff8e9e2),
      const Color(0xff322c2a),
    ]) {
      for (final hue in [
        const Color(0xff007aff),
        const Color(0xffc85f38),
        const Color(0xffeeeecc),
        const Color(0xff212121),
      ]) {
        final a = PebbleTouch.ink(hue, paper).computeLuminance(),
            b = paper.computeLuminance();
        expect(
          a > b ? (a + .05) / (b + .05) : (b + .05) / (a + .05),
          greaterThanOrEqualTo(4.5),
        );
      }
    }
  });
}
