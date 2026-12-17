import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/account_identity_editor.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/rust_api.dart';

import 'account_names_test.dart' show NameActions, account;

class IdentityActions extends NameActions {
  var fail = false;
  var verifies = 0;
  var applies = 0;
  AccountSummary? savedIdentity;

  @override
  Future<AccountIdentityPreview> previewOauthIdentity({
    required String profileDirectory,
    required String accountId,
    required String expectedEmail,
    required String provider,
    required bool Function() isCurrent,
  }) async {
    verifies++;
    if (fail) throw StateError('SECRET provider response');
    return const AccountIdentityPreview(
      accountId: 'work',
      previousEmail: 'login@example.invalid',
      subject: 'gmail:stable-id',
      email: 'mailbox@example.invalid',
      displayName: 'Verified mailbox',
    );
  }

  @override
  Future<AccountSummary> applyOauthIdentity({
    required String profileDirectory,
    required AccountIdentityPreview preview,
    required String provider,
    required bool Function() isCurrent,
  }) async {
    applies++;
    return savedIdentity ??= const AccountSummary(
      id: 'work',
      email: 'mailbox@example.invalid',
      displayName: 'Original',
      provider: 'gmail',
      accountLabel: 'Work',
    );
  }
}

void main() {
  testWidgets('identity repair preserves dirty names and confirms twice', (
    tester,
  ) async {
    final actions = IdentityActions();
    addTearDown(actions.dispose);
    await tester.pumpWidget(
      CupertinoApp(
        supportedLocales: const [Locale('en'), Locale('zh')],
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        home: AccountNamesPage(
          actions: actions,
          loadDirectory: () async => '/fixture/work',
          loadAccounts: () async => [actions.savedIdentity ?? account],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('account-names-work')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('account-label')),
      'Unsaved',
    );
    // Let the field finish revealing its caret before scrolling to verification.
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey('verify-oauth-identity')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('verify-oauth-identity')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CupertinoDialogAction, 'Allow changes'),
    );
    await tester.pumpAndSettle();
    expect(actions.verifies, 1);
    expect(find.text('mailbox@example.invalid'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('apply-oauth-identity')));
    await tester.pumpAndSettle();
    expect(actions.applies, 1);
    expect(find.text('Unsaved'), findsOneWidget);
    expect(find.byType(AccountIdentityEditor), findsNothing);
  });

  testWidgets(
    'identity verification redacts provider failures and retains retry',
    (tester) async {
      final actions = IdentityActions()..fail = true;
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        CupertinoApp(
          supportedLocales: const [Locale('en'), Locale('zh')],
          localizationsDelegates: GlobalCupertinoLocalizations.delegates,
          home: AccountNamesPage(
            actions: actions,
            loadDirectory: () async => '/fixture/work',
            loadAccounts: () async => [account],
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('account-names-work')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('verify-oauth-identity')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('verify-oauth-identity')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CupertinoDialogAction, 'Allow changes'),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Mailbox verification or saving failed.'),
        findsOneWidget,
      );
      expect(find.textContaining('SECRET'), findsNothing);
      expect(
        find.byKey(const ValueKey('retry-oauth-identity')),
        findsOneWidget,
      );
    },
  );
}
