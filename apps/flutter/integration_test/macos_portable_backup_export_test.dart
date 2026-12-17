import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/backup_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/src/core/account_admin.dart' as admin;
import 'package:pebble/src/core/backup.dart' as b;
import 'package:pebble/src/core/credential_store.dart';
import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

// Only this synthetic store is visible to BackupPage; never resolve a native
// Mac profile or access a real keychain. Native panel is replaced by temp file.
class _Source extends ProfileMailActions {
  _Source(this.session, String path) : super(loadDirectory: () async => path);
  final b.BackupSessionService session;
  @override
  bool get authorized => true;
  @override
  Future<bool> authorize({
    String? expectedDirectory,
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) async => true;
  @override
  Future<BackupPreferences?> backupPreferences({
    required String directory,
    required bool Function() isCurrent,
  }) async => null;
  @override
  Future<AttachmentExport> exportSettingsBackup({
    required String directory,
    required bool includeCredentials,
    String? passphrase,
    required bool Function() isCurrent,
  }) async => AttachmentExport(
    filename: 'synthetic.json',
    bytes: await session.exportSettingsBackup(
      b.BackupEncryption(
        includeCredentials: includeCredentials,
        passphrase: passphrase,
      ),
    ),
  );
  @override
  Future<BackupRestorePreview> previewSettingsBackup({
    required String directory,
    required List<int> data,
    required bool Function() isCurrent,
  }) async {
    final bytes = Uint8List.fromList(data),
        v = session.previewSettingsBackup(bytes);
    return BackupRestorePreview(
      snapshot: BackupRestoreSnapshot(bytes),
      summary: BackupSummary(
        version: v.version,
        exportedAt: v.exportedAt,
        accountCount: v.accountCount,
        ruleCount: v.ruleCount,
        kanbanCardCount: v.kanbanCardCount,
        kanbanNoteCount: v.kanbanNoteCount,
        contactCount: v.contactCount,
        hasTranslateConfig: v.hasTranslateConfig,
        hasEncryptedSecrets: v.hasEncryptedSecrets,
        secretAccountCount: BigInt.from(v.secretAccountCount),
        hasTranslateSecret: v.hasTranslateSecret,
        sizeBytes: v.sizeBytes,
      ),
    );
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const schema = String.fromEnvironment('SYNTHETIC_SCHEMA_B64'),
      ip = int.fromEnvironment('FIXTURE_IMAP'),
      sp = int.fromEnvironment('FIXTURE_SMTP');
  testWidgets(
    'macOS backup page exports settings only or explicit partial encrypted migration',
    (t) async {
      expect(ip, inInclusiveRange(1024, 65535));
      expect(sp, inInclusiveRange(1024, 65535));
      final tmp = await Directory.systemTemp.createTemp(
        'pebble-portable-writer-',
      );
      final dataPath = '${tmp.path}/fixture.db', db = sqlite3.open(dataPath);
      db.execute(utf8.decode(base64Decode(schema)));
      db.execute('PRAGMA user_version=20');
      db.dispose();
      final store = PebbleStoreWriter.open(dataPath),
          crypto = PebbleCrypto.fromKeyHex('07' * 32),
          creds = CredentialStore(store, crypto);
      final core = b.BackupCoreService(
            store: store,
            creds: creds,
            crypto: crypto,
          ),
          session = b.BackupSessionService(
            store: store,
            creds: creds,
            core: core,
          );
      await core.restoreBackupData(
        utf8.encode(
          jsonEncode({
            'version': 3,
            'contacts': [],
            'accounts': [
              for (final u in [
                'imap',
                'imap2',
                'imap3',
                'gmail1',
                'gmail2',
                'gmail3',
              ])
                {
                  'id': 'fixture-$u',
                  'email': '$u@example.invalid',
                  'display_name': 'Fixture $u',
                  'provider': u.startsWith('imap') ? 'imap' : 'gmail',
                },
            ],
          }),
        ),
        null,
      );
      await expectLater(
        session.exportSettingsBackup(
          const b.BackupEncryption(
            includeCredentials: true,
            passphrase: 'fixture-backup-only',
          ),
        ),
        throwsA(isA<b.NoMailboxLoginToExport>()),
      );
      final a = admin.AccountAdminService(store, creds, crypto);
      for (final u in ['imap', 'imap2', 'imap3']) {
        final v = await a.addAccount(
          admin.AddAccountRequest(
            email: '$u@example.invalid',
            displayName: 'Fixture $u',
            provider: 'imap',
            imapHost: '127.0.0.1',
            imapPort: ip,
            smtpHost: '127.0.0.1',
            smtpPort: sp,
            username: '$u@example.invalid',
            password: 'synthetic-mail-only',
            imapSecurity: 'tls',
            smtpSecurity: 'tls',
          ),
        );
        expect(v.id, 'fixture-$u');
      }
      final actions = _Source(session, tmp.path);
      addTearDown(() {
        actions.dispose();
        store.close();
      });
      final exported = <Uint8List>[];
      await t.pumpWidget(
        CupertinoApp(
          locale: const Locale('en'),
          home: BackupPage(
            actions: actions,
            saveBackup:
                ({
                  required name,
                  required bytes,
                  required directory,
                  required actions,
                  required isCurrent,
                }) async {
                  if (!isCurrent()) {
                    throw StateError('synthetic export session changed');
                  }
                  exported.add(bytes);
                  return true;
                },
          ),
        ),
      );
      await t.pumpAndSettle();
      Finder k(String v) => find.byKey(ValueKey(v));
      Future<void> press(Finder f) async {
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump(const Duration(milliseconds: 300));
        await t.pumpAndSettle();
      }

      Future<void> wait(Finder f) async {
        final until = DateTime.now().add(const Duration(seconds: 12));
        while (f.evaluate().isEmpty && DateTime.now().isBefore(until)) {
          await t.pump(const Duration(milliseconds: 80));
        }
        expect(f, findsOneWidget);
      }

      await wait(k('export-settings-backup'));
      await press(k('export-settings-backup'));
      await wait(find.text('Settings backup saved.'));
      expect(
        session.previewSettingsBackup(exported.single).hasEncryptedSecrets,
        false,
      );
      await press(find.byType(CupertinoSwitch).first);
      await t.ensureVisible(k('backup-passphrase'));
      await t.enterText(k('backup-passphrase'), 'fixture-backup-only');
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pumpAndSettle();
      await press(k('export-settings-backup'));
      await wait(find.text('Some mailboxes lack sign-in settings'));
      await press(find.widgetWithText(CupertinoDialogAction, 'Cancel'));
      expect(exported.length, 1);
      await press(k('export-settings-backup'));
      await wait(find.text('Some mailboxes lack sign-in settings'));
      await press(find.widgetWithText(CupertinoDialogAction, 'Confirm'));
      await wait(
        find.textContaining(
          '3 of 6 mailboxes include encrypted sign-in settings',
        ),
      );
      expect(exported.length, 2);
      expect(
        session.previewSettingsBackup(exported.last).secretAccountCount,
        3,
      );
      for (final source in exported) {
        expect(utf8.decode(source), isNot(contains('synthetic-mail-only')));
      }
      await File('${tmp.path}/fixtures.json').writeAsString(
        jsonEncode({
          'META_B64': base64Encode(exported.first),
          'PORTABLE_B64': base64Encode(exported.last),
        }),
      );
      print('PEBBLE_SYNTHETIC_EXPORT=${tmp.path}/fixtures.json');
      await t.pumpWidget(const SizedBox.shrink());
    },
    skip: !Platform.isMacOS || schema.isEmpty,
  );
}
