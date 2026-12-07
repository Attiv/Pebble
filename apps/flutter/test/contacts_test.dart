import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/contacts_page.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_contact_sheet.dart';
import 'package:pebble/rust_api.dart';

SavedContact contact(String id, {String? name, bool favorite = false}) =>
    SavedContact(
      id: id,
      displayName: name ?? id,
      notes: 'Literal <script>notes</script>',
      isFavorite: favorite,
      emails: [
        SavedContactEmail(
          address: 'alternate-$id@example.invalid',
          label: 'personal',
          isPrimary: false,
        ),
        SavedContactEmail(
          address: '$id@example.invalid',
          label: 'work',
          isPrimary: true,
        ),
      ],
    );

SavedContactPage page(List<SavedContact> contacts, {bool more = false}) =>
    SavedContactPage(contacts: contacts, hasMore: more);

Future<void> pumpContacts(
  WidgetTester tester,
  ContactsController controller, {
  bool chinese = false,
  bool dark = false,
  double textScale = 1,
}) => tester.pumpWidget(
  CupertinoApp(
    locale: Locale(chinese ? 'zh' : 'en'),
    supportedLocales: const [Locale('en'), Locale('zh')],
    localizationsDelegates: GlobalCupertinoLocalizations.delegates,
    theme: CupertinoThemeData(
      brightness: dark ? Brightness.dark : Brightness.light,
      primaryColor: const Color(0xffd4714e),
    ),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: ContactsPage(controller: controller),
  ),
);

