import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/meeting_invitation_card.dart';
import 'package:pebble/meeting_invitation_page.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';

import 'meeting_invitation_test.dart' show invitation;
import 'support/reader_fixture.dart';

void main() {
  testWidgets(
    'cached preview keeps named zones and only opens details on request',
    (tester) async {
      var reads = 0;
      var opens = 0;
      await tester.pumpWidget(
        CupertinoApp(
          home: MeetingInvitationCard(
            directory: '/fixture',
            accountId: 'work',
            folderId: 'inbox',
            messageId: 'message',
            isCurrent: () => true,
            onDetails: () => opens++,
            loadCached:
                ({
                  required profileDir,
                  required accountId,
                  required folderId,
                  required messageId,
                }) async {
                  expect(
                    (profileDir, accountId, folderId, messageId),
                    ('/fixture', 'work', 'inbox', 'message'),
                  );
                  reads++;
                  return invitation;
                },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(reads, 1);
      expect(opens, 0);
      expect(find.text('Fixture meeting'), findsOneWidget);
      expect(find.textContaining('Singapore Standard Time'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('inline-invitation-details')));
      expect(opens, 1);
    },
  );

  testWidgets('late cached results cannot cross a replacement scope', (
    tester,
  ) async {
    final old = Completer<MeetingInvitation?>();
    var valid = true;
    Future<MeetingInvitation?> load({
      required String profileDir,
      required String accountId,
      required String? folderId,
      required String messageId,
    }) => messageId == 'old' ? old.future : Future.value(null);
    Widget page(String id) => CupertinoApp(
      home: MeetingInvitationCard(
        directory: '/fixture',
        accountId: 'work',
        folderId: 'inbox',
        messageId: id,
        isCurrent: () => valid,
        onDetails: () => fail('revoked preview dispatched'),
        loadCached: load,
      ),
    );
    await tester.pumpWidget(page('old'));
    await tester.pumpWidget(page('new'));
    old.complete(invitation);
    await tester.pumpAndSettle();
    expect(find.text('Fixture meeting'), findsNothing);
    valid = false;
    await tester.tap(find.byKey(const ValueKey('inline-invitation-details')));
    await tester.pumpWidget(page('new'));
    expect(
      find.byKey(const ValueKey('inline-meeting-invitation')),
      findsNothing,
    );
  });

  testWidgets(
    'reader presents the scoped inline card only for calendar attachments',
    (tester) async {
      var reads = 0;
      final calendars = [
        const MessageAttachment(
          id: 'ics',
          filename: 'invite.ICS',
          mimeType: 'application/octet-stream',
          size: 40,
          isInline: false,
        ),
      ];
      Future<MeetingInvitation?> load({
        required String profileDir,
        required String accountId,
        required String? folderId,
        required String messageId,
      }) async {
        reads++;
        return invitation;
      }

      Future<MessageDetail?> detail({
        required String accountId,
        String? folderId,
        required String messageId,
        required MessagePrivacyMode privacyMode,
      }) async => readerDetail(
        accountId: accountId,
        folderId: folderId,
        id: messageId,
        attachments: calendars,
      );
      await tester.pumpWidget(
        CupertinoApp(
          home: MessageDetailPage(
            accountId: 'work',
            folderId: 'inbox',
            messageId: 'message',
            profileDirectory: '/fixture',
            loadMessageDetail: detail,
            loadCachedInvitation: load,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(reads, 1);
      expect(find.text('Fixture meeting'), findsOneWidget);
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('inline-invitation-details')),
            )
            .onPressed,
        isNull,
      );
    },
  );

  test('all-day calendar dates keep their original calendar day', () {
    expect(
      formatInvitationTime(
        const InvitationTime(
          local: '2026-12-04',
          dateOnly: true,
          utcEpoch: 1796342400,
        ),
        false,
      ),
      '2026-12-04',
    );
  });
}
