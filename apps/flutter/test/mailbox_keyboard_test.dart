import 'test_lifecycle.dart';

import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/shortcut_bindings.dart';

import 'support/reader_fixture.dart';
import 'support/theme_preferences_fixture.dart';

typedef _Scope = ({
  String directory,
  String? accountId,
  String? folderId,
  MailboxView view,
  int revision,
});

class _Actions extends ProfileMailActions {
  @override
  bool get authorized => true;
  @override
  Future<bool> authorize({String? expectedDirectory, bool restoreOnly = false, bool autoStartSync = false}) async => !restoreOnly;
}

MessagePreview _message(
  int index, {
  String accountId = 'work',
  String? folderId,
  String? subject,
}) => MessagePreview(
  id: 'mail-$index',
  accountId: accountId,
  readerFolderId: folderId,
  subject: subject ?? 'Subject $index',
  snippet: 'Stored preview $index',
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
  final second = _message(1);
  final third = _message(2);

  Future<ValueNotifier<_Scope>> show(
    WidgetTester tester, {
    List<MessagePreview>? messages,
    LoadMessages? load,
    LoadSavedMessages? starred,
    LoadSavedMessages? snoozed,
    ValueChanged<MessagePreview>? open,
    void Function(MessagePreview, AdjacentMailboxMessage)? openInList,
    Widget? notice,
    ProfileMailActions? actions,
    double scale = 1,
    bool dark = false,
    MailboxView view = MailboxView.folders,
    ShortcutPreferences? preferences,
  }) async {
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final scope = ValueNotifier<_Scope>((
      directory: '/fixture/work',
      accountId: null,
      folderId: null,
      view: view,
      revision: 0,
    ));
    addTearDown(scope.dispose);
    final values = messages ?? [first, second, third];
    final loadMessages =
        load ??
        ({String? accountId, String? folderId, required int offset}) async =>
            MessagePage(messages: values, hasMore: false);
    final loadStarred =
        starred ??
        ({required String? accountId, required int offset}) async =>
            MessagePage(messages: values, hasMore: false);
    final loadSnoozed = snoozed ?? loadStarred;
    Future<List<FolderSummary>> folders(String accountId) async => [
      FolderSummary(id: 'archive', accountId: accountId, name: 'Archive'),
    ];
    await tester.pumpWidget(
      CupertinoApp(
        theme: CupertinoThemeData(
          brightness: dark ? Brightness.dark : Brightness.light,
        ),
        builder: (context, child) => ShortcutScope(
          preferences: preferences,
          child: MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
        ),
        home: ValueListenableBuilder<_Scope>(
          valueListenable: scope,
          builder: (_, current, _) => MailboxPage(
            profileDirectory: current.directory,
            actions: actions,
            revision: current.revision,
            accounts: const AsyncSnapshot.withData(ConnectionState.done, [
              readerAccount,
            ]),
            selectedAccountId: current.accountId,
            selectedFolderId: current.folderId,
            view: current.view,
            onSelectAccount: (id) => scope.value = (
              directory: current.directory,
              accountId: id,
              folderId: null,
              view: current.view,
              revision: current.revision,
            ),
            onSelectFolder: (id) => scope.value = (
              directory: current.directory,
              accountId: current.accountId,
              folderId: id,
              view: MailboxView.folders,
              revision: current.revision,
            ),
            onSelectView: (view) => scope.value = (
              directory: current.directory,
              accountId: current.accountId,
              folderId: null,
              view: view,
              revision: current.revision,
            ),
            onReload: () => scope.value = (
              directory: current.directory,
              accountId: current.accountId,
              folderId: current.folderId,
              view: current.view,
              revision: current.revision + 1,
            ),
            loadFolders: folders,
            loadMessages: loadMessages,
            loadStarredMessages: loadStarred,
            loadSnoozedMessages: loadSnoozed,
            onOpenMessage: open ?? (_) {},
            onOpenMessageInList: openInList,
            locale: const Locale('en'),
            mailtoNotice: notice,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    return scope;
  }

  Future<void> key(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'custom list navigation and open keys keep the original loaded row scope',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final preferences = ShortcutPreferences(
        namespace: () async => 'fixture',
        storage: MemoryThemeStorage(),
      );
      await tester.pump();
      await preferences.set(MailShortcut.next, 'N');
      await preferences.set(MailShortcut.open, 'O');
      final opened = <MessagePreview>[];
      await show(tester, preferences: preferences, open: opened.add);
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(
        tester
            .widgetList<MailboxMessageRow>(find.byType(MailboxMessageRow))
            .where((row) => row.keyboardSelected),
        isEmpty,
      );
      await key(tester, LogicalKeyboardKey.keyN);
      await key(tester, LogicalKeyboardKey.keyN);
      await key(tester, LogicalKeyboardKey.enter);
      expect(opened, isEmpty);
      await key(tester, LogicalKeyboardKey.keyO);
      expect(opened.single.id, second.id);
      await tester.pumpWidget(const SizedBox());
      preferences.dispose();
    },
  );

  MailboxMessageRow row(WidgetTester tester, int index) => tester
      .widget<MailboxMessageRow>(find.byKey(ValueKey('message-mail-$index')));
  List<MailboxMessageRow> selected(WidgetTester tester) => tester
      .widgetList<MailboxMessageRow>(find.byType(MailboxMessageRow))
      .where((row) => row.keyboardSelected)
      .toList();

  testWidgets('reader sequence is bounded and revoked by a mailbox reload', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    late AdjacentMailboxMessage adjacent;
    final scope = await show(tester, openInList: (_, next) => adjacent = next);
    await key(tester, LogicalKeyboardKey.enter);
    expect(adjacent(first, -1), isNull);
    expect(adjacent(first, 0), isNull);
    expect(adjacent(_message(99), 1), isNull);
    expect(adjacent(_message(0, accountId: 'foreign'), 1), isNull);
    final next = adjacent(first, 1)!;
    expect(next.message.id, second.id);
    expect(next.folderId, isNull);
    await tester.pump();
    expect(selected(tester).single.message.id, second.id);
    expect(adjacent(third, 1), isNull);
    final previous = scope.value;
    scope.value = (
      directory: previous.directory,
      accountId: previous.accountId,
      folderId: previous.folderId,
      view: previous.view,
      revision: previous.revision + 1,
    );
    await tester.pump();
    expect(adjacent(second, 1), isNull);
    await tester.pumpWidget(const SizedBox());
    expect(adjacent(second, -1), isNull);
  });

  for (final view in [MailboxView.starred, MailboxView.snoozed]) {
    testWidgets('$view reader sequence retains each target folder scope', (
      tester,
    ) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      late AdjacentMailboxMessage adjacent;
      final values = [
        _message(0, folderId: 'inbox'),
        _message(1, folderId: 'archive'),
        _message(2),
      ];
      await show(
        tester,
        view: view,
        messages: values,
        openInList: (_, next) => adjacent = next,
      );
      await key(tester, LogicalKeyboardKey.enter);
      expect(adjacent(values[0], 1)!.folderId, 'archive');
      expect(adjacent(values[1], -1)!.folderId, 'inbox');
      expect(adjacent(values[1], 1), isNull);
    });
  }

  testWidgets('a folder reader sequence retains the selected account folder', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    late AdjacentMailboxMessage adjacent;
    final scope = await show(tester, openInList: (_, next) => adjacent = next);
    scope.value = (
      directory: '/fixture/work',
      accountId: readerAccount.id,
      folderId: 'archive',
      view: MailboxView.folders,
      revision: 0,
    );
    await tester.pumpAndSettle();
    await key(tester, LogicalKeyboardKey.enter);
    final target = adjacent(first, 1)!;
    expect(target.message.accountId, readerAccount.id);
    expect(target.folderId, 'archive');
  });

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets(
      '$platform moves a separate current row and opens only on Enter',
      (tester) async {
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        debugDefaultTargetPlatformOverride = platform;
        final opened = <String>[];
        await show(tester, open: (message) => opened.add(message.id));
        await key(tester, LogicalKeyboardKey.keyJ);
        expect(row(tester, 0).keyboardSelected, isTrue);
        await key(tester, LogicalKeyboardKey.keyJ);
        expect(row(tester, 1).keyboardSelected, isTrue);
        await key(tester, LogicalKeyboardKey.keyK);
        await key(tester, LogicalKeyboardKey.keyK);
        expect(row(tester, 0).keyboardSelected, isTrue);
        expect(opened, isEmpty);
        await key(tester, LogicalKeyboardKey.enter);
        expect(opened, ['mail-0']);
      },
    );
  }

  testWidgets(
    'Enter without a current row opens the first loaded preview once per frame',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final opened = <String>[];
      await show(tester, open: (message) => opened.add(message.id));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(opened, ['mail-0']);
      await tester.pump();
    },
  );

  testWidgets(
    'the keyboard current row exposes selected state for assistive reading',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await show(tester);
      await key(tester, LogicalKeyboardKey.keyJ);
      final data = tester
          .getSemantics(find.byKey(const ValueKey('message-mail-0')))
          .getSemanticsData();
      expect(data.flagsCollection.isSelected == Tristate.isTrue, isTrue);
      expect(data.flagsCollection.isLiveRegion, isTrue);
    },
  );

  testWidgets('held Enter and J do not open or advance repeatedly', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <String>[];
    await show(tester, open: (message) => opened.add(message.id));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyJ);
    await tester.pumpAndSettle();
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyJ);
    await tester.pump();
    expect(row(tester, 0).keyboardSelected, isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    expect(opened, ['mail-0']);
  });

  testWidgets('moving at the last loaded row never fetches the next page', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final offsets = <int>[];
    await show(
      tester,
      load: ({accountId, folderId, required offset}) async {
        offsets.add(offset);
        return MessagePage(
          messages: offset == 0 ? [first, second] : [second, third],
          hasMore: offset == 0,
        );
      },
    );
    for (var index = 0; index < 5; index++) {
      await key(tester, LogicalKeyboardKey.keyJ);
    }
    expect(selected(tester).single.message.id, 'mail-1');
    expect(offsets, [0]);
    await tester.ensureVisible(find.text('Load more'));
    await tester.tap(find.text('Load more'));
    await tester.pumpAndSettle();
    expect(offsets, [0, 2]);
    expect(selected(tester).single.message.id, 'mail-1');
    await key(tester, LogicalKeyboardKey.keyJ);
    expect(selected(tester).single.message.id, 'mail-2');
  });

  testWidgets('late initial mail does not execute keys pressed while loading', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final pending = Completer<MessagePage>();
    final opened = <String>[];
    await show(
      tester,
      load: ({accountId, folderId, required offset}) => pending.future,
      open: (message) => opened.add(message.id),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    pending.complete(MessagePage(messages: [first], hasMore: false));
    await tester.pumpAndSettle();
    expect(selected(tester), isEmpty);
    expect(opened, isEmpty);
  });

  testWidgets(
    'empty mailbox keys cannot create a preview or fetch another page',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final opened = <MessagePreview>[];
      var reads = 0;
      await show(
        tester,
        load: ({accountId, folderId, required offset}) async {
          reads++;
          return const MessagePage(messages: [], hasMore: false);
        },
        open: opened.add,
      );
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyK);
      await key(tester, LogicalKeyboardKey.enter);
      expect(reads, 1);
      expect(opened, isEmpty);
    },
  );

  testWidgets('refresh and scope replacement clear the old current message', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <(String, String)>[];
    final scope = await show(
      tester,
      load: ({accountId, folderId, required offset}) async => MessagePage(
        messages: accountId == null
            ? [first, second]
            : [_message(20, accountId: accountId)],
        hasMore: false,
      ),
      open: (message) => opened.add((message.accountId, message.id)),
    );
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.keyJ);
    final page = tester.widget<MailboxPage>(find.byType(MailboxPage));
    page.onReload();
    await tester.pumpAndSettle();
    expect(selected(tester), isEmpty);
    scope.value = (
      directory: '/fixture/replacement',
      accountId: 'work',
      folderId: 'archive',
      view: MailboxView.folders,
      revision: 2,
    );
    await tester.pumpAndSettle();
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened, [('work', 'mail-20')]);
  });

  testWidgets('starred and snoozed rows require their real reader folder', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <MessagePreview>[];
    final scope = await show(
      tester,
      view: MailboxView.starred,
      messages: [
        first,
        _message(1, folderId: 'inbox'),
      ],
      open: opened.add,
    );
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened, isEmpty);
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.keyJ);
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened.single.readerFolderId, 'inbox');
    scope.value = (
      directory: '/fixture/work',
      accountId: null,
      folderId: null,
      view: MailboxView.snoozed,
      revision: 1,
    );
    await tester.pumpAndSettle();
    await key(tester, LogicalKeyboardKey.enter);
    expect(opened, hasLength(1));
  });

  testWidgets('input and IME own J/K/Enter without activating the mailbox', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final text = TextEditingController(text: 'Unfinished query');
    addTearDown(text.dispose);
    final opened = <MessagePreview>[];
    await show(
      tester,
      notice: CupertinoTextField(controller: text, autofocus: true),
      open: opened.add,
    );
    for (final value in [
      LogicalKeyboardKey.keyJ,
      LogicalKeyboardKey.keyK,
      LogicalKeyboardKey.enter,
    ]) {
      await key(tester, value);
    }
    text.value = const TextEditingValue(
      text: '中文',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    );
    await key(tester, LogicalKeyboardKey.keyJ);
    expect(selected(tester), isEmpty);
    expect(opened, isEmpty);
    expect(text.text, '中文');
  });

  testWidgets('modifier chords retain their normal behavior', (tester) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <MessagePreview>[];
    await show(tester, open: opened.add);
    for (final modifier in [
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.metaLeft,
      LogicalKeyboardKey.shiftLeft,
      LogicalKeyboardKey.altLeft,
    ]) {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(modifier);
    }
    await tester.pump();
    expect(selected(tester), isEmpty);
    expect(opened, isEmpty);
  });

  testWidgets(
    'Enter on a focused toolbar button keeps the native button action',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final opened = <MessagePreview>[];
      final scope = await show(tester, open: opened.add);
      await key(tester, LogicalKeyboardKey.keyJ);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final original = scope.value.revision;
      await key(tester, LogicalKeyboardKey.enter);
      expect(scope.value.revision, original + 1);
      expect(opened, isEmpty);
    },
  );

  testWidgets('native row focus updates the keyboard cursor before J/K', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await show(tester);
    for (
      var attempts = 0;
      attempts < 30 &&
          !selected(tester).any((row) => row.message.id == 'mail-1');
      attempts++
    ) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
    }
    expect(selected(tester).single.message.id, 'mail-1');
    await key(tester, LogicalKeyboardKey.keyJ);
    expect(selected(tester).single.message.id, 'mail-2');
  });

  testWidgets(
    'batch selection does not turn J/K/Enter into a reader or checkbox action',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final actions = _Actions();
      addTearDown(actions.dispose);
      final opened = <MessagePreview>[];
      await show(tester, actions: actions, open: opened.add);
      final select = find.byKey(const ValueKey('select-mail-messages'));
      await tester.ensureVisible(select);
      await tester.tap(select);
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Cancel selection'), findsOneWidget);
      Focus.of(tester.element(find.byType(CustomScrollView))).requestFocus();
      for (final value in [
        LogicalKeyboardKey.keyJ,
        LogicalKeyboardKey.keyK,
        LogicalKeyboardKey.enter,
      ]) {
        await key(tester, value);
      }
      expect(selected(tester), isEmpty);
      expect(opened, isEmpty);
      expect(
        find.byIcon(CupertinoIcons.check_mark_circled_solid),
        findsNothing,
      );
    },
  );

  testWidgets(
    'lazy long lists reveal a new current row without building the whole list',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final messages = List.generate(
        120,
        (index) => _message(
          index,
          subject:
              'Long subject $index with enough words to wrap across multiple lines',
        ),
      );
      await show(tester, messages: messages, scale: 2, dark: true);
      for (var index = 0; index < 18; index++) {
        await key(tester, LogicalKeyboardKey.keyJ);
      }
      expect(selected(tester).single.message.id, 'mail-17');
      expect(
        find.byKey(const ValueKey('message-mail-17')).hitTestable(),
        findsOneWidget,
      );
      expect(
        find.byType(MailboxMessageRow).evaluate().length,
        lessThan(messages.length),
      );
      for (var index = 0; index < 17; index++) {
        await key(tester, LogicalKeyboardKey.keyK);
      }
      expect(selected(tester).single.message.id, 'mail-0');
      expect(
        find.byKey(const ValueKey('message-mail-0')).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'reveal work is obsolete after another scope replaces its lazy row',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final scope = await show(
        tester,
        messages: List.generate(80, (index) => _message(index)),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
      scope.value = (
        directory: '/fixture/other',
        accountId: 'work',
        folderId: 'archive',
        view: MailboxView.folders,
        revision: 1,
      );
      await tester.pumpAndSettle();
      expect(selected(tester), isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('disposing the list abandons an unpainted keyboard reveal', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await show(tester, messages: List.generate(60, (index) => _message(index)));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('inactive and mobile lists do not install desktop commands', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final opened = <MessagePreview>[];
    await show(tester, open: opened.add);
    tester.binding.setTestLifecycleState(AppLifecycleState.inactive);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(opened, isEmpty);
    tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      debugDefaultTargetPlatformOverride = platform;
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.enter);
    }
    expect(opened, isEmpty);
  });

  testWidgets(
    'shell Enter uses the original unified-account reader and returns to the current row',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final calls = <(String, String?, String)>[];
      tester.view.physicalSize = const Size(1150, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final other = _message(1, accountId: 'personal');
      await tester.pumpWidget(
        PebbleApp(
          loadAccounts: () async => [
            readerAccount,
            const AccountSummary(
              id: 'personal',
              email: 'personal@example.invalid',
              displayName: 'Personal',
              provider: 'gmail',
            ),
          ],
          loadFolders: (_) async => [],
          loadMessages: ({accountId, folderId, required offset}) async =>
              MessagePage(messages: [first, other], hasMore: false),
          loadMessageDetail:
              ({
                required accountId,
                folderId,
                required messageId,
                privacyMode = MessagePrivacyMode.strict,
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
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.keyJ);
      await key(tester, LogicalKeyboardKey.enter);
      expect(calls, [('personal', null, 'mail-1')]);
      expect(find.byType(MessageDetailPage), findsOneWidget);
      await key(tester, LogicalKeyboardKey.keyK);
      expect(calls.last, ('work', null, 'mail-0'));
      expect(find.byType(MessageDetailPage), findsOneWidget);
      await key(tester, LogicalKeyboardKey.keyK);
      expect(calls.length, 2);
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(calls.last, ('personal', null, 'mail-1'));
      await key(tester, LogicalKeyboardKey.keyJ);
      expect(calls.length, 3);
      await key(tester, LogicalKeyboardKey.escape);
      expect(find.byType(MessageDetailPage), findsNothing);
      expect(selected(tester).single.message.id, 'mail-1');
    },
  );

  testWidgets('reader replacement ignores an obsolete body completion', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final oldBody = Completer<MessageDetail?>();
    final calls = <String>[];
    var pages = 0;
    await tester.pumpWidget(
      PebbleApp(
        loadAccounts: () async => [readerAccount],
        loadFolders: (_) async => [],
        loadMessages: ({accountId, folderId, required offset}) async {
          pages++;
          return MessagePage(messages: [first, second], hasMore: true);
        },
        loadMessageDetail:
            ({
              required accountId,
              folderId,
              required messageId,
              privacyMode = MessagePrivacyMode.strict,
            }) {
              calls.add(messageId);
              return messageId == first.id
                  ? oldBody.future
                  : Future.value(
                      readerDetail(
                        id: messageId,
                        accountId: accountId,
                        folderId: folderId,
                        subject: 'Current body',
                      ),
                    );
            },
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(calls, [first.id]);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.pump();
    await tester.pump();
    expect(calls, [first.id, second.id]);
    oldBody.complete(readerDetail(id: first.id, subject: 'Obsolete body'));
    await tester.pumpAndSettle();
    expect(find.text('Current body'), findsOneWidget);
    expect(find.text('Obsolete body'), findsNothing);
    expect(find.byType(MessageDetailPage), findsOneWidget);
    await key(tester, LogicalKeyboardKey.keyJ);
    expect(calls, [first.id, second.id]);
    expect(pages, 1);
    await key(tester, LogicalKeyboardKey.escape);
    expect(find.byType(MessageDetailPage), findsNothing);
    expect(selected(tester).single.message.id, second.id);
  });
}