void main() {
  testWidgets('starts lazily and does not repeat the initial read', (
    tester,
  ) async {
    var calls = 0;
    final pending = Completer<SavedContactPage>();
    final controller = ContactsController(({
      query,
      required favoriteOnly,
      required offset,
    }) {
      calls++;
      expect(query, isNull);
      expect(favoriteOnly, isFalse);
      expect(offset, 0);
      return pending.future;
    });
    addTearDown(controller.dispose);
    expect(calls, 0);
    controller.ensureLoaded();
    controller.ensureLoaded();
    expect(calls, 1);
    expect(controller.loading, isTrue);
    pending.complete(page([contact('Alice')]));
    await tester.pump();
    expect(controller.contacts.single.id, 'Alice');
    expect(controller.loading, isFalse);
  });

  testWidgets(
    'search is debounced, trimmed and clears obsolete rows immediately',
    (tester) async {
      final queries = <String?>[];
      final controller = ContactsController(({
        query,
        required favoriteOnly,
        required offset,
      }) async {
        queries.add(query);
        return page([contact(query ?? 'original')]);
      });
      addTearDown(controller.dispose);
      controller.ensureLoaded();
      await tester.pump();
      controller.search('Al');
      controller.search(' Alice ');
      expect(controller.contacts, isEmpty);
      await tester.pump(const Duration(milliseconds: 249));
      expect(queries, [null]);
      await tester.pump(const Duration(milliseconds: 1));
      expect(queries, [null, 'Alice']);
      expect(controller.contacts.single.id, 'Alice');
      controller.search('Alice');
      await tester.pump(const Duration(seconds: 1));
      expect(queries.length, 2);
    },
  );

  testWidgets(
    'superseded successful and failed reads cannot replace current results',
    (tester) async {
      final first = Completer<SavedContactPage>();
      final second = Completer<SavedContactPage>();
      var calls = 0;
      final controller = ContactsController(({
        query,
        required favoriteOnly,
        required offset,
      }) {
        return switch (calls++) {
          0 => first.future,
          1 => second.future,
          _ => Future.value(page([contact('latest')])),
        };
      });
      addTearDown(controller.dispose);
      controller.ensureLoaded();
      controller.filterFavorites(true);
      first.complete(page([contact('obsolete')]));
      await tester.pump();
      expect(controller.contacts, isEmpty);
      expect(controller.loading, isTrue);
      controller.refresh();
      await tester.pump();
      second.completeError(StateError('private'));
      await tester.pump();
      expect(controller.contacts.single.id, 'latest');
      expect(controller.hasError, isFalse);
    },
  );

  testWidgets(
    'paging serializes, preserves rows on error and deduplicates using raw offsets',
    (tester) async {
      final offsets = <int>[];
      var calls = 0;
      final controller = ContactsController(({
        query,
        required favoriteOnly,
        required offset,
      }) async {
        offsets.add(offset);
        return switch (calls++) {
          0 => page([contact('A')], more: true),
          1 => throw StateError('private path'),
          2 => page([contact('A'), contact('B')], more: true),
          _ => page([contact('C')]),
        };
      });
      addTearDown(controller.dispose);
      controller.ensureLoaded();
      await tester.pump();
      controller.loadMore();
      controller.loadMore();
      await tester.pump();
      expect(controller.hasError, isTrue);
      expect(controller.contacts.single.id, 'A');
      controller.loadMore();
      await tester.pump();
      expect(controller.contacts.map((c) => c.id), ['A', 'B']);
      controller.loadMore();
      await tester.pump();
      expect(offsets, [0, 1, 1, 3]);
      expect(controller.contacts.map((c) => c.id), ['A', 'B', 'C']);
      expect(controller.hasMore, isFalse);
      controller.loadMore();
      expect(offsets.length, 4);
    },
  );

  testWidgets(
    'replacing a loader retains query/filter and invalidates pending work',
    (tester) async {
      final pending = Completer<SavedContactPage>();
      final controller = ContactsController(
        ({query, required favoriteOnly, required offset}) => pending.future,
      );
      addTearDown(controller.dispose);
      controller.search('Alice');
      controller.filterFavorites(true);
      controller.updateLoader(({
        query,
        required favoriteOnly,
        required offset,
      }) async {
        expect(query, 'Alice');
        expect(favoriteOnly, isTrue);
        expect(offset, 0);
        return page([contact('current')]);
      });
      await tester.pump();
      pending.complete(page([contact('old')]));
      await tester.pump();
      expect(controller.contacts.single.id, 'current');
    },
  );

  testWidgets(
    'disposal discards pending results and cancels scheduled searches',
    (tester) async {
      final pending = Completer<SavedContactPage>();
      var calls = 0;
      final controller = ContactsController(({
        query,
        required favoriteOnly,
        required offset,
      }) {
        calls++;
        return pending.future;
      });
      controller.ensureLoaded();
      controller.search('never dispatched');
      controller.dispose();
      pending.completeError(StateError('private'));
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'list uses primary email and exposes literal saved details once',
    (tester) async {
      final controller = ContactsController(
        ({query, required favoriteOnly, required offset}) async =>
            page([contact('Alice', name: '<b>Alice</b>', favorite: true)]),
      );
      addTearDown(controller.dispose);
      await pumpContacts(tester, controller);
      await tester.pumpAndSettle();
      expect(find.text('<b>Alice</b>'), findsOneWidget);
      expect(find.text('Alice@example.invalid'), findsOneWidget);
      expect(find.text('alternate-Alice@example.invalid'), findsNothing);
      final button = tester.widget<CupertinoButton>(
        find.byKey(const ValueKey('contact-Alice')),
      );
      button.onPressed!();
      button.onPressed!();
      await tester.pumpAndSettle();
      expect(find.byType(MessageContactSheet), findsOneWidget);
      expect(find.text('Literal <script>notes</script>'), findsOneWidget);
      expect(find.text('alternate-Alice@example.invalid'), findsOneWidget);
      expect(find.text('Work · Primary email'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.byType(MessageContactSheet), findsNothing);
    },
  );

  testWidgets('errors are redacted and retry can recover an empty profile', (
    tester,
  ) async {
    var calls = 0;
    final controller = ContactsController(({
      query,
      required favoriteOnly,
      required offset,
    }) async {
      if (calls++ == 0) throw StateError('/private/secret/contacts.db');
      return page([]);
    });
    addTearDown(controller.dispose);
    await pumpContacts(tester, controller);
    await tester.pumpAndSettle();
    expect(find.textContaining('secret'), findsNothing);
    expect(find.text('Could not read contacts. Please retry.'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('No saved contacts in this profile'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('favorite-contacts')));
    await tester.pumpAndSettle();
    expect(find.text('No matching contacts'), findsOneWidget);
  });

  testWidgets('search, clear, favorite filter and refresh reach the loader', (
    tester,
  ) async {
    final requests = <(String?, bool, int)>[];
    final controller = ContactsController(({
      query,
      required favoriteOnly,
      required offset,
    }) async {
      requests.add((query, favoriteOnly, offset));
      return page([]);
    });
    addTearDown(controller.dispose);
    await pumpContacts(tester, controller);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(CupertinoSearchTextField), ' Alice ');
    await tester.pumpAndSettle(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('favorite-contacts')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(CupertinoSearchTextField), '');
    await tester.pumpAndSettle(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('refresh-contacts')));
    await tester.pumpAndSettle();
    expect(requests, [
      (null, false, 0),
      ('Alice', false, 0),
      ('Alice', true, 0),
      (null, true, 0),
      (null, true, 0),
    ]);
  });

  testWidgets('obsolete and disposed row callbacks cannot open saved details', (
    tester,
  ) async {
    final controller = ContactsController(
      ({query, required favoriteOnly, required offset}) async =>
          page([contact('Alice')]),
    );
    addTearDown(controller.dispose);
    await pumpContacts(tester, controller);
    await tester.pumpAndSettle();
    final oldAction = tester
        .widget<CupertinoButton>(find.byKey(const ValueKey('contact-Alice')))
        .onPressed!;
    controller.refresh();
    await tester.pumpAndSettle();
    oldAction();
    await tester.pumpAndSettle();
    expect(find.byType(MessageContactSheet), findsNothing);
    final disposedAction = tester
        .widget<CupertinoButton>(find.byKey(const ValueKey('contact-Alice')))
        .onPressed!;
    await tester.pumpWidget(const SizedBox.shrink());
    disposedAction();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('paging controls keep existing rows through failure and retry', (
    tester,
  ) async {
    var calls = 0;
    final controller = ContactsController(({
      query,
      required favoriteOnly,
      required offset,
    }) async {
      return switch (calls++) {
        0 => page([contact('Alice')], more: true),
        1 => throw StateError('private path'),
        _ => page([contact('Bob')]),
      };
    });
    addTearDown(controller.dispose);
    await pumpContacts(tester, controller);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Load more'));
    await tester.pumpAndSettle();
    expect(find.text('Alice@example.invalid'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('Alice@example.invalid'), findsOneWidget);
    expect(find.text('Bob@example.invalid'), findsOneWidget);
    expect(find.text('Load more'), findsNothing);
  });

  testWidgets('refresh invalidates an open detail sheet', (tester) async {
    final controller = ContactsController(
      ({query, required favoriteOnly, required offset}) async =>
          page([contact('Alice')]),
    );
    addTearDown(controller.dispose);
    await pumpContacts(tester, controller);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('contact-Alice')));
    await tester.pumpAndSettle();
    controller.refresh();
    await tester.pumpAndSettle();
    expect(
      find.text('The contact list has changed. Close and select again.'),
      findsOneWidget,
    );
    expect(find.text('Literal <script>notes</script>'), findsNothing);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
  });

  testWidgets('narrow Chinese dark layout wraps at maximum text size', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = ContactsController(
      ({query, required favoriteOnly, required offset}) async => page([
        contact(
          'long-email-address-for-narrow-layout',
          name: '很长的联系人名称与团队介绍' * 5,
          favorite: true,
        ),
      ]),
    );
    addTearDown(controller.dispose);
    await pumpContacts(
      tester,
      controller,
      chinese: true,
      dark: true,
      textScale: 3.2,
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(
      find.byKey(
        const ValueKey('contact-long-email-address-for-narrow-layout'),
      ),
    );
    await tester.tap(
      find.byKey(
        const ValueKey('contact-long-email-address-for-narrow-layout'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('已保存联系人'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
  });

  testWidgets('wide list remains bounded and unnamed contacts use an address', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = ContactsController(
      ({query, required favoriteOnly, required offset}) async =>
          page([contact('unnamed', name: '')]),
    );
    addTearDown(controller.dispose);
    await pumpContacts(tester, controller);
    await tester.pumpAndSettle();
    expect(find.text('unnamed@example.invalid'), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const ValueKey('contact-unnamed'))).width,
      800,
    );
    expect(
      tester.getSize(find.byKey(const ValueKey('contact-unnamed'))).height,
      greaterThanOrEqualTo(44),
    );
  });

  testWidgets('email and search hint retain readable light and dark contrast', (
    tester,
  ) async {
    final controller = ContactsController(
      ({query, required favoriteOnly, required offset}) async =>
          page([contact('Alice')]),
    );
    addTearDown(controller.dispose);
    double contrast(Color foreground, Color background) {
      final ink = Color.alphaBlend(foreground, background).computeLuminance();
      final paper = background.computeLuminance();
      return ink > paper
          ? (ink + 0.05) / (paper + 0.05)
          : (paper + 0.05) / (ink + 0.05);
    }

    for (final dark in [false, true]) {
      await pumpContacts(tester, controller, dark: dark);
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(ContactsPage));
      final paper = CupertinoColors.systemBackground.resolveFrom(context);
      final searchPaper = Color.alphaBlend(
        CupertinoColors.tertiarySystemFill.resolveFrom(context),
        paper,
      );
      final email = tester.widget<Text>(find.text('Alice@example.invalid'));
      final search = tester.widget<CupertinoSearchTextField>(
        find.byType(CupertinoSearchTextField),
      );
      expect(contrast(email.style!.color!, paper), greaterThanOrEqualTo(4.5));
      expect(
        contrast(search.placeholderStyle!.color!, searchPaper),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        tester.getSize(find.byType(CupertinoSwitch)).height,
        greaterThanOrEqualTo(44),
      );
    }
  });

  testWidgets(
    'shell retains query, filter and pages across tabs and width changes',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var calls = 0;
      await tester.pumpWidget(
        PebbleApp(
          locale: const Locale('en'),
          loadAccounts: () async => [],
          loadContacts:
              ({query, required favoriteOnly, required offset}) async {
                calls++;
                return page([contact('Alice')]);
              },
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, 0);
      await tester.tap(find.text('Contacts').last);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(CupertinoSearchTextField), 'Alice');
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const ValueKey('favorite-contacts')));
      await tester.pumpAndSettle();
      expect(calls, 3);
      await tester.tap(find.text('Board').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Contacts').last);
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(1200, 800);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Contacts').last);
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(calls, 3);
      expect(
        tester
            .widget<CupertinoSearchTextField>(
              find.byType(CupertinoSearchTextField),
            )
            .controller!
            .text,
        'Alice',
      );
      expect(
        tester.widget<CupertinoSwitch>(find.byType(CupertinoSwitch)).value,
        isTrue,
      );
      expect(find.text('Alice@example.invalid'), findsOneWidget);
    },
  );

  testWidgets(
    'an open root sheet is safely invalidated when the app loader changes',
    (tester) async {
      Future<List<AccountSummary>> accounts() async => [];
      await tester.pumpWidget(
        PebbleApp(
          loadAccounts: accounts,
          loadContacts: ({
            query,
            required favoriteOnly,
            required offset,
          }) async => page([contact('Alice')]),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Contacts').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('contact-Alice')));
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        PebbleApp(
          loadAccounts: accounts,
          loadContacts: ({
            query,
            required favoriteOnly,
            required offset,
          }) async => page([contact('Bob')]),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        find.text('The contact list has changed. Close and select again.'),
        findsOneWidget,
      );
      expect(find.text('Literal <script>notes</script>'), findsNothing);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('replacing a page controller safely invalidates its root sheet', (
    tester,
  ) async {
    final first = ContactsController(
      ({query, required favoriteOnly, required offset}) async =>
          page([contact('Alice')]),
    );
    final second = ContactsController(
      ({query, required favoriteOnly, required offset}) async =>
          page([contact('Bob')]),
    );
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    await pumpContacts(tester, first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('contact-Alice')));
    await tester.pumpAndSettle();
    await pumpContacts(tester, second);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.text('The contact list has changed. Close and select again.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
  });

  testWidgets('resizing the shell safely invalidates an open root sheet', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PebbleApp(
        loadAccounts: () async => [],
        loadContacts: ({query, required favoriteOnly, required offset}) async =>
            page([contact('Alice')]),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Contacts').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('contact-Alice')));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.text('The contact list has changed. Close and select again.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.text('Alice@example.invalid'), findsOneWidget);
  });
}
