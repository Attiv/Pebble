import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_search_page.dart';
import 'package:pebble/rust_api.dart';

import 'support/reader_fixture.dart';

const _query = ValueKey('mail-search-query');
const _submit = ValueKey('mail-search-submit');
const _filters = ValueKey('toggle-advanced-search');

Future<void> showSearch(
  WidgetTester tester, {
  Size size = const Size(740, 600),
  double scale = 1,
  Brightness brightness = Brightness.light,
  List<AccountSummary> accounts = const [readerAccount],
  String? selectedId,
  SearchMessages? load,
}) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    CupertinoApp(
      theme: CupertinoThemeData(brightness: brightness),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: MailSearchPage(
        accounts: accounts,
        accountId: selectedId,
        source: 0,
        onSelectAccount: (_) {},
        onOpenMessage: (_) {},
        searchMessages:
            load ??
            ({required accountId, required query}) async =>
                const MessagePage(messages: [], hasMore: false),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Mac search announces idle, pending, empty and failed states', (
    tester,
  ) async {
    final waiting = Completer<MessagePage>();
    var count = 0;
    await showSearch(
      tester,
      load: ({required accountId, required query}) async {
        if (++count == 1) return waiting.future;
        throw StateError('Synthetic search unavailable');
      },
    );
    expect(find.text('Find a message'), findsOneWidget);
    await tester.enterText(find.byKey(_query), 'Field notes');
    await tester.pump();
    await tester.tap(find.byKey(_submit));
    await tester.pump();
    expect(find.text('Searching this library…'), findsOneWidget);
    waiting.complete(const MessagePage(messages: [], hasMore: false));
    await tester.pumpAndSettle();
    expect(find.text('No matching messages'), findsOneWidget);
    await tester.tap(find.byKey(_submit));
    await tester.pumpAndSettle();
    expect(find.text('Search unavailable'), findsOneWidget);
    expect(find.textContaining('rebuild the local index'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Mac search reflows with text size without losing the query', (
    tester,
  ) async {
    await showSearch(
      tester,
      size: const Size(345, 760),
      scale: 1.8,
      brightness: Brightness.dark,
    );
    await tester.enterText(find.byKey(_query), 'Atlas');
    await tester.pump();
    expect(
      tester.getTopLeft(find.byKey(_submit)).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(find.byKey(_query)).dy),
    );
    await tester.tap(find.byKey(_filters));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(CupertinoTextField, 'From'), findsOneWidget);
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(1024, 760);
    await tester.pumpAndSettle();
    expect(find.text('Atlas'), findsOneWidget);
    expect(
      tester.getTopLeft(find.byKey(_submit)).dx,
      greaterThan(tester.getTopLeft(find.byKey(_query)).dx),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Mac distinguishes a missing mailbox from an empty library', (
    tester,
  ) async {
    await showSearch(tester, accounts: []);
    expect(find.text('No mailboxes to search'), findsOneWidget);
    expect(
      tester.widget<CupertinoButton>(find.byKey(_submit)).onPressed,
      isNull,
    );
    await showSearch(tester, selectedId: 'removed');
    expect(find.text('Choose a mailbox'), findsOneWidget);
    expect(
      tester.widget<CupertinoButton>(find.byKey(_submit)).onPressed,
      isNull,
    );
  });

  testWidgets('Mac result heading and truncation agree with the search page', (
    tester,
  ) async {
    await showSearch(
      tester,
      load: ({required accountId, required query}) async =>
          const MessagePage(messages: [readerPreview], hasMore: true),
    );
    await tester.enterText(find.byKey(_query), 'Project');
    await tester.pump();
    await tester.tap(find.byKey(_submit));
    await tester.pumpAndSettle();
    expect(find.text('1+ results'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('search-message-message')),
      findsOneWidget,
    );
    expect(find.textContaining('Only top results'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
