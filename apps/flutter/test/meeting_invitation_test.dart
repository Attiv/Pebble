import 'dart:async';
import 'dart:typed_data';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/meeting_invitation_page.dart';
import 'package:pebble/rust_api.dart';

const invitation = MeetingInvitation(
  attachmentId: 'calendar',
  summary: 'Fixture meeting',
  start: InvitationTime(
    local: '2026-12-02T10:00:00',
    tzid: 'Singapore Standard Time',
    dateOnly: false,
  ),
  allDay: false,
  cancelled: false,
  recurring: true,
);

void main() {
  testWidgets(
    'cached invitation preserves named timezones and blocks cancelled handoff',
    (tester) async {
      final current = ValueNotifier(true);
      final actions = ProfileMailActions();
      var handedOff = false;
      await tester.pumpWidget(
        CupertinoApp(
          home: MeetingInvitationPage(
            directory: '/fixture',
            accountId: 'account',
            folderId: 'inbox',
            messageId: 'message',
            actions: actions,
            current: current,
            isCurrent: () => true,
            loadDirectory: () async => '/fixture',
            loadCached:
                ({
                  required profileDir,
                  required accountId,
                  required folderId,
                  required messageId,
                }) async => const MeetingInvitation(
                  attachmentId: 'calendar',
                  summary: 'Cancelled fixture',
                  start: InvitationTime(
                    local: '2026-12-02T10:00:00',
                    tzid: 'Singapore Standard Time',
                    dateOnly: false,
                  ),
                  allDay: false,
                  cancelled: true,
                  recurring: true,
                ),
            handoff: (_, {required isCurrent}) async {
              handedOff = true;
              return true;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Singapore Standard Time'), findsOneWidget);
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('open-calendar-invitation')),
            )
            .onPressed,
        isNull,
      );
      expect(handedOff, isFalse);
      current.value = false;
      await tester.pump();
      expect(find.text('Cancelled fixture'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      actions.dispose();
      current.dispose();
    },
  );

  testWidgets('scope revocation after confirmation prevents system handoff', (
    tester,
  ) async {
    final current = ValueNotifier(true);
    final actions = ProfileMailActions();
    final pending = Completer<AttachmentExport>();
    var handedOff = false;
    await tester.pumpWidget(
      CupertinoApp(
        home: MeetingInvitationPage(
          directory: '/fixture',
          accountId: 'account',
          folderId: 'inbox',
          messageId: 'message',
          actions: actions,
          current: current,
          isCurrent: () => true,
          loadDirectory: () async => '/fixture',
          loadCached: ({
            required profileDir,
            required accountId,
            required folderId,
            required messageId,
          }) async => invitation,
          readCached: ({
            required profileDir,
            required accountId,
            required folderId,
            required messageId,
          }) => pending.future,
          handoff: (_, {required isCurrent}) async {
            handedOff = true;
            return true;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    final open = find.byKey(const ValueKey('open-calendar-invitation'));
    await tester.ensureVisible(open);
    await tester.tap(open);
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CupertinoDialogAction, 'Open calendar app'),
    );
    await tester.pump();
    current.value = false;
    pending.complete(
      AttachmentExport(
        filename: 'invitation.ics',
        bytes: Uint8List.fromList([1, 2, 3]),
      ),
    );
    await tester.pumpAndSettle();
    expect(handedOff, isFalse);
    expect(find.text('Fixture meeting'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    actions.dispose();
    current.dispose();
  });
}
