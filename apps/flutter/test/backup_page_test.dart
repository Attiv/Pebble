import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/backup_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

class FakeBackupSnapshot extends Fake implements BackupRestoreSnapshot {}

class FakeBackupPreview extends Fake implements BackupRestorePreview {
  @override
  final BackupRestoreSnapshot snapshot = FakeBackupSnapshot();
  @override
  final BackupSummary summary = BackupSummary(
    version: 1,
    exportedAt: 1,
    accountCount: 0,
    ruleCount: 0,
    kanbanCardCount: 0,
    kanbanNoteCount: 0,
    contactCount: 0,
    hasTranslateConfig: false,
    hasEncryptedSecrets: false,
    secretAccountCount: BigInt.zero,
    hasTranslateSecret: false,
    sizeBytes: 128,
  );
}

class BackupActions extends ProfileMailActions {
  BackupActions() : super(loadDirectory: () async => '/fixture');
  @override
  bool get authorized => true;
  @override
  Future<bool> authorize({String? expectedDirectory, bool restoreOnly = false, bool autoStartSync = false}) async => !restoreOnly;
  var failLoad = false;
  var forgotten = false;
  var deletions = 0;
  final requests = <WebDavRequest>[];
  final preview = FakeBackupPreview();
  var downloads = 0;
  final restored = <BackupRestoreSnapshot>[];
  @override
  Future<BackupPreferences?> backupPreferences({
    required String directory,
    required bool Function() isCurrent,
  }) async {
    if (failLoad) throw StateError('/private/HIDDEN-BACKUP-SECRET');
    if (forgotten) return null;
    return const BackupPreferences(
      url: 'https://dav.example.invalid/folder/',
      username: 'fixture',
      hasPassword: true,
      includesCredentials: false,
      intervalMinutes: 60,
      enabled: false,
    );
  }

  @override
  Future<void> deleteBackupPreferences({
    required String directory,
    required bool Function() isCurrent,
  }) async {
    expect(isCurrent(), isTrue);
    deletions++;
    forgotten = true;
    failLoad = false;
  }

  @override
  Future<void> testWebdavConnection({
    required String directory,
    required WebDavRequest request,
    required bool Function() isCurrent,
  }) async {
    expect(isCurrent(), isTrue);
    requests.add(request);
  }

  @override
  Future<BackupRestorePreview> previewWebdavBackup({
    required String directory,
    required WebDavRequest request,
    required bool Function() isCurrent,
  }) async {
    expect(isCurrent(), isTrue);
    downloads++;
    return preview;
  }

  @override
  Future<BackupAccountReadiness> restoreSettingsBackup({
    required String directory,
    required BackupRestoreSnapshot snapshot,
    String? passphrase,
    required bool Function() isCurrent,
  }) async {
    expect(isCurrent(), isTrue);
    restored.add(snapshot);
    return (configuredAccountIds:const <String>[],needsSignIn:0);
  }
}

void main() {
  testWidgets(
    'legacy trailing-slash destination keeps its saved password out of the form and request',
    (tester) async {
      final actions = BackupActions();
      await tester.pumpWidget(CupertinoApp(home: BackupPage(actions: actions)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('section-webdav')));await tester.pumpAndSettle();
      expect(
        tester
            .widget<CupertinoTextField>(
              find.byKey(const ValueKey('backup-webdav-password')),
            )
            .controller!
            .text,
        isEmpty,
      );
      final check = find.byKey(const ValueKey('test-webdav-connection'));
      await tester.ensureVisible(check);
      await tester.pump();
      await tester.tap(check);
      await tester.pumpAndSettle();
      expect(actions.requests.single.password, isNull);
      expect(
        actions.requests.single.url,
        'https://dav.example.invalid/folder/',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      actions.dispose();
    },
  );
  testWidgets(
    'restore requires confirmation and consumes the exact preview without another download',
    (tester) async {
      final actions = BackupActions();
      await tester.pumpWidget(CupertinoApp(home: BackupPage(actions: actions)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('section-webdav')));await tester.pumpAndSettle();
      final download = find.byKey(const ValueKey('preview-webdav-backup'));
      await tester.ensureVisible(download);
      await tester.pump();
      await tester.tap(download);
      await tester.pumpAndSettle();
      final restore = find.byKey(const ValueKey('restore-previewed-backup'));
      await tester.ensureVisible(restore);
      await tester.pump();
      await tester.tap(restore);
      await tester.pumpAndSettle();
      expect(actions.restored, isEmpty);
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Cancel'));
      await tester.pumpAndSettle();
      expect(actions.restored, isEmpty);
      await tester.tap(restore);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Confirm'));
      await tester.pumpAndSettle();
      expect(actions.downloads, 1);
      expect(
        identical(actions.restored.single, actions.preview.snapshot),
        isTrue,
      );
      expect(
        find.byKey(const ValueKey('restore-previewed-backup')),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      actions.dispose();
    },
  );
  testWidgets('private load failures are replaced by a fixed status', (
    tester,
  ) async {
    final actions = BackupActions()..failLoad = true;
    await tester.pumpWidget(CupertinoApp(home: BackupPage(actions: actions)));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Could not read backup settings'),
      findsOneWidget,
    );
    expect(find.textContaining('HIDDEN-BACKUP-SECRET'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    actions.dispose();
  });
  testWidgets(
    'unreadable saved settings can be explicitly forgotten without opening a provider connection',
    (tester) async {
      final actions = BackupActions()..failLoad = true;
      await tester.pumpWidget(CupertinoApp(home: BackupPage(actions: actions)));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('forget-unreadable-backup-preferences')),
      );
      await tester.pumpAndSettle();
      expect(actions.deletions, 0);
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Confirm'));
      await tester.pumpAndSettle();
      expect(actions.deletions, 1);
      await tester.tap(find.byKey(const ValueKey('section-webdav')));await tester.pumpAndSettle();
      expect(actions.requests, isEmpty);
      expect(
        tester
            .widget<CupertinoTextField>(
              find.byKey(const ValueKey('backup-webdav-url')),
            )
            .controller!
            .text,
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      actions.dispose();
    },
  );
}
