import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/rust_api.dart';

import 'account_names_test.dart' show NameActions;

class DraftActions extends NameActions {
  final checks = <(String, DraftIncomingProtocol, DraftConnectionSettings)>[];
  final smtpChecks = <(String, DraftConnectionSettings)>[];
  Completer<void>? pendingDraft;

  @override
  Future<void> testDraftIncomingConnection({
    required String profileDirectory,
    required DraftIncomingProtocol protocol,
    required DraftConnectionSettings request,
  }) async {
    checks.add((profileDirectory, protocol, request));
    await pendingDraft?.future;
  }

  @override
  Future<void> testDraftSmtpConnection({
    required String profileDirectory,
    required DraftConnectionSettings request,
  }) async {
    smtpChecks.add((profileDirectory, request));
    await pendingDraft?.future;
  }
}

void main() {
  final draft = find.byKey(const ValueKey('open-account-draft'));
  final smtp = find.byKey(const ValueKey('open-account-draft-smtp'));
  final check = find.byKey(const ValueKey('check-account-draft'));
  final close = find.byKey(const ValueKey('close-account-draft'));
  final password = find.byKey(const ValueKey('draft-password'));

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    expect(finder.hitTestable(), findsOneWidget);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> show(
    WidgetTester tester,
    DraftActions actions, {
    String provider = 'imap',
    bool large = false,
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        theme: CupertinoThemeData(
          brightness: large ? Brightness.dark : Brightness.light,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(large ? 3.2 : 1)),
          child: child!,
        ),
        home: AccountNamesPage(
          actions: actions,
          loadDirectory: () async => '/fixture/work',
          loadAccounts: () async => [
            AccountSummary(
              id: 'work',
              email: 'work@example.invalid',
              displayName: 'Sender',
              provider: provider,
              accountLabel: 'Work',
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final account = find.byKey(const ValueKey('account-names-work'));
    if (account.evaluate().isEmpty) {
      await tester.scrollUntilVisible(account, 160);
    }
    await tap(tester, account);
  }

  Future<void> fill(WidgetTester tester, {String? port}) async {
    for (final (name, value) in [
      ('host', 'mail.example.invalid'),
      ('login', 'fixture-user'),
      ('password', 'fixture-password'),
      if (port != null) ('port', port),
    ]) {
      final field = find.byKey(ValueKey('draft-$name'));
      await tester.ensureVisible(field);
      await tester.enterText(field, value);
      await tester.pumpAndSettle();
    }
  }

  testWidgets('draft requires consent and leaves dirty names untouched', (
    tester,
  ) async {
    final actions = DraftActions();
    addTearDown(actions.dispose);
    await show(tester, actions);
    await tester.enterText(
      find.byKey(const ValueKey('account-label')),
      'Unsaved',
    );
    await tap(tester, draft);
    await tap(tester, check);
    expect(
      find.text('Enter a hostname, valid port, login name and password.'),
      findsOneWidget,
    );
    expect(actions.opens, 0);
    await fill(tester, port: '65536');
    await tap(tester, check);
    expect(actions.opens, 0);
    await tester.enterText(find.byKey(const ValueKey('draft-port')), '');
    expect(tester.widget<CupertinoTextField>(password).obscureText, isTrue);
    await tap(tester, check);
    expect(actions.checks, isEmpty);
    await tap(tester, find.text('Cancel').last);
    expect(actions.opens, 0);
    await tap(tester, check);
    await tap(tester, find.text('Allow changes'));
    final (directory, protocol, request) = actions.checks.single;
    expect(directory, '/fixture/work');
    expect(protocol, DraftIncomingProtocol.imap);
    expect(request.security, DraftConnectionSecurity.tls);
    expect(request.port, 993);
    expect(request.username, 'fixture-user');
    expect(request.password, 'fixture-password');
    expect(
      tester.widget<CupertinoTextField>(password).controller!.text,
      isEmpty,
    );
    expect(find.text('Draft incoming connection successful.'), findsOneWidget);
    await tap(tester, close);
    expect(find.text('Unsaved'), findsOneWidget);
    expect(actions.calls, isEmpty);
    expect(actions.connectionCalls, isEmpty);
  });

  testWidgets('POP3 STARTTLS is scoped and clears password before dispatch', (
    tester,
  ) async {
    final actions = DraftActions()..enabled = true;
    addTearDown(actions.dispose);
    await show(tester, actions, provider: 'pop3');
    await tap(tester, draft);
    await tap(tester, find.text('STARTTLS'));
    await fill(tester);
    actions.pendingDraft = Completer<void>();
    await tap(tester, check);
    final (_, protocol, request) = actions.checks.single;
    expect(protocol, DraftIncomingProtocol.pop3);
    expect(request.security, DraftConnectionSecurity.startTls);
    expect(request.port, 110);
    expect(tester.widget<CupertinoButton>(check).onPressed, isNull);
    expect(tester.widget<CupertinoButton>(close).onPressed, isNull);
    expect(
      tester.widget<CupertinoTextField>(password).controller!.text,
      isEmpty,
    );

    actions.pendingDraft!.completeError(
      StateError('SECRET_PROVIDER_DIAGNOSTIC'),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Could not connect. Check the settings and re-enter the password.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('SECRET_PROVIDER_DIAGNOSTIC'), findsNothing);
    expect(tester.widget<CupertinoButton>(check).onPressed, isNotNull);
  });

  testWidgets('SMTP uses its own draft port and never checks incoming', (
    tester,
  ) async {
    final actions = DraftActions()..enabled = true;
    addTearDown(actions.dispose);
    await show(tester, actions);
    await tap(tester, smtp);
    await tap(tester, find.text('STARTTLS'));
    await fill(tester);
    await tap(tester, check);
    final (directory, request) = actions.smtpChecks.single;
    expect(directory, '/fixture/work');
    expect(request.security, DraftConnectionSecurity.startTls);
    expect(request.port, 587);
    expect(actions.checks, isEmpty);
    expect(actions.calls, isEmpty);
    expect(find.text('Draft SMTP connection successful.'), findsOneWidget);
    expect(
      tester.widget<CupertinoTextField>(password).controller!.text,
      isEmpty,
    );
  });

  testWidgets('draft fits narrow dark large-text and is absent for OAuth', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(335, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final actions = DraftActions();
    addTearDown(actions.dispose);
    await show(tester, actions, provider: 'gmail', large: true);
    expect(draft, findsNothing);
    expect(smtp, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await show(tester, actions, large: true);
    await tap(tester, draft);
    await tester.ensureVisible(close);
    await tester.pumpAndSettle();
    expect(close.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
