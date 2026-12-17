// A synthetic tour of real route widgets; no real mail, file access or network.
// Optional export uses test_driver/mobile_visual_previews.dart.
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/about_page.dart';
import 'package:pebble/backup_page.dart';
import 'package:pebble/manual_account_page.dart';
import 'package:pebble/pebble_secondary.dart';
import 'package:pebble/rust_api.dart';

import '../test/backup_page_test.dart' show BackupActions;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'secondary routes show editable sections using isolated fixtures',
    (tester) async {
      final actions = BackupActions();
      final current = ValueNotifier(true);
      Future<void> show(String name, Widget page) async {
        await tester.pumpWidget(
          CupertinoApp(
            key: ValueKey(name),
            locale: const Locale('zh'),
            localizationsDelegates: GlobalCupertinoLocalizations.delegates,
            supportedLocales: const [Locale('en'), Locale('zh')],
            home: page,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(PebbleWorkspacePage), findsOneWidget);
        if (const bool.fromEnvironment('PEBBLE_CAPTURE_PREVIEWS')) {
          await binding.takeScreenshot(name);
        }
      }

      const account = AccountSummary(
        id: 'studio',
        email: 'studio@example.invalid',
        displayName: '工作室',
        provider: 'imap',
      );
      await show(
        '01-accounts',
        AccountNamesPage(
          loadAccounts: () async => const [account],
          loadDirectory: () async => '/fixture',
          actions: actions,
        ),
      );
      expect(
        find.byKey(const ValueKey('account-names-studio')),
        findsOneWidget,
      );
      await show(
        '02-setup',
        ManualAccountPage(
          profileDirectory: '/fixture',
          current: current,
          isCurrent: () => true,
          actions: actions,
        ),
      );
      expect(find.text('邮箱身份'), findsOneWidget);
      await show('03-backup', BackupPage(actions: actions));
      expect(find.byType(PebbleSectionCard), findsWidgets);
      await show(
        '04-about',
        AboutPage(
          loadVersion: () async => '1.0.3',
          checkHealth: () async => 'Synthetic healthy profile',
          checkUpdate: () async => const ReleaseUpdate(
            latestVersion: '1.0.3',
            releaseUrl: 'https://example.invalid',
            isNewer: false,
          ),
          openRelease: (_) async => false,
        ),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      current.dispose();
      actions.dispose();
    },
  );
}
