import 'dart:io';
import 'dart:ui' as ui;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/gmail_beta_client.dart';
import 'package:pebble/gmail_beta_page.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/settings_catalog.dart' as live;

import '../test/gmail_beta_test.dart' show FakeDevice, FakePending;
import 'fixture_previous_settings_catalog.dart' as before;
import 'mobile_visual_preview_test.dart' as mainRoutes;
import 'settings_family_gallery_test.dart' as settings;
import 'deep_settings_gallery_test.dart' as deep;
import 'secondary_redesign_gallery_test.dart' as secondary;
import 'compose_visual_gallery_test.dart' as compose;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  settings.main();
  deep.main();
  secondary.main();
  compose.main();
  mainRoutes.main();
  testWidgets(
    'iOS settings comparison, dynamic type, and synthetic Gmail recovery',
    (t) async {
      final key = GlobalKey();
      final out = await Directory.systemTemp.createTemp(
        'pebble-compare-gallery-',
      );
      print('PEBBLE_COMPARE=${out.path}');
      Future<void> show(
        Widget view, {
        double scale = 1,
        bool dark = false,
      }) async {
        await t.pumpWidget(
          RepaintBoundary(
            key: key,
            child: CupertinoApp(
              locale: const Locale('zh'),
              supportedLocales: const [Locale('zh')],
              localizationsDelegates: GlobalCupertinoLocalizations.delegates,
              theme: CupertinoThemeData(
                brightness: dark ? Brightness.dark : Brightness.light,
              ),
              builder: (c, v) => MediaQuery(
                data: MediaQuery.of(c)
                    .copyWith(textScaler: TextScaler.linear(scale)),
                child: v!,
              ),
              home: view,
            ),
          ),
        );
        await t.pumpAndSettle();
      }

      Future<void> shot(String name) async {
        final img =
            await (key.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary)
                .toImage(pixelRatio: 2);
        final b = (await img.toByteData(format: ui.ImageByteFormat.png))!;
        await File(
          '${out.path}/$name.png',
        ).writeAsBytes(b.buffer.asUint8List(b.offsetInBytes, b.lengthInBytes));
        img.dispose();
      }

      Widget view(Widget x) => CupertinoPageScaffold(
        backgroundColor: CupertinoColors.systemGroupedBackground,
        navigationBar: const CupertinoNavigationBar(middle: Text('设置')),
        child: SafeArea(child: x),
      );
      await show(
        view(
          before.SettingsCatalog(
            items: before.SettingsChapter.values
                .where((x) => x != before.SettingsChapter.system)
                .toList(),
            onChoose: (_) {},
          ),
        ),
      );
      await shot('before-settings');
      final now = view(
        live.SettingsCatalog(
          items: live.SettingsChapter.values
              .where((x) => x != live.SettingsChapter.system)
              .toList(),
          onChoose: (_) {},
        ),
      );
      await show(now);
      await shot('after-settings');
      await show(now, scale: 1.65, dark: true);
      await shot('after-settings-accessible-dark');
      const a = AccountSummary(
        id: 'sample',
        email: 'post@example.invalid',
        displayName: '测试邮箱',
        provider: 'gmail',
      );
      final identity = FakeDevice(), pending = FakePending();
      GmailBetaClient client() => GmailBetaClient(
        identity: identity,
        httpClient: MockClient(
          (_) async =>
              http.Response('{"enabled":false,"needs_invite":false}', 200),
        ),
      );
      final sample = client();
      await pending.save('/fixture', await sample.accountLabel(a.id), 's' * 43);
      sample.close();
      await show(
        GmailBetaPage(
          directory: '/fixture',
          pending: pending,
          createClient: client,
          loadAccounts: () async => (accounts: [a], directory: '/fixture'),
          launchBrowser: (_) async => false,
        ),
      );
      await t.tap(find.text(a.email));
      await t.pumpAndSettle();
      final field = find.byKey(const ValueKey('gmail-beta-browser-code'));
      expect(field, findsOneWidget);
      await t.ensureVisible(field);
      await t.pumpAndSettle();
      await shot('gmail-recovery');
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
