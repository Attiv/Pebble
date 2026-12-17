import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/compose_page.dart';
import 'package:pebble/drafts_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/remote_drafts_page.dart';
import 'package:pebble/rust_api.dart';

const _account = AccountSummary(
  id: 'work',
  email: 'work@example.invalid',
  displayName: 'Work',
  provider: 'gmail',
);
const _summary = RemoteComposeSummary(
  id: 'remote-id',
  subject: 'Server subject',
  to: ['recipient@example.invalid'],
);
const _copy = ComposeDraft(
  draftId: 'new-local-copy',
  to: ['recipient@example.invalid'],
  cc: [],
  bcc: ['private@example.invalid'],
  subject: 'Recovered subject',
  bodyText: 'Recovered body',
  attachments: [],
);

class _Actions extends ProfileMailActions {
  bool enabled = true;
  bool failPage = false;
  bool failCopy = false;
  Future<RemoteComposePage>? pendingPage;
  Future<ComposeDraft>? pendingCopy;
  final pages = <String?, RemoteComposePage>{
    null: const RemoteComposePage(drafts: [_summary]),
  };
  final lists = <(String, String, String?)>[];
  final copies = <(String, String, String)>[];
  final local = <ComposeDraft>[];
  final sent = <(String, ComposeRequest)>[];
  @override
  Future<DeliveryStatus> sendCompose({
    required String directory,
    required String accountId,
    required ComposeRequest request,
    required bool Function() isCurrent,
  }) async {
    sent.add((accountId, request));
    return DeliveryStatus.sent;
  }

