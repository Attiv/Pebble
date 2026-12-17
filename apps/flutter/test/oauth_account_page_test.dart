import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/src/core/mobile_google_oauth.dart';
import 'package:pebble/oauth_account_page.dart';
import 'package:pebble/rust_api.dart';

class OAuthPageActions extends ProfileMailActions {
  bool enabled = true;
  bool fail = false;
  SignInIssue? issue;
  String? targeted;
  int calls = 0;
  int cancellations = 0;
  Completer<AccountSummary>? pending;
  @override
  bool get authorized => enabled;
  @override
  Future<bool> authorize({String? expectedDirectory, bool restoreOnly = false, bool autoStartSync = false}) async => enabled;
  @override
  Future<AccountSummary> signInOAuth({
    String? reconnectAccountId,
    required String directory,
    required OAuthProvider provider,
    required String displayName,
    required String accountLabel,
    required AccountProxyPolicy proxyPolicy,
    String? proxyHost,
    int? proxyPort,
    required bool Function() isCurrent,
  }) async {
    expect(isCurrent(), isTrue);
    calls++;
    targeted=reconnectAccountId;
    if(issue!=null) throw issue!;
    if (fail) throw StateError('PRIVATE-OAUTH-CALLBACK-CODE');
    return pending == null ? result : await pending!.future;
  }

  @override
  Future<void> cancelOAuthSignIn() async {
    cancellations++;
  }

  static const result = AccountSummary(
    id: 'one',
    email: 'one@example.invalid',
    displayName: 'One',
    provider: 'gmail',
  );
}

void main() {
  late OAuthPageActions actions;
  late ValueNotifier<bool> current;
  setUp(() {
    actions = OAuthPageActions();
    current = ValueNotifier(true);
  });
  tearDown(() {
    actions.dispose();
    current.dispose();
  });

  Future<void> show(WidgetTester tester) async {
    await tester.pumpWidget(
      CupertinoApp(
        home: Builder(
          builder: (context) => CupertinoPageScaffold(
            child: CupertinoButton(
              child: const Text('Open'),
              onPressed: () => Navigator.of(context).push<bool>(
                CupertinoPageRoute(
                  builder: (_) => OAuthAccountPage(
                    profileDirectory: '/fixture',
                    current: current,
                    isCurrent: () => true,
                    actions: actions,
                    provider: OAuthProvider.gmail,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String key) async {
    // 表单字段现在带可见标签，页面更高；按钮可能在视口外但仍在树里。
    final finder = find.byKey(ValueKey(key), skipOffstage: false);
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await tester.pump();
  }

  testWidgets('restored row opens targeted Google reauthorization; identity/config/cancel/network failures preserve row', (tester) async {
    final account = OAuthPageActions.result;
    await tester.pumpWidget(CupertinoApp(home:AccountNamesPage(actions:actions,loadDirectory:()async=>'/fixture',loadAccounts:()async=>[account])));
    await tester.pumpAndSettle();
    await tap(tester,'account-names-one');await tester.pumpAndSettle();
    await tap(tester,'reconnect-original-google');await tester.pumpAndSettle();
    expect(find.textContaining('Choose the original mailbox:'),findsOneWidget);
    for(final (issue,copy) in [(SignInIssue.identity,'not the selected mailbox'),(SignInIssue.configuration,'not configured'),(SignInIssue.cancelled,'Sign-in cancelled'),(SignInIssue.network,'Could not reach'),(SignInIssue.denied,'did not grant')]) {
      actions.issue=issue;
      await tap(tester,'start-oauth-sign-in');await tester.pumpAndSettle();
      expect(actions.targeted,account.id); expect(find.textContaining(copy),findsOneWidget);
    }
    actions.issue=null;
    await tap(tester,'start-oauth-sign-in');await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('account-names-one')),findsOneWidget);
  });

  testWidgets('custom proxy is validated before authorization', (tester) async {
    await show(tester);
    await tester.tap(find.text('Network proxy for this account')); await tester.pumpAndSettle();
    await tap(tester, 'oauth-proxy-custom');
    await tap(tester, 'start-oauth-sign-in');
    expect(actions.calls, 0);
    expect(find.text('Enter a proxy host and port 1–65535.'), findsOneWidget);
  });

  testWidgets(
    'failed authorization preserves inputs and redacts callback details',
    (tester) async {
      actions.fail = true;
      await show(tester);
      await tester.enterText(
        find.byKey(const ValueKey('oauth-account-label')),
        'Work',
      );
      await tester.pump();
      await tap(tester, 'start-oauth-sign-in');
      await tester.pump();
      expect(actions.calls, 1);
      expect(find.text('Work'), findsOneWidget);
      expect(find.textContaining('PRIVATE-OAUTH'), findsNothing);
      expect(find.textContaining('Sign-in did not finish.'), findsOneWidget);
    },
  );

  testWidgets(
    'revocation invalidates pending authorization without navigating or accepting late success',
    (tester) async {
      actions.pending = Completer<AccountSummary>();
      await show(tester);
      await tap(tester, 'start-oauth-sign-in');
      actions.enabled = false;
      actions.notifyListeners();
      await tester.pump();
      expect(actions.cancellations, greaterThan(0));
      actions.pending!.complete(OAuthPageActions.result);
      await tester.pump();
      expect(
        find.text(
          'The editing session or profile changed. Close and reopen this page.',
        ),
        findsOneWidget,
      );
      expect(find.byType(OAuthAccountPage), findsOneWidget);
    },
  );

  testWidgets(
    'save completion during discard confirmation never pops the wrong route',
    (tester) async {
      actions.pending = Completer<AccountSummary>();
      await show(tester);
      await tap(tester, 'start-oauth-sign-in');
      await tester.scrollUntilVisible(
        find.text('Cancel'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('Cancel adding this account?'), findsOneWidget);
      actions.pending!.complete(OAuthPageActions.result);
      await tester.pump();
      expect(find.text('Cancel adding this account?'), findsOneWidget);
      await tester.tap(find.text('Keep adding'));
      await tester.pumpAndSettle();
      expect(find.byType(OAuthAccountPage), findsNothing);
      expect(find.text('Open'), findsOneWidget);
    },
  );
}
