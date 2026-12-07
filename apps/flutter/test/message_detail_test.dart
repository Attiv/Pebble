import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/rust_api.dart';

import 'support/reader_fixture.dart';

Future<void> pumpReader(
  WidgetTester tester,
  LoadMessageDetail load, {
  String accountId = 'work',
  String? folderId,
  String messageId = 'message',
}) async {
  await tester.pumpWidget(
    CupertinoApp(
      home: MessageDetailPage(
        accountId: accountId,
        folderId: folderId,
        messageId: messageId,
        loadMessageDetail: load,
      ),
    ),
  );
  await tester.pump();
}

Future<void> pumpMailbox(WidgetTester tester, LoadMessageDetail load) async {
  tester.view.physicalSize = const Size(390, 1200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    PebbleApp(
      loadAccounts: () async => [readerAccount],
      loadFolders: (accountId) async => [
        FolderSummary(id: 'archive', accountId: accountId, name: 'Archive'),
      ],
      loadMessages: ({accountId, folderId, required offset}) async =>
          const MessagePage(messages: [readerPreview], hasMore: false),
      loadMessageDetail: load,
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('unified inbox opens the row account and returns to the list', (
    tester,
  ) async {
    final calls = <(String, String?, String)>[];
    await pumpMailbox(tester, ({
      required accountId,
      folderId,
      required messageId,
      required privacyMode,
    }) async {
      calls.add((accountId, folderId, messageId));
      return readerDetail();
    });
    await tester.tap(find.byKey(const ValueKey('message-message')));
    await tester.pumpAndSettle();
    expect(calls, [('work', null, 'message')]);
    expect(find.byType(MessageDetailPage), findsOneWidget);
    expect(find.textContaining('To: Reader'), findsOneWidget);
    expect(find.textContaining('Cc: copy@example.invalid'), findsOneWidget);
    expect(find.textContaining('Project plan.pdf'), findsOneWidget);
    expect(
      find.textContaining('Remote images need permission'),
      findsOneWidget,
    );
    expect(
      find.textContaining('A secure message reader is not available'),
      findsOneWidget,
    );
    await tester.tap(find.byType(CupertinoNavigationBarBackButton));
    await tester.pumpAndSettle();
    expect(find.byType(MessageDetailPage), findsNothing);
    expect(find.text('Read the update'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'reader keeps folder scope and mailbox selection across resizing',
    (tester) async {
      final calls = <(String, String?)>[];
      await pumpMailbox(tester, ({
        required accountId,
        folderId,
        required messageId,
        required privacyMode,
      }) async {
        calls.add((accountId, folderId));
        return readerDetail(folderId: folderId);
      });
      await tester.tap(find.byKey(const ValueKey('account-work')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('choose-folder')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('folder-archive')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('message-message')));
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(1200, 900);
      await tester.pumpAndSettle();
      expect(find.byType(MessageDetailPage), findsOneWidget);
      expect(calls, [('work', 'archive')]);
      await tester.tap(find.byType(CupertinoNavigationBarBackButton));
      await tester.pumpAndSettle();
      expect(find.text('Folders: Archive'), findsOneWidget);
      expect(find.text('Read the update'), findsOneWidget);
    },
  );

  testWidgets('loading, redacted errors and retry use the same context', (
    tester,
  ) async {
    final pending = Completer<MessageDetail?>();
    var attempts = 0;
    await pumpReader(tester, ({
      required accountId,
      folderId,
      required messageId,
      required privacyMode,
    }) {
      if (attempts++ == 0) return pending.future;
      return Future.value(readerDetail());
    });
    expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
    pending.completeError(StateError('/private/profile/secret.db'));
    await tester.pumpAndSettle();
    expect(find.text('Message unavailable'), findsOneWidget);
    expect(find.textContaining('secret.db'), findsNothing);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('Project update'), findsOneWidget);
    expect(attempts, 2);
  });

  testWidgets('missing or deleted message has a separate unavailable state', (
    tester,
  ) async {
    await pumpReader(
      tester,
      ({
        required accountId,
        folderId,
        required messageId,
        required privacyMode,
      }) async => null,
    );
    await tester.pumpAndSettle();
    expect(find.text('Message no longer available'), findsOneWidget);
    expect(find.text('Project update'), findsNothing);
  });

  for (final (label, wrongDetail) in [
    ('account', readerDetail(accountId: 'personal')),
    ('folder', readerDetail(folderId: 'other')),
    ('message', readerDetail(id: 'other')),
  ]) {
    testWidgets('mismatched $label detail is never displayed', (tester) async {
      await pumpReader(
        tester,
        ({
          required accountId,
          folderId,
          required messageId,
          required privacyMode,
        }) async => wrongDetail,
      );
      await tester.pumpAndSettle();
      expect(find.text('Message unavailable'), findsOneWidget);
      expect(find.textContaining('team@example.invalid'), findsNothing);
    });
  }

  testWidgets('late response cannot replace a newer message', (tester) async {
    final old = Completer<MessageDetail?>();
    Future<MessageDetail?> load({
      required String accountId,
      String? folderId,
      required String messageId,
      required MessagePrivacyMode privacyMode,
    }) => messageId == 'message'
        ? old.future
        : Future.value(readerDetail(id: 'new', subject: 'New message'));
    await pumpReader(tester, load);
    await pumpReader(tester, load, messageId: 'new');
    await tester.pumpAndSettle();
    old.complete(readerDetail());
    await tester.pumpAndSettle();
    expect(find.text('New message'), findsOneWidget);
    expect(find.text('Project update'), findsNothing);
  });

  testWidgets('closing a pending reader ignores the completed response', (
    tester,
  ) async {
    final pending = Completer<MessageDetail?>();
    await pumpMailbox(
      tester,
      ({
        required accountId,
        folderId,
        required messageId,
        required privacyMode,
      }) => pending.future,
    );
    await tester.tap(find.byKey(const ValueKey('message-message')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byType(CupertinoNavigationBarBackButton));
    await tester.pumpAndSettle();
    pending.complete(readerDetail());
    await tester.pumpAndSettle();
    expect(find.byType(MessageDetailPage), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'privacy summary lists blocked trackers without enabling remote content',
    (tester) async {
      await pumpReader(
        tester,
        ({
          required accountId,
          folderId,
          required messageId,
          required privacyMode,
        }) async => readerDetail(),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('message-privacy')));
      await tester.tap(find.byKey(const ValueKey('message-privacy')));
      await tester.pumpAndSettle();
      expect(find.text('tracker.example.invalid · pixel'), findsOneWidget);
      expect(
        find.textContaining('including images from trusted senders'),
        findsOneWidget,
      );
      expect(find.text('Load images once'), findsNothing);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoAlertDialog), findsNothing);
    },
  );

  testWidgets(
    'reader header fits narrow screens with maximum text and dark mode',
    (tester) async {
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 3.2;
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      await pumpReader(
        tester,
        ({
          required accountId,
          folderId,
          required messageId,
          required privacyMode,
        }) async => readerDetail(
          subject: 'A long message subject with space to wrap correctly',
        ),
      );
      await tester.pumpAndSettle();
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -1800));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  for (final change in ['account', 'folder', 'message', 'loader']) {
    testWidgets('recipient disclosure resets when $change changes', (
      tester,
    ) async {
      Future<MessageDetail?> load({
        required String accountId,
        String? folderId,
        required String messageId,
        required MessagePrivacyMode privacyMode,
      }) async => readerDetail(
        id: messageId,
        accountId: accountId,
        folderId: folderId,
        toList: List.generate(
          4,
          (index) => EmailRecipient(address: 'reader$index@example.invalid'),
        ),
      );
      await pumpReader(tester, load);
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('message-toggle-recipients'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.text('Show fewer recipients'), findsOneWidget);
      await pumpReader(
        tester,
        change == 'loader'
            ? ({
                required accountId,
                folderId,
                required messageId,
                required privacyMode,
              }) => load(
                accountId: accountId,
                folderId: folderId,
                messageId: messageId,
                privacyMode: privacyMode,
              )
            : load,
        accountId: change == 'account' ? 'personal' : 'work',
        folderId: change == 'folder' ? 'archive' : null,
        messageId: change == 'message' ? 'new' : 'message',
      );
      await tester.pumpAndSettle();
      expect(find.text('Show 2 more recipients'), findsOneWidget);
      expect(find.text('Show fewer recipients'), findsNothing);
      expect(find.textContaining('reader3@example.invalid'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
