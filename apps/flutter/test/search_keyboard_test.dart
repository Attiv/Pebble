import 'test_lifecycle.dart';

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_search_page.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';

import 'support/reader_fixture.dart';

const _personal = AccountSummary(
  id: 'personal',
  email: 'personal@example.invalid',
  displayName: 'Personal',
  provider: 'gmail',
);

MessagePreview _message(
  int index, {
  String account = 'work',
  String? folder = 'archive',
}) => MessagePreview(
  id: 'hit-$index',
  accountId: account,
  readerFolderId: folder,
  subject: 'Search result $index',
  snippet: 'Stored local search preview $index',
  fromAddress: 'sender@example.invalid',
  fromName: 'Sender $index',
  dateSeconds: 1795680000 - index,
  isRead: false,
  isStarred: false,
  hasAttachments: false,
);

void main() {
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  final first = _message(0);
  final second = _message(1, account: 'personal', folder: 'personal-inbox');
  final third = _message(2);
  final navigator = GlobalKey<NavigatorState>();

  Future<ValueNotifier<int>> show(
    WidgetTester tester, {
    List<MessagePreview>? messages,
    SearchMessages? search,
    ValueChanged<MessagePreview>? open,
    void Function(MessagePreview, AdjacentMailboxMessage)? openInList,
    double scale = 1,
    String? accountId,
  }) async {
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final source = ValueNotifier(0);
    addTearDown(source.dispose);
    final load =
        search ??
        ({required accountId, required query}) async => MessagePage(
          messages: messages ?? [first, second, third],
          hasMore: false,
        );
    await tester.pumpWidget(
      CupertinoApp(
        navigatorKey: navigator,
        theme: const CupertinoThemeData(brightness: Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: ValueListenableBuilder<int>(
          valueListenable: source,
          builder: (_, revision, _) => MailSearchPage(
            accounts: const [readerAccount, _personal],
            accountId: accountId,
            source: revision,
            searchMessages: load,
            onSelectAccount: (_) {},
            onOpenMessage: open ?? (_) {},
            onOpenMessageInList: openInList,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('mail-search-query')),
      'project',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('mail-search-submit')));
    await tester.pumpAndSettle();
    return source;
  }

  Future<void> key(WidgetTester tester, LogicalKeyboardKey value) async {
    await tester.sendKeyEvent(
      value,
      // Flutter's Windows raw-key map omits Numpad Enter.
      platform: value == LogicalKeyboardKey.numpadEnter ? 'linux' : null,
    );
    await tester.pumpAndSettle();
  }

  FocusNode resultsFocus(WidgetTester tester) => tester
      .widget<Focus>(
        find.byWidgetPredicate(
          (widget) =>
              widget is Focus &&
              widget.focusNode?.debugLabel == 'Search results',
        ),
      )
      .focusNode!;

  List<MailboxMessageRow> selected(WidgetTester tester) => tester
      .widgetList<MailboxMessageRow>(find.byType(MailboxMessageRow))
      .where((row) => row.keyboardSelected)
      .toList();

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets(
      '$platform search has an independent bounded J/K/Enter cursor',
      (tester) async {
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        debugDefaultTargetPlatformOverride = platform;
        final opened = <String>[];
        await show(tester, open: (message) => opened.add(message.id));
        expect(resultsFocus(tester).hasPrimaryFocus, isTrue);
        expect(selected(tester), isEmpty);
        await key(tester, LogicalKeyboardKey.keyK);
        expect(selected(tester).single.message.id, first.id);
        await key(tester, LogicalKeyboardKey.keyK);
        expect(selected(tester).single.message.id, first.id);
        await key(tester, LogicalKeyboardKey.keyJ);
        expect(selected(tester).single.message.id, second.id);
        expect(opened, isEmpty);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(opened, [second.id]);
        await key(tester, LogicalKeyboardKey.keyJ);
        await key(tester, LogicalKeyboardKey.keyJ);
        expect(selected(tester).single.message.id, third.id);
        await key(tester, LogicalKeyboardKey.numpadEnter);
        expect(opened, [second.id, third.id]);
      },
    );
  }

  testWidgets('reader sequence keeps result folders and revokes old sources', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    late AdjacentMailboxMessage adjacent;
    final source = await show(
      tester,
      messages: [first, second, _message(2, folder: null)],
      openInList: (_, next) => adjacent = next,
    );
    await key(tester, LogicalKeyboardKey.enter);
    final target = adjacent(first, 1)!;
    expect(target.message.accountId, 'personal');
    expect(target.folderId, 'personal-inbox');
    expect(adjacent(second, -1)!.folderId, 'archive');
    expect(adjacent(first, -1), isNull);
    expect(adjacent(first, 0), isNull);
    expect(adjacent(_message(99), 1), isNull);
    expect(adjacent(second, 1), isNull);
    source.value++;
    await tester.pumpAndSettle();
    expect(adjacent(first, 1), isNull);
    expect(selected(tester), isEmpty);
    await tester.pumpWidget(const SizedBox());
    expect(adjacent(first, 1), isNull);
  });

  testWidgets('foreign and missing-folder results cannot open a reader', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <String>[];
    await show(
      tester,
      accountId: 'work',
      messages: [
        _message(0, account: 'unknown'),
        second,
        _message(2, folder: null),
        _message(3),
      ],
      open: (message) => opened.add(message.id),
    );
    await key(tester, LogicalKeyboardKey.enter);
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.enter);
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened, isEmpty);
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened, ['hit-3']);
  });

  testWidgets('native row Tab and toolbar Enter keep the intended actions', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <String>[];
    var searches = 0;
    await show(
      tester,
      search: ({required accountId, required query}) async {
        searches++;
        return MessagePage(messages: [first, second], hasMore: false);
      },
      open: (message) => opened.add(message.id),
    );
    for (
      var attempt = 0;
      attempt < 35 &&
          !selected(tester).any((row) => row.message.id == second.id);
      attempt++
    ) {
      await key(tester, LogicalKeyboardKey.tab);
    }
    expect(selected(tester).single.message.id, second.id);
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened, [second.id]);
    final submit = find.byKey(const ValueKey('mail-search-submit'));
    await tester.ensureVisible(submit);
    await tester.pump();
    Focus.of(
      tester.element(find.descendant(of: submit, matching: find.byType(Text))),
    ).requestFocus();
    await tester.pump();
    await key(tester, LogicalKeyboardKey.enter);
    expect(searches, 2);
    expect(opened, [second.id]);
    expect(selected(tester), isEmpty);
  });

  testWidgets('empty and failed searches cannot dispatch a result key', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <String>[];
    await show(tester, messages: [], open: (message) => opened.add(message.id));
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.enter);
    await show(
      tester,
      search: ({required accountId, required query}) async =>
          throw StateError('Fixture search failure'),
      open: (message) => opened.add(message.id),
    );
    resultsFocus(tester).requestFocus();
    await tester.pump();
    await key(tester, LogicalKeyboardKey.keyK);
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened, isEmpty);
    expect(find.byType(MailboxMessageRow), findsNothing);
  });

  testWidgets(
    'loading, changed queries and stale completions cannot open mail',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final pending = Completer<MessagePage>();
      final opened = <String>[];
      final source = await show(
        tester,
        search: ({required accountId, required query}) => pending.future,
        open: (message) => opened.add(message.id),
      );
      resultsFocus(tester).requestFocus();
      await tester.pump();
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.enter);
      source.value++;
      await tester.pump();
      pending.complete(MessagePage(messages: [first], hasMore: false));
      await tester.pumpAndSettle();
      expect(find.byType(MailboxMessageRow), findsNothing);
      expect(opened, isEmpty);

      await show(tester, open: (message) => opened.add(message.id));
      await key(tester, LogicalKeyboardKey.keyJ);
      await tester.enterText(
        find.byKey(const ValueKey('mail-search-query')),
        'another query',
      );
      await tester.pumpAndSettle();
      await tester.pump();
      expect(selected(tester), isEmpty);
      expect(find.byType(MailboxMessageRow), findsNothing);
      expect(opened, isEmpty);
    },
  );

  testWidgets(
    'input, IME, modifiers and held keys retain their native behavior',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final opened = <String>[];
      await show(tester, open: (message) => opened.add(message.id));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyJ);
      await tester.pumpAndSettle();
      expect(selected(tester).single.message.id, first.id);
      for (final modifier in [
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.altLeft,
        LogicalKeyboardKey.shiftLeft,
      ]) {
        await tester.sendKeyDownEvent(modifier);
        await key(tester, LogicalKeyboardKey.keyJ);
        await key(tester, LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(modifier);
      }
      expect(selected(tester).single.message.id, first.id);
      expect(opened, isEmpty);
      await tester.tap(find.byKey(const ValueKey('mail-search-query')));
      final editor = tester.widget<EditableText>(find.byType(EditableText));
      editor.controller.value = const TextEditingValue(
        text: 'project',
        composing: TextRange(start: 0, end: 3),
      );
      await tester.pump();
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyK);
      expect(selected(tester).single.message.id, first.id);
      expect(opened, isEmpty);
    },
  );

  testWidgets('covered and inactive results cannot become delayed commands', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <String>[];
    await show(tester, open: (message) => opened.add(message.id));
    unawaited(
      navigator.currentState!.push<void>(
        CupertinoPageRoute(
          builder: (_) => const CupertinoPageScaffold(
            child: CupertinoTextField(autofocus: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened, isEmpty);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    tester.binding.setTestLifecycleState(AppLifecycleState.inactive);
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened, isEmpty);
    tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(opened, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'lazy large-text results reveal in both directions without a search',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var calls = 0;
      await show(
        tester,
        scale: 2.8,
        search: ({required accountId, required query}) async {
          calls++;
          return MessagePage(
            messages: List.generate(100, (index) => _message(index)),
            hasMore: true,
          );
        },
      );
      for (var index = 0; index < 45; index++) {
        await key(tester, LogicalKeyboardKey.keyJ);
      }
      expect(selected(tester).single.message.id, 'hit-44');
      final rect = tester.getRect(
        find.byKey(const ValueKey('search-message-hit-44')),
      );
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.top, lessThan(900));
      for (var index = 0; index < 45; index++) {
        await key(tester, LogicalKeyboardKey.keyK);
      }
      expect(selected(tester).single.message.id, first.id);
      expect(calls, 1);
    },
  );

  testWidgets('a replaced or disposed lazy reveal cannot revive old results', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final source = await show(
      tester,
      messages: List.generate(100, (index) => _message(index)),
    );
    for (var index = 0; index < 70; index++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    }
    source.value++;
    await tester.pumpAndSettle();
    expect(selected(tester), isEmpty);
    expect(find.byType(MailboxMessageRow), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets(
      '$platform keeps pointer opening without desktop list commands',
      (tester) async {
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        debugDefaultTargetPlatformOverride = platform;
        final opened = <String>[];
        await show(
          tester,
          open: (message) => opened.add(message.id),
          openInList: (_, _) => fail('Mobile must use its original callback'),
        );
        resultsFocus(tester).requestFocus();
        await tester.pump();
        await key(tester, LogicalKeyboardKey.keyJ);
        await key(tester, LogicalKeyboardKey.keyK);
        expect(selected(tester), isEmpty);
        expect(opened, isEmpty);
        final hit = find.byKey(const ValueKey('search-message-hit-0'));
        await tester.ensureVisible(hit);
        await tester.pump();
        await tester.tap(hit);
        await tester.pumpAndSettle();
        expect(opened, [first.id]);
      },
    );
  }

  testWidgets('the real shell retains search scope and one reader route', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final calls = <(String, String?, String)>[];
    var searches = 0;
    await tester.pumpWidget(
      PebbleApp(
        loadAccounts: () async => [readerAccount, _personal],
        loadFolders: (_) async => [],
        loadMessages: ({accountId, folderId, required offset}) async =>
            const MessagePage(messages: [], hasMore: false),
        searchMessages: ({required accountId, required query}) async {
          searches++;
          return MessagePage(messages: [first, second], hasMore: true);
        },
        loadMessageDetail:
            ({
              required accountId,
              folderId,
              required messageId,
              required privacyMode,
            }) async {
              calls.add((accountId, folderId, messageId));
              return readerDetail(
                id: messageId,
                accountId: accountId,
                folderId: folderId,
              );
            },
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('mail-search-query')),
      'project',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('mail-search-submit')));
    await tester.pumpAndSettle();
    await key(tester, LogicalKeyboardKey.enter);
    expect(calls, [('work', 'archive', first.id)]);
    await key(tester, LogicalKeyboardKey.keyJ);
    expect(calls.last, ('personal', 'personal-inbox', second.id));
    expect(find.byType(MessageDetailPage), findsOneWidget);
    await key(tester, LogicalKeyboardKey.keyJ);
    expect(calls.length, 2);
    await key(tester, LogicalKeyboardKey.keyK);
    expect(calls.last, ('work', 'archive', first.id));
    await key(tester, LogicalKeyboardKey.escape);
    expect(find.byType(MessageDetailPage), findsNothing);
    expect(selected(tester).single.message.id, first.id);
    expect(searches, 1);
  });
}
