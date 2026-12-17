import 'dart:convert';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const disposable = String.fromEnvironment('PEBBLE_DISPOSABLE_SIMULATOR');
  testWidgets('账户名称与标签 → 发信设置 → 在恢复的原邮箱上重连', (t) async {
    final directory = await loadProfileDirectory();
    expect(disposable, matches(RegExp(r'^[A-Fa-f0-9-]{36}$')));
    expect(directory, contains('/CoreSimulator/Devices/$disposable/'));
    expect(
      await profileChannel.invokeMethod<bool>('canCreateFirstProfile'),
      true,
    );
    await profileChannel.invokeMethod<void>('createFirstProfile');
    final actions = ProfileMailActions();
    addTearDown(actions.dispose);
    expect(await actions.authorize(expectedDirectory: directory), true);
    final backup = utf8.encode(
      jsonEncode({
        'version': 3,
        'contacts': [],
        'accounts': [
          {
            'id': 'smtp-fixture',
            'email': 'fixture@example.invalid',
            'display_name': 'Fixture',
            'provider': 'imap',
          },
        ],
      }),
    );
    final preview = await actions.previewSettingsBackup(
      directory: directory,
      data: backup,
      isCurrent: () => true,
    );
    expect(
      (await actions.restoreSettingsBackup(
        directory: directory,
        snapshot: preview.snapshot,
        isCurrent: () => true,
      )).needsSignIn,
      1,
    );
    await t.pumpWidget(
      CupertinoApp(
        locale: const Locale('zh'),
        supportedLocales: const [Locale('zh')],
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        home: AccountNamesPage(actions: actions),
      ),
    );
    Finder key(String k) => find.byKey(ValueKey(k));
    Future<void> wait(Finder f) async {
      for (int i = 0; i < 100 && f.evaluate().isEmpty; i++) {
        await t.pump(const Duration(milliseconds: 75));
      }
      expect(
        f,
        findsOneWidget,
        reason: find.textContaining('无法读取发信设置').evaluate().isNotEmpty
            ? '错误地把缺失登录配置显示为 TLS 读取错误'
            : null,
      );
    }

    Future<void> tap(String k) async {
      final f = key(k);
      await wait(f);
      await t.ensureVisible(f);
      await t.pumpAndSettle();
      await t.tap(f);
      await t.pumpAndSettle();
    }

    Future<void> enter(String k, String v) async {
      final f = key(k);
      await t.ensureVisible(f);
      await t.enterText(f, v);
      await t.pumpAndSettle();
    }

    await tap('account-names-smtp-fixture');
    await tap('edit-account-smtp');
    await tap('reconnect-restored-smtp');
    expect(
      t
          .widget<CupertinoTextField>(key('manual-account-email'))
          .controller!
          .text,
      'fixture@example.invalid',
    );
    expect(
      t
          .widget<CupertinoTextField>(key('manual-account-smtp-host'))
          .controller!
          .text,
      isEmpty,
    );
    await enter('manual-account-imap-host', 'imap.example.invalid');
    await enter('manual-account-imap-port', '993');
    await enter('manual-account-smtp-host', 'smtp.example.invalid');
    await enter('manual-account-smtp-port', '465');
    await enter('manual-account-password', 'fixture-only');
    FocusManager.instance.primaryFocus?.unfocus();
    await t.pumpAndSettle();
    await tap('save-manual-account');
    await wait(key('account-smtp-host'));
    expect(
      t.widget<CupertinoTextField>(key('account-smtp-host')).controller!.text,
      'smtp.example.invalid',
    );
    expect(
      t
          .widget<CupertinoTextField>(key('account-smtp-password'))
          .controller!
          .text,
      isEmpty,
    );
    final live = await listAccountsFromProfile(profileDir: directory);
    expect(live.single.id, 'smtp-fixture');
    expect(live.single.needsReconnectAfterRestore, false);
  }, skip: !Platform.isIOS || disposable.isEmpty);
}
