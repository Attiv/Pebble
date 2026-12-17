import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/gmail_relay_pairing.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

class SyntheticActions extends ProfileMailActions {
  SyntheticActions() : super(loadDirectory: () async => '/synthetic');
  bool active = false;
  final calls = <String>[];
  @override
  Future<Map<String, String>> gmailRelayConnection({
    required String directory,
    required PushSettings expected,
    required String accountId,
    required String operation,
    String? flow,
    String? code,
    required bool Function() isCurrent,
  }) async {
    expect(directory, '/synthetic');
    expect(accountId, 'gmail');
    expect(isCurrent(), true);
    calls.add(operation);
    if (operation == 'start')
      return {
        'url': 'https://accounts.google.com/o/oauth2/v2/auth',
        'flow': 'stub',
      };
    if (operation == 'finish') {
      expect(flow, 'stub');
      expect(code, '12345678');
      active = true;
    }
    if (operation == 'remove') active = false;
    return {'enabled': active.toString()};
  }
}

const expected = PushSettings(
  enabled: true,
  serverUrl: 'https://example.invalid',
  deviceId: 'synthetic',
  registered: true,
  hasPushToken: true,
);
void main() {
  test(
    'trial invitation binding includes exact mailbox and original device',
    () async {
      const reference =
          '92e7b3c965467ae8474d04c5531c048ff53930083a1e7f12207d275272c5b0d7';
      expect(
        await gmailInviteBinding('synthetic', 'gmail', ' ABC@example.invalid '),
        reference,
      );
      expect(
        await gmailInviteBinding('another', 'gmail', 'abc@example.invalid'),
        isNot(reference),
      );
      expect(
        await gmailInviteBinding(
          'synthetic',
          'gmail',
          'different@example.invalid',
        ),
        isNot(reference),
      );
    },
  );
  test('non-secret scoped pilot selector matches backend vector', () async {
    expect(
      await gmailPilotBinding('synthetic', 'gmail'),
      'c7d2ed929fb5d2a54878c2a8b0e26fd09ab136ad6e115c4f834dc6559b36db0d',
    );
    expect(
      await gmailPilotBinding('synthetic', 'another'),
      isNot('c7d2ed929fb5d2a54878c2a8b0e26fd09ab136ad6e115c4f834dc6559b36db0d'),
    );
  });
  testWidgets(
    'registered Gmail: select, explicit browser consent, complete on same device, stop',
    (t) async {
      final actions = SyntheticActions();
      var browserCalls = 0;
      await t.pumpWidget(
        CupertinoApp(
          home: GmailRelayPairingPage(
            directory: '/synthetic',
            expected: expected,
            actions: actions,
            loadAccounts: () async => (
              directory: '/synthetic',
              accounts: [
                const AccountSummary(
                  id: 'gmail',
                  email: 'example@example.invalid',
                  displayName: 'Fake',
                  provider: 'gmail',
                ),
                const AccountSummary(
                  id: 'imap',
                  email: 'private-irrelevant@example.invalid',
                  displayName: 'Fake',
                  provider: 'imap',
                ),
              ],
            ),
            openAuthorization: (uri) async {
              browserCalls++;
              expect(uri.host, 'accounts.google.com');
              return true;
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('private-irrelevant@example.invalid'), findsNothing);
      await t.tap(find.text('example@example.invalid'));
      await t.pumpAndSettle();
      expect(find.text('Not authorized for this device'), findsOneWidget);
      expect(browserCalls, 0);
      await t.tap(find.text('Authorize at Google'));
      await t.pumpAndSettle();
      expect(browserCalls, 1);
      await t.enterText(find.byType(CupertinoTextField), '12345678');
      await t.pumpAndSettle();
      await t.ensureVisible(find.text('Finish connecting'));
      await t.tap(find.text('Finish connecting'));
      await t.pumpAndSettle();
      expect(find.text('Connected for this device'), findsOneWidget);
      await t.ensureVisible(find.text('Stop Gmail alerts on this device'));
      await t.tap(find.text('Stop Gmail alerts on this device'));
      await t.pumpAndSettle();
      expect(find.text('Not authorized for this device'), findsOneWidget);
      expect(actions.calls, ['status', 'start', 'finish', 'remove']);
    },
  );
  testWidgets('changing profile refuses to show previous Gmail accounts', (
    t,
  ) async {
    await t.pumpWidget(
      CupertinoApp(
        home: GmailRelayPairingPage(
          directory: '/expected',
          expected: expected,
          actions: SyntheticActions(),
          loadAccounts: () async =>
              (directory: '/elsewhere', accounts: <AccountSummary>[]),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Library unavailable'), findsOneWidget);
    expect(find.text('Authorize at Google'), findsNothing);
  });
}
