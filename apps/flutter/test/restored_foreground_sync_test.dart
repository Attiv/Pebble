import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;
import 'test_lifecycle.dart';

class RestoringWriter extends FakeWritableProfile {
  var didRestore = false;
  @override
  Future<BackupAccountReadiness> restoreSettingsBackup({
    required BackupRestoreSnapshot snapshot,
    String? passphrase,
  }) async {
    didRestore = true;
    return (configuredAccountIds:const ['restore-ready'],needsSignIn:1);
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('pebble/test-restored-workers');
  for (final alreadyEnabled in [false, true]) {
    testWidgets(
      'restore only schedules eligible accounts with existing sync consent: $alreadyEnabled',
      (tester) async {
        binding.setTestLifecycleState(AppLifecycleState.resumed);
        binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async =>
              call.method == 'authorizeProfileEditing' ? true : null,
        );
        addTearDown(
          () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          ),
        );
        final writer = RestoringWriter();
        final actions = ProfileMailActions(
          channel: channel,
          loadDirectory: () async => '/fixture',
          networkAvailability: () => const Stream.empty(),
          providerPushes: () => const Stream.empty(),
          openProfile: ({required profileDir}) async => writer,
          loadSyncAccounts: () async => (
            directory: '/fixture',
            accounts: writer.didRestore
                ? const [
                    AccountSummary(
                      id: 'restore-ready',
                      email: 'ready@example.invalid',
                      displayName: 'Ready',
                      provider: 'imap',
                      needsFirstSyncAfterRestore: true,
                    ),
                    AccountSummary(
                      id: 'restore-locked',
                      email: 'locked@example.invalid',
                      displayName: 'Locked',
                      provider: 'imap',
                      needsReconnectAfterRestore: true,
                    ),
                  ]
                : <AccountSummary>[],
          ),
        );
        await actions.authorize();
        if (alreadyEnabled) actions.setForegroundSyncEnabled(true);
        await tester.pump();
        await actions.restoreSettingsBackup(
          directory: '/fixture',
          snapshot: BackupRestoreSnapshot('fixture'),
          isCurrent: () => true,
        );
        await tester.pump();
        expect(
          writer.workerStarts.map((r) => r.$1),
          alreadyEnabled ? ['restore-ready'] : isEmpty,
        );
        actions.dispose();
        await tester.pump();
      },
    );
  }
}