  var signatureReads = 0;
  @override
  bool get authorized => enabled;
  @override
  Future<bool> authorize({
    String? expectedDirectory,
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) async => enabled;
  void revoke() {
    enabled = false;
    notifyListeners();
  }

  @override
  Future<RemoteComposePage> listRemoteCompose({
    required String directory,
    required String accountId,
    String? cursor,
    required bool Function() isCurrent,
  }) async {
    lists.add((directory, accountId, cursor));
    if (failPage) throw StateError('/private/TOKEN');
    final pending = pendingPage;
    pendingPage = null;
    return pending == null ? pages[cursor]! : await pending;
  }

  @override
  Future<ComposeDraft> recoverRemoteCompose({
    required String directory,
    required String accountId,
    required String remoteId,
    required bool Function() isCurrent,
  }) async {
    copies.add((directory, accountId, remoteId));
    if (failCopy) throw StateError('/private/TOKEN');
    final result = pendingCopy == null ? _copy : await pendingCopy!;
    local.add(result);
    return result;
  }

  @override
  Future<List<ComposeDraft>> listCompose({
    required String directory,
    required String accountId,
    required bool Function() isCurrent,
  }) async => [...local];

  @override
  Future<SavedEmailSignature> getEmailSignature({
    required String directory,
    required String accountId,
    required bool Function() isCurrent,
  }) async {
    signatureReads++;
    return const SavedEmailSignature(bodyText: 'Do not append');
  }
}

void main() {
  Future<void> show(
    WidgetTester tester,
    _Actions actions, {
    bool settle = true,
    ValueNotifier<String>? scope,
    List<ComposeDraft>? recovered,
    AccountSummary account = _account,
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        home: Builder(
          builder: (context) => CupertinoPageScaffold(
            child: CupertinoButton(
              child: const Text('Open server drafts'),
              onPressed: () async {
                final result = await Navigator.of(context).push<ComposeDraft>(
                  CupertinoPageRoute(
                    builder: (_) {
                      if (scope == null) {
                        return RemoteDraftsPage(
                          directory: '/fixture/work',
                          account: account,
                          actions: actions,
                        );
                      }
                      return ValueListenableBuilder<String>(
                        valueListenable: scope,
                        builder: (_, directory, _) => RemoteDraftsPage(
                          directory: directory,
                          account: account,
                          actions: actions,
                        ),
                      );
                    },
                  ),
                );
                if (result != null) recovered?.add(result);
              },
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open server drafts'));
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }
  }

  Future<void> choose(WidgetTester tester) async {
    await tester.tap(find.text('Server subject'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'IMAP previews and recovery use the existing confirmed copy flow',
    (tester) async {
      const account = AccountSummary(
        id: 'work',
        email: 'work@example.invalid',
        displayName: 'IMAP',
        provider: 'imap',
      );
      final actions = _Actions();
      final recovered = <ComposeDraft>[];
      await show(tester, actions, account: account, recovered: recovered);
      expect(
        find.textContaining('IMAP requires a synced Drafts folder'),
        findsOneWidget,
      );
      expect(actions.copies, isEmpty);
      await choose(tester);
      expect(
        find.textContaining(
          'The server original and existing local drafts are kept.',
        ),
        findsOneWidget,
      );
      await tester.tap(
        find.widgetWithText(CupertinoDialogAction, 'Recover copy'),
      );
      await tester.pumpAndSettle();
      expect(actions.copies, [('/fixture/work', 'work', 'remote-id')]);
      expect(recovered, [_copy]);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets('only supported providers show the server draft entry', (
    tester,
  ) async {
    for (final provider in ['imap', 'pop3']) {
      final actions = _Actions();
      await tester.pumpWidget(
        CupertinoApp(
          home: DraftsPage(
            directory: '/fixture/work',
            account: AccountSummary(
              id: 'work',
              email: 'work@example.invalid',
              displayName: 'Work',
              provider: provider,
            ),
            actions: actions,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('browse-server-drafts')),
        provider == 'imap' ? findsOneWidget : findsNothing,
      );
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    }
  });

  testWidgets(
    'pages forward only on request and filters cross-page duplicate summaries',
    (tester) async {
      final actions = _Actions();
      actions.pages[null] = const RemoteComposePage(
        drafts: [_summary],
        nextPage: 'opaque-next',
      );
      actions.pages['opaque-next'] = const RemoteComposePage(
        drafts: [
          _summary,
          RemoteComposeSummary(id: 'second', subject: 'Second draft', to: []),
        ],
      );
      await show(tester, actions);
      expect(actions.lists, [('/fixture/work', 'work', null)]);
      await tester.tap(find.text('Load more'));
      await tester.pumpAndSettle();
      expect(actions.lists.last, ('/fixture/work', 'work', 'opaque-next'));
      expect(find.text('Server subject'), findsOneWidget);
      expect(find.text('Second draft'), findsOneWidget);
      expect(find.text('Load more'), findsNothing);
      expect(actions.copies, isEmpty);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'empty pages with a continuation are not advertised as an empty mailbox',
    (tester) async {
      final actions = _Actions();
      actions.pages[null] = const RemoteComposePage(
        drafts: [],
        nextPage: 'next',
      );
      actions.pages['next'] = const RemoteComposePage(drafts: []);
      await show(tester, actions);
      expect(find.text('No server drafts.'), findsNothing);
      await tester.tap(find.text('Load more'));
      await tester.pumpAndSettle();
      expect(find.text('No server drafts.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'cyclic cursors fail without replacing already loaded summaries',
    (tester) async {
      final actions = _Actions();
      actions.pages[null] = const RemoteComposePage(
        drafts: [_summary],
        nextPage: 'cycle',
      );
      actions.pages['cycle'] = const RemoteComposePage(
        drafts: [],
        nextPage: 'cycle',
      );
      await show(tester, actions);
      await tester.tap(find.text('Load more'));
      await tester.pumpAndSettle();
      expect(find.text('Server subject'), findsOneWidget);
      expect(
        find.textContaining('The draft action did not finish'),
        findsOneWidget,
      );
      expect(actions.lists, hasLength(2));
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets('failures use fixed feedback and reload is explicit', (
    tester,
  ) async {
    final actions = _Actions()..failPage = true;
    await show(tester, actions);
    expect(find.textContaining('/private/TOKEN'), findsNothing);
    expect(
      find.textContaining('The draft action did not finish'),
      findsOneWidget,
    );
    actions.failPage = false;
    await tester.tap(find.text('Reload list'));
    await tester.pumpAndSettle();
    expect(find.text('Server subject'), findsOneWidget);
    expect(actions.lists, hasLength(2));
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets(
    'cancelled recovery makes no copy; confirmation returns one scoped local copy',
    (tester) async {
      final actions = _Actions();
      final copies = <ComposeDraft>[];
      await show(tester, actions, recovered: copies);
      await choose(tester);
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Cancel'));
      await tester.pumpAndSettle();
      expect(actions.copies, isEmpty);
      await choose(tester);
      await tester.tap(
        find.widgetWithText(CupertinoDialogAction, 'Recover copy'),
      );
      await tester.pumpAndSettle();
      expect(actions.copies, [('/fixture/work', 'work', 'remote-id')]);
      expect(copies.single.draftId, 'new-local-copy');
      expect(copies.single.bcc, ['private@example.invalid']);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'failed recovery retains the list and never retries copying automatically',
    (tester) async {
      final actions = _Actions()..failCopy = true;
      await show(tester, actions);
      await choose(tester);
      await tester.tap(
        find.widgetWithText(CupertinoDialogAction, 'Recover copy'),
      );
      await tester.pumpAndSettle();
      expect(find.text('Server subject'), findsOneWidget);
      expect(
        find.textContaining('The draft action did not finish'),
        findsOneWidget,
      );
      expect(find.textContaining('/private/TOKEN'), findsNothing);
      expect(actions.local, isEmpty);
      await tester.pump(const Duration(seconds: 20));
      expect(actions.copies, hasLength(1));
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  for (final change in ['revoke', 'replace', 'close']) {
    testWidgets('$change drops stale list results', (tester) async {
      final pending = Completer<RemoteComposePage>();
      final actions = _Actions()..pendingPage = pending.future;
      final scope = ValueNotifier('/fixture/work');
      await show(tester, actions, scope: scope, settle: false);
      if (change == 'revoke') actions.revoke();
      if (change == 'replace') scope.value = '/fixture/other';
      if (change == 'close') {
        Navigator.of(tester.element(find.byType(RemoteDraftsPage))).pop();
        await tester.pump(const Duration(milliseconds: 400));
      }
      await tester.pump();
      pending.complete(const RemoteComposePage(drafts: [_summary]));
      await tester.pumpAndSettle();
      expect(find.text('Server subject'), findsNothing);
      expect(actions.lists.single.$1, '/fixture/work');
      expect(actions.copies, isEmpty);
      await tester.pumpWidget(const SizedBox());
      scope.dispose();
      actions.dispose();
    });
  }

  testWidgets(
    'closing after accepted recovery never pops the parent a second time',
    (tester) async {
      final pending = Completer<ComposeDraft>();
      final actions = _Actions()..pendingCopy = pending.future;
      final copies = <ComposeDraft>[];
      await show(tester, actions, recovered: copies);
      await choose(tester);
      await tester.tap(
        find.widgetWithText(CupertinoDialogAction, 'Recover copy'),
      );
      await tester.pump(const Duration(milliseconds: 400));
      Navigator.of(tester.element(find.byType(RemoteDraftsPage))).pop();
      await tester.pump(const Duration(milliseconds: 400));
      pending.complete(_copy);
      await tester.pumpAndSettle();
      expect(find.text('Open server drafts'), findsOneWidget);
      expect(copies, isEmpty);
      expect(actions.local, hasLength(1));
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'the local drafts entry opens a recovered copy without adding another signature',
    (tester) async {
      final actions = _Actions();
      await tester.pumpWidget(
        CupertinoApp(
          home: DraftsPage(
            directory: '/fixture/work',
            account: _account,
            actions: actions,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('browse-server-drafts')));
      await tester.pumpAndSettle();
      await choose(tester);
      await tester.tap(
        find.widgetWithText(CupertinoDialogAction, 'Recover copy'),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ComposePage), findsOneWidget);
      final field = tester.widget<CupertinoTextField>(
        find.byKey(const ValueKey('compose-body')),
      );
      expect(field.controller!.text, 'Recovered body');
      expect(actions.signatureReads, 0);
      await tester.tap(find.widgetWithText(CupertinoButton, 'Close'));
      await tester.pumpAndSettle();
      expect(find.byType(DraftsPage), findsOneWidget);
      expect(find.text('Recovered subject'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  Future<void> folder(
    WidgetTester tester,
    _Actions actions, {
    String role = 'drafts',
    String id = 'new-local-copy',
    required VoidCallback onRead,
  }) async {
    const empty = MessagePage(messages: [], hasMore: false);
    final message = MessagePreview(
      id: id,
      accountId: 'work',
      subject: 'Recovered subject',
      snippet: 'Preview only',
      fromAddress: _account.email,
      fromName: 'Work',
      dateSeconds: 1700000000,
      isRead: true,
      isStarred: false,
      hasAttachments: false,
    );
    await tester.pumpWidget(
      CupertinoApp(
        home: MailboxPage(
          accounts: const AsyncSnapshot.withData(ConnectionState.done, [
            _account,
          ]),
          actions: actions,
          profileDirectory: '/fixture/work',
          selectedAccountId: 'work',
          selectedFolderId: 'f',
          view: MailboxView.folders,
          onSelectAccount: (_) {},
          onSelectFolder: (_) {},
          onSelectView: (_) {},
          onReload: () {},
          loadFolders: (_) async => [
            FolderSummary(
              id: 'f',
              accountId: 'work',
              name: 'Drafts',
              role: role,
            ),
          ],
          loadMessages: ({accountId, folderId, required offset}) async =>
              MessagePage(messages: [message], hasMore: false),
          loadStarredMessages: ({required accountId, required offset}) async =>
              empty,
          loadSnoozedMessages: ({required accountId, required offset}) async =>
              empty,
          onOpenMessage: (_) => onRead(),
          locale: const Locale('en'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final row = find.byKey(ValueKey('message-$id'));
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'folder resumes the exact draft and sends once to the edited address',
    (tester) async {
      final actions = _Actions()..local.add(_copy);
      await folder(tester, actions, onRead: () => fail('should not read'));
      expect(find.byType(ComposePage), findsOneWidget);
      expect(actions.copies, isEmpty);
      await tester.tap(find.byKey(const ValueKey('compose-to-chip-0')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('compose-to')),
        'next@example.invalid',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('compose-send')));
      await tester.pumpAndSettle();
      expect(actions.sent, isEmpty);
      expect(find.textContaining('To: next@example.invalid'), findsOneWidget);
      expect(
        find.textContaining('Bcc: private@example.invalid'),
        findsOneWidget,
      );
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Send'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(actions.sent, hasLength(1));
      final (account, request) = actions.sent.single;
      expect(account, _account.id);
      expect(request.draftId, _copy.draftId);
      expect(request.bodyText, _copy.bodyText);
      expect(request.to, ['next@example.invalid']);
      expect(request.bcc, _copy.bcc);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'same subject is never a draft ID; preview does not recover or send',
    (tester) async {
      var reads = 0;
      final actions = _Actions()..local.add(_copy);
      await folder(tester, actions, id: 'not-local', onRead: () => reads++);
      await tester.tap(find.text('Preview message'));
      await tester.pumpAndSettle();
      expect(reads, 1);
      expect(actions.copies, isEmpty);
      expect(actions.sent, isEmpty);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets(
    'a folder named Drafts without the drafts role remains a reader',
    (tester) async {
      var reads = 0;
      final actions = _Actions()..local.add(_copy);
      await folder(tester, actions, role: 'inbox', onRead: () => reads++);
      expect(reads, 1);
      expect(find.byType(ComposePage), findsNothing);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets('empty recipient draft focuses To, more menu can cancel safely', (
    tester,
  ) async {
    final actions = _Actions()
      ..local.add(
        const ComposeDraft(
          draftId: 'empty',
          subject: 'Note',
          bodyText: 'A draft',
          to: [],
          cc: [],
          bcc: [],
          attachments: [],
        ),
      );
    await tester.pumpWidget(
      CupertinoApp(
        home: DraftsPage(
          directory: '/fixture/work',
          account: _account,
          actions: actions,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(CupertinoIcons.ellipsis));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(ComposePage), findsNothing);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<CupertinoTextField>(find.byKey(const ValueKey('compose-to')))
          .focusNode!
          .hasFocus,
      isTrue,
    );
    expect(actions.sent, isEmpty);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });

  testWidgets(
    'server-only folder message requires a picker and one explicit recovery',
    (tester) async {
      final actions = _Actions();
      await folder(
        tester,
        actions,
        id: 'provider-message-id',
        onRead: () => fail('unexpected preview'),
      );
      await tester.tap(find.text('Find server draft'));
      await tester.pumpAndSettle();
      expect(actions.copies, isEmpty);
      await choose(tester);
      expect(actions.copies, isEmpty);
      await tester.tap(
        find.widgetWithText(CupertinoDialogAction, 'Recover copy'),
      );
      await tester.pumpAndSettle();
      expect(actions.copies.single, (
        '/fixture/work',
        _account.id,
        _summary.id,
      ));
      expect(
        tester.widget<ComposePage>(find.byType(ComposePage)).initial.draftId,
        _copy.draftId,
      );
      expect(actions.sent, isEmpty);
      await tester.pumpWidget(const SizedBox());
      actions.dispose();
    },
  );

  testWidgets('large-text draft list fits a narrow dark window', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 740);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final actions = _Actions()..local.add(_copy);
    await tester.pumpWidget(
      CupertinoApp(
        theme: const CupertinoThemeData(brightness: Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: DraftsPage(
          directory: '/fixture/work',
          account: _account,
          actions: actions,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('Continue'));
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.byType(ComposePage), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    actions.dispose();
  });
}
