import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/account_admin.dart';
import 'package:pebble/src/core/account_settings.dart';
import 'package:pebble/src/core/backup.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/raw_message.dart';

import 'backup_test.dart' show fixture;

void main() {
  test(
    'settings backup: missing login, missing SMTP and unsafe SMTP are distinct',
    () async {
      final tmp = await Directory.systemTemp.createTemp('pebble-smtp-restore-');
      addTearDown(() => tmp.delete(recursive: true));
      final (store, creds, crypto) = await fixture(tmp, 'fixture');
      addTearDown(store.close);
      final core = BackupCoreService(
        store: store,
        creds: creds,
        crypto: crypto,
      );
      final smtp = ManualSettingsService(store, creds, crypto);
      final admin = AccountAdminService(store, creds, crypto);
      const id = 'restore-smtp';
      await core.restoreBackupData(
        serializeBackup({
          'version': 3,
          'contacts': [],
          'accounts': [
            {
              'id': id,
              'email': 'fixture@example.invalid',
              'display_name': 'Fixture',
              'provider': 'imap',
            },
          ],
        }),
        null,
      );
      await expectLater(
        smtp.getManualSmtpSettings(id),
        throwsA(
          isA<RestoredSmtpLoginMissing>().having(
            (x) => x.canReconnect,
            'safe target',
            true,
          ),
        ),
      );
      AddAccountRequest request(String target) => AddAccountRequest(
        email: 'fixture@example.invalid',
        provider: 'imap',
        displayName: 'Fixture',
        username: 'in',
        password: 'fixture-only',
        imapHost: 'imap.example.invalid',
        imapPort: 993,
        imapSecurity: 'tls',
        smtpHost: 'smtp.example.invalid',
        smtpPort: 465,
        smtpSecurity: 'tls',
        expectedRestoredAccountId: target,
      );
      await expectLater(
        admin.addAccount(request('wrong-id')),
        throwsA(isA<MailValidationError>()),
      );
      expect(store.listFullAccounts().length, 1);
      expect((await admin.addAccount(request(id))).id, id);
      final valid = await smtp.getManualSmtpSettings(id);
      expect(valid.host, 'smtp.example.invalid');
      final portable = await core.buildBackupData('synthetic-backup-key');
      final (second, sc, sk) = await fixture(tmp, 'credential-inclusive');
      addTearDown(second.close);
      await BackupCoreService(
        store: second,
        creds: sc,
        crypto: sk,
      ).restoreBackupData(portable, 'synthetic-backup-key');
      expect(
        await ManualSettingsService(second, sc, sk).getManualSmtpSettings(id),
        valid,
      );

      await expectLater(
        admin.addAccount(request(id)),
        throwsA(isA<MailValidationError>()),
      ); // Changed/already reconnected, never insert another row.
      expect(store.listFullAccounts().length, 1);
      final auth = jsonDecode(
        utf8.decode((await creds.loadAccountAuthData(id))!),
      ) as Map<String, dynamic>;
      final originalIncoming = Map.of(auth['imap'] as Map);
      final originalSmtp = Map.of(auth['smtp'] as Map);
      Future<void> put(Map<String, dynamic> value) =>
          creds.storeAccountAuthData(id, utf8.encode(jsonEncode(value)));
      auth.remove('smtp');
      await put(auth);
      final missing = await smtp.getManualSmtpSettings(id);
      expect(missing.host, isEmpty);
      expect(missing.username, isEmpty);
      expect(missing.port, 0);
      const configured = ManualSmtpSettings(
        host: 'relay.example.invalid',
        port: 587,
        username: 'out',
        security: ImapSecurity.startTls,
      );
      await smtp.updateManualSmtpSettings(
        id,
        missing,
        configured,
        'out-fixture-only',
      );
      await expectLater(
        smtp.updateManualSmtpSettings(
          id,
          missing,
          configured,
          'new-fixture-only',
        ),
        throwsA(isA<MailValidationError>()),
      );
      final saved = jsonDecode(
        utf8.decode((await creds.loadAccountAuthData(id))!),
      );
      expect(saved['imap'], originalIncoming);
      expect(saved['smtp']['password'], 'out-fixture-only');
      expect(await smtp.getManualSmtpSettings(id), configured);
      for (final change in [
        {'security': 'plain'},
        {'security': 'unknown'},
        {'accept_invalid_certs': true},
        {'port': 65536},
      ]) {
        await put({
          ...auth,
          'smtp': {...originalSmtp, ...change},
        });
        await expectLater(
          smtp.getManualSmtpSettings(id),
          throwsA(
            allOf(
              isA<MailValidationError>(),
              isNot(isA<RestoredSmtpLoginMissing>()),
            ),
          ),
        );
        await expectLater(
          smtp.updateManualSmtpSettings(
            id,
            missing,
            configured,
            'out-fixture-only',
          ),
          throwsA(isA<MailValidationError>()),
        );
      }
      await put({
        ...auth,
        'smtp': originalSmtp,
        'xoauth2': {'provider': 'fixture'},
      });
      await expectLater(
        smtp.getManualSmtpSettings(id),
        throwsA(isA<SmtpOAuthManaged>()),
      );
    },
  );
}
