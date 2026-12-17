import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/about_page.dart';
import 'package:pebble/backup_page.dart';
import 'package:pebble/rust_api.dart';

import 'backup_page_test.dart' show BackupActions;

void main() {
  Finder key(String s) => find.byKey(ValueKey(s));
  Future<void> press(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  testWidgets(
    'only the current task is exposed; drafts persist without contacting WebDAV',
    (t) async {
      final a = BackupActions();
      await t.pumpWidget(CupertinoApp(home: BackupPage(actions: a)));
      await t.pumpAndSettle();
      expect(key('export-settings-backup'), findsOneWidget);
      expect(key('backup-webdav-url'), findsNothing);
      await press(t, key('section-webdav'));
      await t.enterText(
        key('backup-webdav-url'),
        'https://synthetic.example.invalid/backup',
      );
      await press(t, key('section-schedule'));
      expect(key('save-backup-preferences'), findsOneWidget);
      expect(key('backup-webdav-url'), findsNothing);
      await press(t, key('edit-schedule-destination'));
      expect(
        t.widget<CupertinoTextField>(key('backup-webdav-url')).controller!.text,
        'https://synthetic.example.invalid/backup',
      );
      expect(a.requests, isEmpty);
      expect(a.downloads, 0);
      await t.pumpWidget(const SizedBox.shrink());
      a.dispose();
    },
  );
  testWidgets(
    'at narrow width and enlarged text each task has a reachable action',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 620);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final a = BackupActions();
      await t.pumpWidget(
        CupertinoApp(
          builder: (c, child) => MediaQuery(
            data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(1.7)),
            child: child!,
          ),
          home: BackupPage(actions: a),
        ),
      );
      await t.pumpAndSettle();
      for (final (id, action) in [
        ('local', 'pick-settings-backup'),
        ('webdav', 'test-webdav-connection'),
        ('schedule', 'save-backup-preferences'),
      ]) {
        await press(t, key('section-$id'));
        await t.ensureVisible(key(action));
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        expect(t.getSize(key('section-$id')).height, greaterThanOrEqualTo(44));
      }
      await t.pumpWidget(const SizedBox.shrink());
      a.dispose();
    },
  );
  testWidgets(
    'opening diagnostics never reads the log or dispatches a network request',
    (t) async {
      var reads = 0, network = 0;
      await t.pumpWidget(
        CupertinoApp(
          home: AboutPage(
            loadVersion: () async => '1.0.3',
            checkUpdate: () async {
              network++;
              throw StateError('not needed');
            },
            loadLog: () async {
              reads++;
              return const AppLogSnapshot(
                path: '/private/synthetic-fixture',
                content: 'Synthetic local line',
                truncated: true,
              );
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      await press(t, key('open-diagnostics'));
      expect(reads, 0);
      expect(network, 0);
      await press(t, key('read-app-log'));
      expect(reads, 1);
      expect(find.text('Recent excerpt'), findsOneWidget);
      expect(find.text('Synthetic local line'), findsOneWidget);
      expect(find.textContaining('/private/synthetic-fixture'), findsNothing);
      expect(network, 0);
    },
  );
}
