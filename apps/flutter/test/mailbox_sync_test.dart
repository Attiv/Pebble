import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/main.dart';
import 'package:pebble/rust_api.dart';

import 'mailbox_test.dart'
    show archive, emptyPage, first, folders, personal, work;

class _SyncActions extends ProfileMailActions {
  bool enabled = false;
  bool deny = false;
  int opens = 0;
  final calls = <(String, String)>[];
  String? authorizedDirectory;
  Completer<void>? pending;
  ValueChanged<MailboxSyncEvent>? sendProgress;
  bool hasMail = false;

  @override
  bool get authorized => enabled;

  @override
  Future<bool> authorize({String? expectedDirectory, bool restoreOnly = false, bool autoStartSync = false}) async {
    if (restoreOnly) return enabled;
    opens++;
    authorizedDirectory = expectedDirectory;
    enabled = !deny;
    if (enabled) notifyListeners();
    return enabled;
  }

  @override
  Future<void> syncAccount({
    required String profileDirectory,
    required String accountId,
    ValueChanged<MailboxSyncEvent>? onProgress,
  }) async {
    calls.add((profileDirectory, accountId));
    sendProgress = onProgress;
    onProgress?.call(const MailboxSyncEvent(phase: MailboxSyncPhase.fetching));
    try {
      await pending?.future;
      hasMail = true;
    } finally {
      notifyListeners();
    }
  }
}

void main() {
  final sync = find.byKey(const ValueKey('sync-selected-mailbox'));
  final workRow = find.byKey(const ValueKey('account-work'));
  final personalRow = find.byKey(const ValueKey('account-personal'));

  Future<void> tap(WidgetTester tester, Finder widget) async {
    await tester.ensureVisible(widget);
    await tester.pumpAndSettle();
    expect(widget.hitTestable(), findsOneWidget);
    await tester.tap(widget);
    await tester.pumpAndSettle();
  }

  Future<void> show(
    WidgetTester tester,
    _SyncActions actions, {
    double width = 390,
    Locale? locale,
  }) async {
    tester.view.physicalSize = Size(width, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final app = PebbleApp(
      locale: locale ?? const Locale('en'),
      syncActions: actions,
      loadSyncAccounts: () async =>
          (directory: '/fixture/work', accounts: [work, personal]),
      loadFolders: folders,
      loadMessages: ({accountId, folderId, required offset}) async =>
          actions.hasMail && accountId == 'work'
          ? const MessagePage(messages: [first], hasMore: false)
          : emptyPage,
    );
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
  }

  testWidgets('selected profile and account require explicit consent', (
    tester,
  ) async {
    final actions = _SyncActions();
    addTearDown(actions.dispose);
    await show(tester, actions);
    expect(sync, findsNothing);
    await tap(tester, workRow);
    await tap(tester, sync);
    expect(actions.calls, isEmpty);
    await tap(tester, find.text('Cancel'));
    expect(actions.opens, 0);
    await tap(tester, sync);
    await tap(tester, find.text('Allow sync'));
    expect(actions.authorizedDirectory, '/fixture/work');
    expect(actions.calls, [('/fixture/work', 'work')]);
    expect(find.text('Mailbox synced.'), findsOneWidget);
    expect(find.text(first.subject), findsOneWidget);
  });

  testWidgets(
    'sync keeps the folder selected and discards an obsolete result',
    (tester) async {
      final actions = _SyncActions()..enabled = true;
      addTearDown(actions.dispose);
      await show(tester, actions, width: 1100);
      await tap(tester, workRow);
      await tap(tester, find.byKey(const ValueKey('choose-folder')));
      await tap(tester, find.byKey(ValueKey('folder-${archive.id}')));
      actions.pending = Completer<void>();
      await tap(tester, sync);
      expect(find.text('Syncing…'), findsOneWidget);
      expect(find.text('Fetching mail from the server…'), findsOneWidget);
      expect(tester.widget<CupertinoButton>(sync).onPressed, isNull);
      actions.sendProgress?.call(
        const MailboxSyncEvent(
          phase: MailboxSyncPhase.processing,
          processed: 10,
        ),
      );
      await tester.pump();
      expect(find.text('Processed 10 mail updates.'), findsOneWidget);
      actions.pending!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Folders: Archive'), findsOneWidget);
      expect(find.text('Mailbox synced.'), findsOneWidget);
      actions.pending = Completer<void>();
      await tap(tester, sync);
      await tap(tester, personalRow);
      actions.sendProgress?.call(
        const MailboxSyncEvent(
          phase: MailboxSyncPhase.processing,
          processed: 10,
        ),
      );
      await tester.pump();
      expect(find.textContaining('Processed 10'), findsNothing);
      actions.pending!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Mailbox synced.'), findsNothing);
      expect(actions.calls, [
        ('/fixture/work', 'work'),
        ('/fixture/work', 'work'),
      ]);
    },
  );

  testWidgets('denial does not dispatch and provider errors are redacted', (
    tester,
  ) async {
    final actions = _SyncActions()..deny = true;
    addTearDown(actions.dispose);
    await show(tester, actions);
    await tap(tester, workRow);
    await tap(tester, sync);
    await tap(tester, find.text('Allow sync'));
    expect(actions.calls, isEmpty);
    expect(find.textContaining('Sync did not finish.'), findsOneWidget);
    actions.enabled = true;
    actions.pending = Completer<void>();
    await tap(tester, sync);
    actions.pending!.completeError(StateError('RAW_PROVIDER_DETAILS'));
    await tester.pumpAndSettle();
    expect(find.textContaining('RAW_PROVIDER_DETAILS'), findsNothing);
    expect(find.textContaining('Sync did not finish.'), findsOneWidget);
  });

  testWidgets('a pending mailbox does not lock another account', (tester) async {
    final actions = _SyncActions()..enabled = true;
    addTearDown(actions.dispose);
    await show(tester, actions, width: 1100);
    await tap(tester, workRow);
    final workDone = actions.pending = Completer<void>();
    await tap(tester, sync);
    await tap(tester, personalRow);
    expect(tester.widget<CupertinoButton>(sync).onPressed, isNotNull);
    final personalDone = actions.pending = Completer<void>();
    await tap(tester, sync);
    workDone.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<CupertinoButton>(sync).onPressed, isNull);
    personalDone.complete();
    await tester.pumpAndSettle();
    expect(find.text('Mailbox synced.'), findsOneWidget);
    expect(actions.calls.map((call) => call.$2), ['work', 'personal']);
  });

  testWidgets('sync progress wraps in narrow Chinese dark large text', (
    tester,
  ) async {
    tester.platformDispatcher.textScaleFactorTestValue = 3.2;
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    final actions = _SyncActions()
      ..enabled = true
      ..pending = Completer<void>();
    addTearDown(actions.dispose);
    await show(tester, actions, width: 320, locale: const Locale('zh'));
    await tester.scrollUntilVisible(
      workRow,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tap(tester, workRow);
    await tester.scrollUntilVisible(
      sync,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tap(tester, sync);
    actions.sendProgress?.call(
      const MailboxSyncEvent(
        phase: MailboxSyncPhase.processing,
        processed: 10000,
      ),
    );
    await tester.pump();
    final progress = find.text('已处理 10000 条邮件更新。');
    await tester.ensureVisible(progress);
    await tester.pumpAndSettle();
    expect(progress.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    actions.pending!.complete();
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('此邮箱已同步。'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('已处理 10000 条邮件更新。'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
