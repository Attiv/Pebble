import 'dart:convert';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/compose_navigation.dart';
import 'package:pebble/compose_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/src/core/smtp.dart';
import 'package:pebble/src/core/models.dart' as core;

const email = 'imap@example.invalid';

class _LocalTransport extends ProfileMailActions {
  int accepted = 0, attempts = 0;
  String? fault;
  @override
  bool get authorized => true;
  @override
  Future<bool> authorize({
    String? expectedDirectory,
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) async => true;
  @override
  Future<SavedEmailSignature> getEmailSignature({
    required String directory,
    required String accountId,
    required bool Function() isCurrent,
  }) async => const SavedEmailSignature(bodyText: '');
  @override
  Future<DeliveryStatus> sendCompose({
    required String directory,
    required String accountId,
    required ComposeRequest request,
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent() || request.to.length != 1 || request.to.single != email)
      throw StateError('Invalid fixture scope');
    ++attempts;
    try {
      await SmtpSender(
        const SmtpConfig(
          host: '127.0.0.1',
          port: int.fromEnvironment('FIXTURE_SMTP'),
          username: email,
          password: 'synthetic-mail-only',
        ),
      ).send(
        from: const core.EmailAddress(address: email),
        to: request.to,
        cc: [],
        bcc: [],
        subject: request.subject,
        bodyText: request.bodyText,
      );
    } catch (e) {
      // The test points only at a generated loopback fixture.
      fault = "${e.runtimeType}: $e";
      rethrow;
    }
    ++accepted;
    return DeliveryStatus.sent;
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'native Mac compose → trusted loopback SMTP acceptance → original route',
    (t) async {
      expect(Platform.isMacOS, true);
      expect(const int.fromEnvironment('FIXTURE_SMTP'), greaterThan(1024));
      SecurityContext.defaultContext.setTrustedCertificatesBytes(
        base64Decode(const String.fromEnvironment('FIXTURE_PUBLIC_CA')),
      );
      final a = _LocalTransport();
      addTearDown(a.dispose);
      await t.pumpWidget(
        CupertinoApp(
          home: Builder(
            builder: (c) => CupertinoPageScaffold(
              child: CupertinoButton(
                child: const Text('Back at fixture mailbox'),
                onPressed: () => openComposePage(
                  context: c,
                  directory: '/synthetic',
                  account: const AccountSummary(
                    id: 'only',
                    email: email,
                    provider: 'imap',
                    displayName: 'Synthetic',
                  ),
                  actions: a,
                  initial: const ComposeDraft(
                    to: [email],
                    cc: [],
                    bcc: [],
                    subject: 'Local smoke',
                    bodyText: 'Local fixture only',
                    attachments: [],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('Back at fixture mailbox'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 550));
      expect(find.byKey(const ValueKey('compose-send')), findsOneWidget);
      // Flutter's desktop integration runner launches hidden by design. Model
      // a visible compose window, following the platform lifecycle transitions.
      if (t.binding.lifecycleState == AppLifecycleState.paused)
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      if (t.binding.lifecycleState == AppLifecycleState.hidden)
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      if (t.binding.lifecycleState != AppLifecycleState.resumed)
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.tap(find.byKey(const ValueKey('compose-send')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.text('Send this message?'), findsOneWidget);
      await t.tap(find.widgetWithText(CupertinoDialogAction, 'Send'));
      await t.pump();
      expect(find.byType(ComposePage), findsOneWidget);
      expect(a.accepted, 0);
      for (var i = 0; i < 180 && a.accepted == 0 && a.fault == null; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(
        a.accepted,
        1,
        reason:
            'attempts=${a.attempts} fault=${a.fault} lifecycle=${t.binding.lifecycleState} undo=${find.byKey(const ValueKey("undo-send")).evaluate().length}',
      );
      for (
        var i = 0;
        i < 20 && find.byType(ComposePage).evaluate().isNotEmpty;
        i++
      ) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(ComposePage), findsNothing);
      expect(find.text('Back at fixture mailbox'), findsOneWidget);
    },
  );
}
