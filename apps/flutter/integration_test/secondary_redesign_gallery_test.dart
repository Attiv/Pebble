import 'dart:io';
import 'dart:ui' as ui;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/account_smtp_editor.dart';
import 'package:pebble/backup_page.dart';
import 'package:pebble/compose_page.dart';
import 'package:pebble/manual_account_page.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/pebble_tokens.dart';
import 'package:pebble/src/core/account_settings.dart'
    show RestoredSmtpLoginMissing;

import '../test/backup_page_test.dart' show BackupActions;

class _IsolatedActions extends BackupActions {
  @override
  Future<AccountSmtpSettings> getManualSmtpSettings({
    required String profileDirectory,
    required String accountId,
    required bool Function() isCurrent,
  }) async => throw RestoredSmtpLoginMissing(true);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('二级界面实际渲染，只有合成资料，无网络和文件导入', (t) async {
    final actions = _IsolatedActions(),
        valid = ValueNotifier(true),
        boundary = GlobalKey();
    final out = const bool.fromEnvironment('PEBBLE_REVIEW_CAPTURE')
        ? await Directory.systemTemp.createTemp('pebble-redesign-gallery-')
        : null;
    if (out != null) {
      print('PEBBLE_GALLERY=${out.path}');
    }
    final fixture = const AccountSummary(
      id: 'studio',
      email: 'studio@example.invalid',
      displayName: '工作室邮箱',
      provider: 'imap',
    );
    final restore = const AccountSummary(
      id: 'archive',
      email: 'archive@example.invalid',
      displayName: '档案邮箱',
      provider: 'imap',
      needsReconnectAfterRestore: true,
    );
    bool dark = false;
    Future<void> show(Widget w) async {
      await t.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: CupertinoApp(
            key: UniqueKey(),
            debugShowCheckedModeBanner: false,
            theme: CupertinoThemeData(
              primaryColor: PebbleColors.accent,
              scaffoldBackgroundColor: PebbleColors.main,
              barBackgroundColor: PebbleColors.sidebar,
              brightness: dark ? Brightness.dark : Brightness.light,
            ),
            locale: const Locale('zh'),
            supportedLocales: const [Locale('zh')],
            localizationsDelegates: GlobalCupertinoLocalizations.delegates,
            home: w,
          ),
        ),
      );
      await t.pumpAndSettle();
    }

    Future<void> capture(String name) async {
      if (out == null) return;
      await t.pump();
      final raster =
          await (boundary.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage(pixelRatio: Platform.isIOS ? 2 : 1.5);
      final data = (await raster.toByteData(format: ui.ImageByteFormat.png))!;
      await File('${out.path}/$name.png').writeAsBytes(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      );
      raster.dispose();
    }

    await show(
      AccountNamesPage(
        actions: actions,
        loadDirectory: () async => '/fixture',
        loadAccounts: () async => [fixture, restore],
      ),
    );
    expect(find.text('待重新连接'), findsOneWidget);
    await capture('01-accounts');
    await show(BackupPage(actions: actions));
    expect(find.byKey(const ValueKey('export-settings-backup')), findsOneWidget);
    await capture('02-backup');
    await show(
      ManualAccountPage(
        profileDirectory: '/fixture',
        actions: actions,
        current: valid,
        isCurrent: () => true,
        reconnectAccount: restore,
      ),
    );
    expect(find.text('邮箱身份'), findsOneWidget);
    await capture('03-reconnect');
    await show(
      ComposePage(
        directory: '/fixture',
        account: fixture,
        actions: actions,
        initial: const ComposeDraft(
          draftId: 'synthetic-draft',
          to: ['design@example.invalid'],
          cc: [],
          bcc: [],
          subject: '下周的项目讨论',
          bodyText: '你好，周三上午的讨论已记在日历上。',
          attachments: [],
        ),
      ),
    );
    expect(find.text('续写草稿'), findsOneWidget);
    expect(find.byKey(const ValueKey('compose-send')), findsOneWidget);
    await capture('04-compose');
    dark = true;
    await show(
      AccountNamesPage(
        actions: actions,
        loadDirectory: () async => '/fixture',
        loadAccounts: () async => [restore],
      ),
    );
    await t.tap(find.byKey(const ValueKey('account-names-archive')));
    await t.pumpAndSettle();
    final btn = find.byKey(const ValueKey('edit-account-smtp'));
    await t.ensureVisible(btn);
    await t.pumpAndSettle();
    await t.tap(btn);
    await t.pumpAndSettle();
    expect(find.byType(AccountSmtpEditor), findsOneWidget);
    expect(find.text('需要重新连接'), findsOneWidget);
    await capture('05-smtp-dark');
    await t.pumpWidget(const SizedBox.shrink());
    valid.dispose();
    actions.dispose();
  });
}
