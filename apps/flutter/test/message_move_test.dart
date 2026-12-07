import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/message_detail_page.dart';
import 'package:pebble/message_move_sheet.dart';
import 'package:pebble/rust_api.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import 'support/reader_fixture.dart';
import 'support/webview_fixture.dart';

void main() {
  late List<(String, String?, String, String)> calls;
  late MoveMessage move;
  late Future<List<FolderSummary>> Function(String) load;
  var grants = 0;
  var loads = 0;
  var detailLoads = 0;
  var authorized = true;
  var grant = true;

  Future<MessageDetail?> detail({
    required String accountId,
    String? folderId,
    required String messageId,
    required MessagePrivacyMode privacyMode,
  }) async {
    detailLoads++;
    return readerDetail(
      accountId: accountId,
      folderId: folderId,
      id: messageId,
    );
  }

  Future<void> pumpReader(
    WidgetTester tester, {
    String account = 'work',
    String? folder = 'source',
    String message = 'message',
    double scale = 1,
    bool dark = false,
    bool chinese = false,
  }) async {
    await tester.pumpWidget(
      CupertinoApp(
        locale: Locale(chinese ? 'zh' : 'en'),
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        supportedLocales: const [Locale('en'), Locale('zh')],
        theme: CupertinoThemeData(
          brightness: dark ? Brightness.dark : Brightness.light,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: MessageDetailPage(
          accountId: account,
          folderId: folder,
          messageId: message,
          loadMessageDetail: detail,
          loadMoveFolders: load,
          moveMessage: move,
          editingAuthorized: () => authorized,
          authorizeEditing: () async {
            grants++;
            return grant;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openPicker(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('message-move')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
  }

  Future<void> choose(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('move-folder-target')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
  }

  setUp(() {
    WebViewPlatform.instance = FakeWebViewPlatform();
    calls = [];
    grants = loads = detailLoads = 0;
    authorized = grant = true;
    load = (account) async {
      loads++;
      return [
        FolderSummary(id: 'source', accountId: account, name: 'Current folder'),
        FolderSummary(
          id: 'target',
          accountId: account,
          name: '<b>Projects</b>',
        ),
        FolderSummary(id: 'target', accountId: account, name: 'Duplicate'),
        const FolderSummary(
          id: 'foreign',
          accountId: 'foreign',
          name: 'Other account',
        ),
        FolderSummary(id: '', accountId: account, name: 'Invalid'),
      ];
    };
    move =
        ({
          required accountId,
          folderId,
          required messageId,
          required targetFolderId,
        }) async {
          calls.add((accountId, folderId, messageId, targetFolderId));
          return const MailLifecycleUpdate(queued: false, unreadCount: 1);
        };
  });

  testWidgets(
    'picker is explicit, scoped, deduplicated, and cancellation never writes',
    (tester) async {
      await pumpReader(tester);
      expect(loads, 0);
      await openPicker(tester);
      expect(loads, 1);
      expect(find.text('<b>Projects</b>'), findsOneWidget);
      expect(find.text('Current folder'), findsNothing);
      expect(find.text('Other account'), findsNothing);
      expect(find.text('Duplicate'), findsNothing);
      expect(find.text('Invalid'), findsNothing);
      expect(calls, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(grants, 0);
      expect(calls, isEmpty);
      expect(detailLoads, 1);
    },
  );

  testWidgets(
    'selection preserves account, folder and message and authorizes once',
    (tester) async {
      authorized = false;
      await pumpReader(tester);
      await openPicker(tester);
      await choose(tester);
      expect(find.text('Allow moving this message?'), findsOneWidget);
      expect(calls, isEmpty);
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(grants, 1);
      expect(calls, [('work', 'source', 'message', 'target')]);
    },
  );

  testWidgets(
    'cancelled confirmation and denied native permission never move',
    (tester) async {
      authorized = false;
      await pumpReader(tester);
      await openPicker(tester);
      await choose(tester);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(grants, 0);
      grant = false;
      await openPicker(tester);
      await choose(tester);
      await tester.tap(find.text('Allow changes'));
      await tester.pumpAndSettle();
      expect(grants, 1);
      expect(calls, isEmpty);
    },
  );

  testWidgets(
    'folder errors are redacted and retry reloads without authorization',
    (tester) async {
      final original = load;
      load = (account) async {
        if (loads++ == 0) throw StateError('/private/profile SECRET_TOKEN');
        return original(account);
      };
      await pumpReader(tester);
      await openPicker(tester);
      expect(find.textContaining('SECRET_TOKEN'), findsNothing);
      expect(find.byKey(const ValueKey('retry-move-folders')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('retry-move-folders')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const ValueKey('move-folder-target')), findsOneWidget);
      expect(grants, 0);
      expect(calls, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'empty destinations show an explanation and permit cancellation',
    (tester) async {
      load = (_) async => [];
      await pumpReader(tester);
      await openPicker(tester);
      expect(
        find.text('No other folders are available in this account.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
    },
  );

  testWidgets('loading permits cancellation and late failures do not escape', (
    tester,
  ) async {
    final pending = Completer<List<FolderSummary>>();
    load = (_) => pending.future;
    await pumpReader(tester);
    await openPicker(tester);
    expect(find.byType(MessageMoveSheet), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    pending.completeError(StateError('SECRET_TOKEN'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(calls, isEmpty);
  });

  testWidgets(
    'queued moves retain the reader and prevent duplicate move submissions',
    (tester) async {
      move =
          ({
            required accountId,
            folderId,
            required messageId,
            required targetFolderId,
          }) async {
            calls.add((accountId, folderId, messageId, targetFolderId));
            return const MailLifecycleUpdate(queued: true, unreadCount: 1);
          };
      await pumpReader(tester);
      await openPicker(tester);
      await choose(tester);
      expect(find.byType(MessageDetailPage), findsOneWidget);
      expect(find.textContaining('Move is queued'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('message-move')));
      await tester.pumpAndSettle();
      expect(calls, hasLength(1));
      expect(find.byType(MessageMoveSheet), findsNothing);
    },
  );

  testWidgets('move errors are redacted and a new selection can retry', (
    tester,
  ) async {
    move =
        ({
          required accountId,
          folderId,
          required messageId,
          required targetFolderId,
        }) async {
          calls.add((accountId, folderId, messageId, targetFolderId));
          if (calls.length == 1) {
            throw StateError('/private/profile SECRET_TOKEN');
          }
          return const MailLifecycleUpdate(queued: true, unreadCount: 1);
        };
    await pumpReader(tester);
    await openPicker(tester);
    await choose(tester);
    expect(find.textContaining('Could not move.'), findsOneWidget);
    expect(find.textContaining('SECRET_TOKEN'), findsNothing);
    await openPicker(tester);
    await choose(tester);
    expect(calls, hasLength(2));
    expect(find.textContaining('Move is queued'), findsOneWidget);
  });

  testWidgets('in-flight moves disable every competing mail action', (
    tester,
  ) async {
    final pending = Completer<MailLifecycleUpdate>();
    move =
        ({
          required accountId,
          folderId,
          required messageId,
          required targetFolderId,
        }) {
          calls.add((accountId, folderId, messageId, targetFolderId));
          return pending.future;
        };
    await pumpReader(tester);
    await openPicker(tester);
    await choose(tester);
    for (final key in [
      'message-move',
      'message-toggle-read',
      'message-toggle-star',
      'message-archive',
      'message-delete',
    ]) {
      expect(
        tester.widget<CupertinoButton>(find.byKey(ValueKey(key))).onPressed,
        isNull,
      );
    }
    pending.complete(const MailLifecycleUpdate(queued: true, unreadCount: 1));
    await tester.pumpAndSettle();
    expect(calls, hasLength(1));
  });

  testWidgets(
    'a replaced reader invalidates the picker and prevents stale dispatch',
    (tester) async {
      await pumpReader(tester);
      await openPicker(tester);
      await pumpReader(
        tester,
        account: 'other',
        folder: 'other-source',
        message: 'other-message',
      );
      expect(find.text('<b>Projects</b>'), findsNothing);
      expect(
        find.text('The message changed. Close and choose again.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
    },
  );

  testWidgets(
    'a stale completion cannot show queued status in a replacement reader',
    (tester) async {
      final pending = Completer<MailLifecycleUpdate>();
      move = ({
        required accountId,
        folderId,
        required messageId,
        required targetFolderId,
      }) => pending.future;
      await pumpReader(tester);
      await openPicker(tester);
      await choose(tester);
      await pumpReader(tester, message: 'replacement');
      pending.complete(const MailLifecycleUpdate(queued: true, unreadCount: 1));
      await tester.pumpAndSettle();
      expect(find.textContaining('Move is queued'), findsNothing);
      expect(
        tester
            .widget<CupertinoButton>(find.byKey(const ValueKey('message-move')))
            .onPressed,
        isNotNull,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'narrow dark Chinese picker scrolls long destinations at maximum text size',
    (tester) async {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      load = (account) async => [
        for (var i = 0; i < 15; i++)
          FolderSummary(
            id: 'target-$i',
            accountId: account,
            name: '项目归档与跨团队沟通文件夹 $i',
          ),
      ];
      await pumpReader(tester, scale: 3.2, dark: true, chinese: true);
      await openPicker(tester);
      expect(
        tester.getSize(find.byType(MessageMoveSheet)).width,
        lessThanOrEqualTo(320),
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('move-folder-target-14')),
      );
      await tester.tap(find.byKey(const ValueKey('move-folder-target-14')));
      await tester.pumpAndSettle();
      expect(calls, [('work', 'source', 'message', 'target-14')]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('wide picker stays within the existing 600-point sheet width', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1360, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpReader(tester);
    await openPicker(tester);
    expect(
      tester.getSize(find.byType(MessageMoveSheet)).width,
      lessThanOrEqualTo(600),
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
