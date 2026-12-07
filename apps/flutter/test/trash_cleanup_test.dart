import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/trash_cleanup_page.dart';

class Snapshot extends Fake implements TrashCleanupSnapshot {}

class Preview extends Fake implements TrashCleanupPreview {
  @override
  String get accountId => 'account';
  @override
  String get folderId => 'trash';
  @override
  int get messageCount => 2;
  @override
  final TrashCleanupSnapshot snapshot = Snapshot();
}

class TrashActions extends ProfileMailActions {
  final preview = Preview();
  var clears = 0;
  @override
  bool get authorized => true;
  @override
  Future<TrashCleanupPreview> prepareEmptyTrash({
    required String directory,
    required String accountId,
    required String expectedEmail,
    required bool Function() isCurrent,
  }) async => preview;
  @override
  Future<TrashCleanupResult> emptyTrash({
    required String directory,
    required TrashCleanupSnapshot snapshot,
    required bool Function() isCurrent,
  }) async {
    expect(identical(snapshot, preview.snapshot), isTrue);
    expect(isCurrent(), isTrue);
    clears++;
    return const TrashCleanupResult(
      deleted: 1,
      queued: 1,
      failed: 0,
      skipped: 0,
      unreadCount: 0,
    );
  }
}

void main() {
  testWidgets(
    'only explicit permanent-delete confirmation submits the original snapshot',
    (tester) async {
      final current = ValueNotifier(true);
      final actions = TrashActions();
      await tester.pumpWidget(
        CupertinoApp(
          home: TrashCleanupPage(
            directory: '/fixture',
            account: const AccountSummary(
              id: 'account',
              email: 'fixture@example.invalid',
              displayName: 'Fixture',
              provider: 'imap',
            ),
            actions: actions,
            current: current,
            isCurrent: () => true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final button = find.byKey(const ValueKey('confirm-empty-trash'));
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(actions.clears, 0);
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Cancel'));
      await tester.pumpAndSettle();
      expect(actions.clears, 0);
      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CupertinoDialogAction, 'Delete permanently'),
      );
      await tester.pumpAndSettle();
      expect(actions.clears, 1);
      expect(
        find.textContaining('Deleted 1; queued 1; failed 0'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('confirm-empty-trash')), findsNothing);
      current.value = false;
      await tester.pump();
      expect(find.text('fixture@example.invalid'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      actions.dispose();
      current.dispose();
    },
  );
}
