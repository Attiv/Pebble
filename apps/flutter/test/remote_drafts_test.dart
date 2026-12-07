import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/compose_page.dart';
import 'package:pebble/drafts_page.dart';
import 'package:pebble/mail_actions.dart';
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
  var signatureReads = 0;
  @override
  bool get authorized => enabled;
  @override
  Future<bool> authorize({String? expectedDirectory, bool restoreOnly = false, bool autoStartSync = false}) async => enabled;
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
}
