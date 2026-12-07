import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/manual_account_page.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

void main() {
  const channel = MethodChannel('pebble/test-manual-account-page');
  late ValueNotifier<bool> current;
  late FakeWritableProfile profile;
  late ProfileMailActions actions;

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async =>
              call.method == 'authorizeProfileEditing' ? true : null,
        );
    current = ValueNotifier(true);
    profile = FakeWritableProfile();
    actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => '/fixture/work',
      openProfile: ({required profileDir}) async => profile,
    );
  });

  tearDown(() async {
    current.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets(
    'validates ports and saves only the secure manual-account scope',
    (tester) async {
      addTearDown(actions.dispose);
      await tester.pumpWidget(
        CupertinoApp(
          home: ManualAccountPage(
            profileDirectory: '/fixture/work',
            current: current,
            isCurrent: () => true,
            actions: actions,
          ),
        ),
      );

      Future<void> enter(String key, String value) async {
        final field = find.byKey(ValueKey('manual-account-$key'));
        await tester.ensureVisible(field);
        await tester.pump();
        await tester.enterText(field, value);
        await tester.pump();
        await tester.pump();
      }

      await enter('email', 'mail@example.invalid');
      await enter('password', 'fixture-secret');
      await enter('imap-host', 'imap.example.invalid');
      await enter('imap-port', '0');
      await enter('smtp-host', 'smtp.example.invalid');
      await tester.ensureVisible(
        find.byKey(const ValueKey('save-manual-account')),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('save-manual-account')));
      await tester.pump();
      expect(profile.manualAccountCalls, isEmpty);
      expect(
        find.text(
          'Check the email, server hosts, ports, login name, and password.',
        ),
        findsOneWidget,
      );

      await enter('imap-port', '993');
      await tester.ensureVisible(
        find.byKey(const ValueKey('save-manual-account')),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('save-manual-account')));
      await tester.pump();
      await tester.tap(find.text('Allow changes'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final request = profile.manualAccountCalls.single;
      expect(request.protocol, DraftIncomingProtocol.imap);
      expect(request.imapPort, 993);
      expect(request.smtpPort, 465);
      expect(request.imapSecurity, DraftConnectionSecurity.tls);
      expect(request.smtpSecurity, DraftConnectionSecurity.tls);
      expect(request.password, 'fixture-secret');
      expect(request.accountLabel, isNull);
    },
  );
}
