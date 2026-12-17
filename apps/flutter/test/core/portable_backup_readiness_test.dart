import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/backup.dart';
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/oauth.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/store_write.dart';

import 'backup_test.dart' show fixture;

void main() {
  late Directory tmp;
  late PebbleStoreWriter source, target;
  late CredentialStore sc, tc;
  late BackupCoreService before, after;
  late BackupSessionService restore;
  final shape = serializeBackup({
    'version': 3,
    'contacts': [],
    'accounts': [
      for (final p in ['gmail', 'imap'])
        {
          'id': 'fixture-$p',
          'email': '$p@example.invalid',
          'provider': p,
          'display_name': p,
        },
    ],
  });
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('portable-readiness-');
    final s = await fixture(tmp, 'source'), d = await fixture(tmp, 'target');
    source = s.$1;
    target = d.$1;
    sc = s.$2;
    final targetKey = PebbleCrypto.fromKeyHex('31' * 32);
    tc = CredentialStore(target, targetKey);
    before = BackupCoreService(store: source, creds: sc, crypto: s.$3);
    after = BackupCoreService(store: target, creds: tc, crypto: targetKey);
    restore = BackupSessionService(store: target, creds: tc, core: after);
    await before.restoreBackupData(shape, null);
  });
  tearDown(() async {
    source.close();
    target.close();
    await tmp.delete(recursive: true);
  });
  test('credential request cannot silently downgrade to plain settings; plain remains available', () async {
    await expectLater(
      before.buildBackupData('example-only'),
      throwsA(isA<NoMailboxLoginToExport>()),
    );
    final data = await before.buildBackupData(null);
    expect(previewBackup(data).hasEncryptedSecrets, false);
    final result = await restore.restoreSettingsBackup(data, null);
    expect(result.configuredAccountIds, isEmpty);
    expect(result.needsSignIn, 2);
  });
  test('wrong password changes nothing; portable OAuth sign-in re-sealed for a different device, unauthenticated summary not trusted', () async {
    final mock = StoredOAuthAuthData(
      accessToken: 'fake-access',
      refreshToken: 'fake-refresh',
      scopes: ['fixture'],
    ).toJson();
    await sc.storeAccountAuthData(
      'fixture-gmail',
      utf8.encode(jsonEncode(mock)),
    );
    final data = await before.buildBackupData('example-only');
    expect(utf8.decode(data), isNot(contains('fake-refresh')));
    final raw = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
    (raw['secret_summary'] as Map<String, dynamic>)['account_auth_count'] = 17;
    final altered = serializeBackup(raw);
    await expectLater(
      restore.restoreSettingsBackup(altered, 'other-only'),
      throwsA(anything),
    );
    expect(target.listFullAccounts(), isEmpty);
    final ready = await restore.restoreSettingsBackup(altered, 'example-only');
    expect(ready.configuredAccountIds, ['fixture-gmail']);
    expect(ready.needsSignIn, 1);
    expect(
      target.getAuthDataCiphertext('fixture-gmail'),
      isNot(orderedEquals(source.getAuthDataCiphertext('fixture-gmail')!)),
    );
    expect(
      jsonDecode(utf8.decode((await tc.loadAccountAuthData('fixture-gmail'))!)),
      mock,
    );
    final existing = await restore.restoreSettingsBackup(shape, null);
    expect(existing.configuredAccountIds, ['fixture-gmail']);
    expect(existing.needsSignIn, 1);
  });
  test(
    'translation-only encrypted section never counts as a usable mailbox',
    () async {
      source.saveTranslateConfigRecord(
        const TranslateConfigRecord(
          id: 'active',
          providerType: 'deeplx',
          config: '{"key":"fixture-only"}',
          isEnabled: true,
          createdAt: 1,
          updatedAt: 1,
        ),
      );
      final data = await before.buildBackupData('example-only');
      expect(previewBackup(data).hasEncryptedSecrets, true);
      expect(previewBackup(data).secretAccountCount, 0);
      final result = await restore.restoreSettingsBackup(data, 'example-only');
      expect(result.configuredAccountIds, isEmpty);
      expect(result.needsSignIn, 2);
    },
  );
}
