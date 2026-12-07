import 'test_lifecycle.dart';

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/push_open_intake.dart';
import 'package:pebble/rust_api.dart';

const _pushChannel = MethodChannel('pebble/test-push-navigation');
const _account = AccountSummary(
  id: 'account-1',
  email: 'reader@example.invalid',
  displayName: 'Reader',
  provider: 'imap',
);
const _emptyPage = MessagePage(messages: [], hasMore: false);
const _localMessage = MessagePreview(
  id: 'local-inbox-message',
  accountId: 'account-1',
  subject: 'Stored inbox mail',
  snippet: '',
  fromAddress: 'sender@example.invalid',
  fromName: 'Sender',
  dateSeconds: 1795680000,
  isRead: false,
  isStarred: false,
  hasAttachments: false,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(_pushChannel, null));

  Future<void> settleRoute(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<PushOpenIntake> pumpRoute(
    WidgetTester tester, {
    String? accountId,
    bool accountOnly = false,
    LoadSyncAccounts? loadSyncAccounts,
    LoadMessages? loadMessages,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Map<String, Object?>? native = accountId == null
        ? null
        : {'accountId': accountId, if (!accountOnly) 'messageId': 'message-1'};
    messenger.setMockMethodCallHandler(_pushChannel, (call) async {
      if (call.method == 'takePendingPushOpen') {
        final route = native;
        native = null;
        return route;
      }
      return null;
    });
    final intake = PushOpenIntake(channel: _pushChannel);
    addTearDown(intake.dispose);
    await tester.pumpWidget(
      PebbleApp(
        loadAccounts: () async => [_account],
        loadSyncAccounts:
            loadSyncAccounts ??
            () async => (directory: '/fixture/profile', accounts: [_account]),
        loadFolders: (_) async => [],
        loadMessages:
            loadMessages ??
            ({accountId, folderId, required offset}) async => _emptyPage,
        loadStarredMessages: ({required accountId, required offset}) async =>
            _emptyPage,
        loadBoard: ({
          required accountId,
          required column,
          required offset,
        }) async => _emptyPage,
        loadMessageDetail: ({
          required accountId,
          folderId,
          required messageId,
          privacyMode = MessagePrivacyMode.strict,
        }) async => null,
        pushOpenIntake: intake,
      ),
    );
    await settleRoute(tester);
    return intake;
  }

  Future<void> sendRoute(
    PushOpenIntake intake,
    Map<String, Object?> route,
  ) async {
    Map<String, Object?>? native = route;
    messenger.setMockMethodCallHandler(_pushChannel, (_) async {
      final pending = native;
      native = null;
      return pending;
    });
    await intake.refresh();
  }

  MailboxPage mailbox(WidgetTester tester) =>
      tester.widget<MailboxPage>(find.byType(MailboxPage));

  NavigatorState navigator(WidgetTester tester) => Navigator.of(
    tester.element(find.byType(PebbleShell, skipOffstage: false)),
    rootNavigator: true,
  );

  Future<void> coverShell(WidgetTester tester, Widget content) async {
    unawaited(
      navigator(tester).push<void>(
        CupertinoPageRoute(
          builder: (_) => CupertinoPageScaffold(child: content),
        ),
      ),
    );
    await settleRoute(tester);
  }

  testWidgets(
    'tap opens the scoped message in the authorized mailbox account',
    (tester) async {
      await pumpRoute(tester, accountId: _account.id);

      expect(find.byType(MessageDetailPage), findsOneWidget);
    },
  );

  testWidgets('tap for a mailbox absent from the profile opens no message', (
    tester,
  ) async {
    await pumpRoute(tester, accountId: 'other-account');

    expect(find.byType(MessageDetailPage), findsNothing);
  });

  testWidgets(
    'account-only tap loads stored inbox mail without opening a reader',
    (tester) async {
      final reads = <(String?, String?, int)>[];
      final intake = await pumpRoute(
        tester,
        accountId: _account.id,
        accountOnly: true,
        loadMessages: ({accountId, folderId, required offset}) async {
          reads.add((accountId, folderId, offset));
          return accountId == _account.id
              ? const MessagePage(messages: [_localMessage], hasMore: false)
              : _emptyPage;
        },
      );

      expect(mailbox(tester).selectedAccountId, _account.id);
      expect(mailbox(tester).selectedFolderId, isNull);
      expect(mailbox(tester).view, MailboxView.folders);
      expect(reads, contains((_account.id, null, 0)));
      // The inbox search row makes the header column taller than the
      // viewport, so scroll the stored mail into the visible region.
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -200));
      await tester.pumpAndSettle();
      expect(find.text('Stored inbox mail'), findsOneWidget);
      expect(find.byType(MessageDetailPage), findsNothing);
      expect(intake.pending, isNull);
    },
  );

  testWidgets(
    'warm account-only tap leaves the prior view and selects the inbox tab',
    (tester) async {
      final intake = await pumpRoute(tester);
      mailbox(tester).onSelectView(MailboxView.starred);
      await settleRoute(tester);
      final tabs = tester
          .widget<CupertinoTabScaffold>(find.byType(CupertinoTabScaffold))
          .controller!;
      tabs.index = 1;
      await settleRoute(tester);

      await sendRoute(intake, {'accountId': _account.id});
      await settleRoute(tester);

      expect(tabs.index, 0);
      expect(mailbox(tester).view, MailboxView.folders);
      expect(mailbox(tester).selectedAccountId, _account.id);
      expect(find.byType(MessageDetailPage), findsNothing);
      expect(intake.pending, isNull);
    },
  );

  testWidgets(
    'account-only tap for a removed account preserves the selected scope',
    (tester) async {
      final intake = await pumpRoute(tester);
      mailbox(tester).onSelectAccount(_account.id);
      await settleRoute(tester);
      await sendRoute(intake, {'accountId': 'removed-account'});
      await settleRoute(tester);

      expect(mailbox(tester).selectedAccountId, _account.id);
      expect(find.byType(MessageDetailPage), findsNothing);
      expect(intake.pending, isNull);
    },
  );

  testWidgets(
    'a tap waits until the active editor closes and retains its input',
    (tester) async {
      final intake = await pumpRoute(tester);
      final text = TextEditingController(text: 'Unfinished message');
      addTearDown(text.dispose);
      await coverShell(tester, CupertinoTextField(controller: text));
      await sendRoute(intake, {'accountId': _account.id});
      await settleRoute(tester);

      expect(find.byType(CupertinoTextField), findsOneWidget);
      expect(text.text, 'Unfinished message');
      expect(intake.pending, isNotNull);
      expect(find.byType(MessageDetailPage), findsNothing);

      navigator(tester).pop();
      await settleRoute(tester);
      expect(mailbox(tester).selectedAccountId, _account.id);
      expect(intake.pending, isNull);
    },
  );

  testWidgets(
    'a covering route opened during account loading defers navigation',
    (tester) async {
      final loading =
          Completer<({String directory, List<AccountSummary> accounts})>();
      var loads = 0;
      final intake = await pumpRoute(
        tester,
        loadSyncAccounts: () {
          loads++;
          return loads == 2
              ? loading.future
              : Future.value((
                  directory: '/fixture/profile',
                  accounts: [_account],
                ));
        },
      );
      await sendRoute(intake, {
        'accountId': _account.id,
        'messageId': 'message-1',
      });
      await coverShell(tester, const Text('Editor still active'));
      loading.complete((directory: '/fixture/profile', accounts: [_account]));
      await settleRoute(tester);
      expect(find.text('Editor still active'), findsOneWidget);
      expect(find.byType(MessageDetailPage), findsNothing);
      expect(intake.pending, isNotNull);

      navigator(tester).pop();
      await settleRoute(tester);
      expect(find.byType(MessageDetailPage), findsOneWidget);
      expect(intake.pending, isNull);
    },
  );

  testWidgets('a newer account-only tap replaces an in-flight message tap', (
    tester,
  ) async {
    final loading =
        Completer<({String directory, List<AccountSummary> accounts})>();
    var loads = 0;
    final intake = await pumpRoute(
      tester,
      loadSyncAccounts: () {
        loads++;
        return loads == 2
            ? loading.future
            : Future.value((
                directory: '/fixture/profile',
                accounts: [_account],
              ));
      },
    );
    await sendRoute(intake, {
      'accountId': _account.id,
      'messageId': 'obsolete-message',
    });
    await sendRoute(intake, {'accountId': _account.id});
    loading.complete((directory: '/fixture/profile', accounts: [_account]));
    await settleRoute(tester);

    expect(mailbox(tester).selectedAccountId, _account.id);
    expect(find.byType(MessageDetailPage), findsNothing);
    expect(intake.pending, isNull);
  });

  testWidgets('a changed profile cannot accept an old account-only tap', (
    tester,
  ) async {
    var loads = 0;
    final intake = await pumpRoute(
      tester,
      loadSyncAccounts: () async {
        loads++;
        return (
          directory: loads == 1 ? '/fixture/profile' : '/fixture/replacement',
          accounts: [_account],
        );
      },
    );
    await sendRoute(intake, {'accountId': _account.id});
    await settleRoute(tester);

    expect(mailbox(tester).selectedAccountId, isNull);
    expect(mailbox(tester).profileDirectory, '/fixture/profile');
    expect(intake.pending, isNull);
  });

  testWidgets(
    'clearing intake during account loading cancels the queued open',
    (tester) async {
      final loading =
          Completer<({String directory, List<AccountSummary> accounts})>();
      var loads = 0;
      final intake = await pumpRoute(
        tester,
        loadSyncAccounts: () {
          loads++;
          return loads == 2
              ? loading.future
              : Future.value((
                  directory: '/fixture/profile',
                  accounts: [_account],
                ));
        },
      );
      await sendRoute(intake, {'accountId': _account.id});
      intake.clear();
      loading.complete((directory: '/fixture/profile', accounts: [_account]));
      await settleRoute(tester);

      expect(mailbox(tester).selectedAccountId, isNull);
      expect(intake.pending, isNull);
    },
  );

  testWidgets('paused notification opens wait for foreground resume', (
    tester,
  ) async {
    final intake = await pumpRoute(tester);
    tester.binding.setTestLifecycleState(AppLifecycleState.inactive);
    await sendRoute(intake, {'accountId': _account.id});
    await settleRoute(tester);
    expect(intake.pending, isNotNull);

    tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
    await settleRoute(tester);
    expect(mailbox(tester).selectedAccountId, _account.id);
    expect(intake.pending, isNull);
  });
}
