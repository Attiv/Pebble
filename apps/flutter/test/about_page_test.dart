import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/about_page.dart';
import 'package:pebble/rust_api.dart';

void main() {
  Future<String> version() async => '0.1.10';
  Future<String> healthy() async =>
      'Pebble is healthy. 2 account(s) configured.';
  Future<ReleaseUpdate> update() async => const ReleaseUpdate(
    latestVersion: '0.1.11',
    releaseUrl: 'https://github.com/QingJ01/Pebble/releases/tag/v0.1.11',
    isNewer: true,
  );

  Widget page({
    Future<String> Function()? health,
    Future<ReleaseUpdate> Function()? updates,
    Future<bool> Function(Uri)? open,
  }) => CupertinoApp(
    home: AboutPage(
      loadVersion: version,
      checkHealth: health ?? healthy,
      checkUpdate: updates ?? update,
      openRelease: open ?? (_) async => true,
    ),
  );

  testWidgets(
    'checks are explicit and health failure is redacted and retryable',
    (tester) async {
      var healthCalls = 0;
      var updateCalls = 0;
      await tester.pumpWidget(
        page(
          health: () async {
            healthCalls++;
            if (healthCalls == 1) throw StateError('private-profile-path');
            return healthy();
          },
          updates: () async {
            updateCalls++;
            return update();
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(healthCalls, 0);
      expect(updateCalls, 0);
      await tester.tap(find.byKey(const ValueKey('check-profile-health')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Check access and retry.'), findsOneWidget);
      expect(find.textContaining('private-profile-path'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('check-profile-health')));
      await tester.pumpAndSettle();
      expect(find.textContaining('2 account(s)'), findsOneWidget);
      expect(updateCalls, 0);
    },
  );

  testWidgets('update checks suppress duplicate requests and redact failure', (
    tester,
  ) async {
    final pending = Completer<ReleaseUpdate>();
    var calls = 0;
    await tester.pumpWidget(
      page(
        updates: () {
          calls++;
          return pending.future;
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('check-app-update')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('check-app-update')));
    expect(calls, 1);
    pending.completeError(StateError('private-network-diagnostic'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Check the connection and retry.'),
      findsOneWidget,
    );
    expect(find.textContaining('private-network-diagnostic'), findsNothing);
  });

  testWidgets(
    'release opening requires confirmation and reports failed dispatch',
    (tester) async {
      var opens = 0;
      await tester.pumpWidget(
        page(
          open: (_) async {
            opens++;
            return false;
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('check-app-update')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('open-release-page')),
      );
      await tester.tap(find.byKey(const ValueKey('open-release-page')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(opens, 0);
      await tester.tap(find.byKey(const ValueKey('open-release-page')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(opens, 1);
      expect(
        find.textContaining('could not be opened externally'),
        findsOneWidget,
      );
    },
  );

  testWidgets('rejects a foreign release URL without dispatch', (tester) async {
    var opens = 0;
    await tester.pumpWidget(
      page(
        updates: () async => const ReleaseUpdate(
          latestVersion: '1.0.0',
          releaseUrl: 'https://evil.test/releases',
          isNewer: true,
        ),
        open: (_) async {
          opens++;
          return true;
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('check-app-update')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('open-release-page')));
    await tester.tap(find.byKey(const ValueKey('open-release-page')));
    await tester.pumpAndSettle();
    expect(opens, 0);
    expect(find.byType(CupertinoAlertDialog), findsNothing);
    expect(
      find.textContaining('could not be opened externally'),
      findsOneWidget,
    );
  });

  testWidgets('discarded health completion cannot update a replacement page', (
    tester,
  ) async {
    final pending = Completer<String>();
    await tester.pumpWidget(page(health: () => pending.future));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('check-profile-health')));
    await tester.pump();
    await tester.pumpWidget(page());
    pending.complete('obsolete health result');
    await tester.pumpAndSettle();
    expect(find.text('obsolete health result'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('large text remains scrollable in narrow dark layout', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      CupertinoApp(
        theme: const CupertinoThemeData(brightness: Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(3.2)),
          child: child!,
        ),
        home: AboutPage(
          loadVersion: version,
          checkHealth: healthy,
          checkUpdate: update,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('check-app-update')),
      300,
    );
    expect(tester.takeException(), isNull);
  });
}
