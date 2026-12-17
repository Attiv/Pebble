import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/about_page.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/backup_page.dart';
import 'package:pebble/pebble_tokens.dart';
import 'package:pebble/rust_api.dart';

import '../test/backup_page_test.dart' show BackupActions, FakeBackupSnapshot;

class _PreviewActions extends BackupActions {
  @override
  Future<AccountProxyPreferences> getAccountProxySetting({
    required String profileDirectory,
    required String accountId,
    bool Function()? isCurrent,
  }) async => AccountProxyPreferences(
    accountId: accountId,
    policy: AccountProxyPolicy.inherit,
  );
  @override
  Future<BackupRestorePreview> previewSettingsBackup({
    required String directory,
    required List<int> data,
    required bool Function() isCurrent,
  }) async => BackupRestorePreview(
    snapshot: FakeBackupSnapshot(),
    summary: BackupSummary(
      version: 3,
      exportedAt: 1,
      accountCount: 4,
      ruleCount: 2,
      kanbanCardCount: 0,
      kanbanNoteCount: 0,
      contactCount: 12,
      hasTranslateConfig: false,
      hasEncryptedSecrets: true,
      secretAccountCount: BigInt.from(3),
      hasTranslateSecret: false,
      sizeBytes: 2048,
    ),
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('offline native gallery for deep settings', (t) async {
    final acts = _PreviewActions(),
        boundary = GlobalKey(),
        output = await Directory.systemTemp.createTemp('pebble-tools-gallery-');
    print('PEBBLE_DEEP_GALLERY=${output.path}');
    var dark = false;
    Future<void> show(Widget page) async {
      await t.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: CupertinoApp(
            key: UniqueKey(),
            debugShowCheckedModeBanner: false,
            theme: CupertinoThemeData(
              primaryColor: PebbleColors.accent,
              barBackgroundColor: PebbleColors.sidebar,
              scaffoldBackgroundColor: PebbleColors.main,
              brightness: dark ? Brightness.dark : Brightness.light,
            ),
            locale: const Locale('zh'),
            supportedLocales: const [Locale('zh')],
            localizationsDelegates: GlobalCupertinoLocalizations.delegates,
            home: page,
          ),
        ),
      );
      await t.pumpAndSettle();
    }

    Finder key(String k) => find.byKey(ValueKey(k));
    Future<void> locate(Finder f, {double alignment = .1}) async {
      expect(f, findsOneWidget);
      await Scrollable.ensureVisible(
        f.evaluate().single,
        alignment: alignment,
        duration: Duration.zero,
      );
      await t.pumpAndSettle();
    }

    Future<void> tap(Finder f) async {
      await t.ensureVisible(f);
      await t.pumpAndSettle();
      await t.tap(f);
      await t.pumpAndSettle();
    }

    Future<void> ifTab(String k) async {
      final f = key(k);
      if (f.evaluate().isNotEmpty) {
        await tap(f);
      }
    }

    Future<void> shot(String name) async {
      await t.pump();
      final r =
          await (boundary.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage(pixelRatio: Platform.isIOS ? 2 : 1.5);
      final d = (await r.toByteData(format: ui.ImageByteFormat.png))!;
      await File('${output.path}/$name.png')
          .writeAsBytes(d.buffer.asUint8List(d.offsetInBytes, d.lengthInBytes));
      r.dispose();
    }

    Widget backup() => BackupPage(
      actions: acts,
      pickBackup: ({required maximumBytes, types = const []}) async =>
          (name: 'Pebble-迁移示例.json', bytes: Uint8List(1)),
    );
    await show(backup());
    await shot('01-local');
    await ifTab('section-webdav');
    if (key('section-webdav').evaluate().isEmpty) {
      await locate(key('backup-webdav-url'), alignment: .35);
    }
    await shot('02-webdav');
    dark = true;
    await show(backup());
    await ifTab('section-schedule');
    if (key('section-schedule').evaluate().isEmpty) {
      await locate(key('backup-interval-30'), alignment: .3);
    }
    await shot('03-schedule-dark');
    dark = false;
    await show(backup());
    await tap(key('pick-settings-backup'));
    if (key('section-local').evaluate().isEmpty) {
      await locate(key('restore-backup-passphrase'), alignment: .6);
    }
    await shot('04-preview');
    dark = true;
    await show(
      AboutPage(
        loadVersion: () async => '1.0.3',
        checkHealth: () async => '2 个合成邮箱。',
        checkUpdate: () async => const ReleaseUpdate(
          latestVersion: '1.0.3',
          releaseUrl: 'https://example.invalid/',
          isNewer: false,
        ),
        openRelease: (_) async => false,
        loadLog: () async => const AppLogSnapshot(
          path: '/fixture/local.log',
          content: '17:42  资料库就绪\n17:43  合成会话已结束',
          truncated: false,
        ),
      ),
    );
    await ifTab('open-diagnostics');
    await tap(key('read-app-log'));
    if (key('diagnostic-page').evaluate().isEmpty) {
      await locate(key('read-app-log'), alignment: .35);
    }
    await shot('05-diagnostics-dark');
    await show(
      AccountNamesPage(
        actions: acts,
        loadDirectory: () async => '/fixture',
        loadAccounts: () async => [
          const AccountSummary(
            id: 'local-example',
            email: 'studio@example.invalid',
            displayName: '工作室',
            provider: 'imap',
          ),
        ],
      ),
    );
    await tap(key('account-names-local-example'));
    await locate(key('edit-account-proxy'), alignment: .65);
    await shot('06-account-advanced-dark');
    await tap(key('edit-account-proxy'));
    await shot('07-account-proxy-dark');
    await Future<void>.delayed(const Duration(seconds: 5));
    await t.pumpWidget(const SizedBox.shrink());
    acts.dispose();
  }, skip: !const bool.fromEnvironment('PEBBLE_DEEP_CAPTURE'));
}
