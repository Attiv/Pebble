import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const disposable = String.fromEnvironment('PEBBLE_DISPOSABLE_SIMULATOR');
  testWidgets(
    'six restored mailboxes have actionable state after reopening their store',
    (_) async {
      final directory = await loadProfileDirectory();
      expect(disposable, matches(RegExp(r'^[A-Fa-f0-9-]{36}$')));
      expect(directory, contains('/CoreSimulator/Devices/$disposable/'));
      {
        // Refuse existing profiles even when invoked on the wrong simulator.
        expect(
          await profileChannel.invokeMethod<bool>('canCreateFirstProfile'),
          true,
        );
        await profileChannel.invokeMethod<void>('createFirstProfile');
        expect(
          await profileChannel.invokeMethod<bool>('authorizeProfileEditing', {
            'profileDirectory': directory,
          }),
          isTrue,
        );
        final profile = await openWritableMailProfile(profileDir: directory);
        try {
          final data = Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'version': 3,
                'contacts': [],
                'accounts': [
                  for (int i = 1; i <= 6; i++)
                    {
                      'id': 'fixture-$i',
                      'provider': 'imap',
                      'display_name': 'Fixture $i',
                      'email': 'fixture$i@example.invalid',
                    },
                ],
              }),
            ),
          );
          final preview = await profile.previewSettingsBackup(data: data);
          expect(preview.summary.accountCount, 6);
          expect(
            (await profile.restoreSettingsBackup(snapshot: preview.snapshot)).needsSignIn,
            6,
          );
          final restored = await listAccountsFromProfile(profileDir: directory);
          expect(restored.every((a) => a.needsReconnectAfterRestore), isTrue);
          final reconnected = await profile.addManualAccount(
            request: const ManualAccountRequest(
              protocol: DraftIncomingProtocol.imap,
              email: 'fixture1@example.invalid',
              displayName: 'First',
              username: 'fixture1',
              password: 'fixture-only',
              imapHost: 'imap.example.invalid',
              imapPort: 993,
              imapSecurity: DraftConnectionSecurity.tls,
              smtpHost: 'smtp.example.invalid',
              smtpPort: 465,
              smtpSecurity: DraftConnectionSecurity.tls,
            ),
          );
          expect(reconnected.id, 'fixture-1');
        } finally {
          profile.dispose();
          await profileChannel.invokeMethod<void>('releaseProfileEditing', {
            'profileDirectory': directory,
          });
        }
      }
      final accounts = await listAccountsFromProfile(profileDir: directory);
      expect(accounts, hasLength(6));
      expect(accounts.where((a) => a.needsReconnectAfterRestore), hasLength(5));
      expect(
        accounts.singleWhere((a) => a.needsFirstSyncAfterRestore).id,
        'fixture-1',
      );
      final page = await listMessagesFromProfile(
        profileDir: directory,
        limit: 20,
        offset: 0,
      );
      expect(page.messages, isEmpty);
    },
    skip: !Platform.isIOS || disposable.isEmpty,
  );
}
