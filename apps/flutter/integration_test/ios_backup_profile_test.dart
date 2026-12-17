import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/backup_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const disposable = String.fromEnvironment('PEBBLE_DISPOSABLE_SIMULATOR');
  testWidgets(
    'allow editing opens backups and persists an offline WebDAV plan',
    (tester) async {
      // Opt in with the ID of a disposable, empty simulator only. Never read or
      // change accounts in an existing profile, including on a physical device.
      final directory = await loadProfileDirectory();
      expect(disposable, matches(RegExp(r'^[A-Fa-f0-9-]{36}$')));
      expect(directory, contains('/CoreSimulator/Devices/$disposable/'));
      final marker = File('$directory/.pebble-backup-test-fixture');
      if (!await marker.exists()) {
        expect(
          await profileChannel.invokeMethod<bool>('canCreateFirstProfile'),
          true,
        );
        await profileChannel.invokeMethod<void>('createFirstProfile');
        await marker.create(exclusive: true);
      }

      // Dart may already have snapshotted its environment before native consent.
      expect(Platform.environment['PEBBLE_MOBILE_DEK_HEX'], isNull);
      Future<bool> keyAccessDenied() async {
        try {
          await profileChannel.invokeMethod<String>('getMasterDekHex');
          return false;
        } on PlatformException catch (error) {
          return error.code == 'editing_not_authorized';
        }
      }

      expect(
        await keyAccessDenied(),
        isTrue,
        reason: 'Native key access requires explicit consent',
      );
      final actions = ProfileMailActions();
      addTearDown(actions.dispose);
      await tester.pumpWidget(CupertinoApp(home: BackupPage(actions: actions)));
      Future<void> waitFor(Finder finder) async {
        for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(
          finder,
          findsOneWidget,
          reason: [
            for (final text in tester.widgetList<Text>(find.byType(Text)))
              if (text.data?.startsWith('Could not ') == true) text.data,
          ].join(' '),
        );
      }

      await waitFor(find.text('Allow editing'));
      expect(actions.authorized, isFalse);
      await tester.tap(find.text('Allow editing'));
      await waitFor(find.byKey(const ValueKey('export-settings-backup')));
      await tester.tap(find.byKey(const ValueKey('section-webdav')));
      await tester.pumpAndSettle();
      await waitFor(find.byKey(const ValueKey('backup-webdav-url')));
      expect(actions.authorized, isTrue);
      expect(
        find.textContaining('Check profile access and retry.'),
        findsNothing,
      );

      final backup = await actions.exportSettingsBackup(
        directory: directory,
        includeCredentials: false,
        isCurrent: () => true,
      );
      final preview = await actions.previewSettingsBackup(
        directory: directory,
        data: backup.bytes,
        isCurrent: () => true,
      );
      expect(preview.summary.accountCount, 0);
      const request = WebDavRequest(
        url: 'https://pebble.invalid/test',
        username: 'fixture',
        password: 'fixture-only',
      );
      // Save only, with scheduling explicitly disabled: no real HTTP request.
      await actions.saveBackupPreferences(
        directory: directory,
        request: request,
        includeCredentials: false,
        intervalMinutes: 60,
        enabled: false,
        isCurrent: () => true,
      );
      final plan = await actions.backupPreferences(
        directory: directory,
        isCurrent: () => true,
      );
      expect(plan?.url, request.url);
      expect(plan?.hasPassword, isTrue);
      expect(plan?.enabled, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      actions.close();
      var revoked = false;
      for (var i = 0; i < 100 && !revoked; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        revoked = await keyAccessDenied();
      }
      expect(actions.authorized, isFalse);
      expect(
        revoked,
        isTrue,
        reason: 'Closing editing must revoke native key access',
      );
    },
    skip: !Platform.isIOS || disposable.isEmpty,
  );
}
