import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mailbox_page.dart';
import 'package:pebble/rust_api.dart';

import 'mailbox_test.dart' as fixture;

const project = MailLabel(
  id: 'project',
  name: 'Project',
  color: '#808080',
  isSystem: false,
);
const system = MailLabel(
  id: 'system',
  name: 'System marker',
  color: '#808080',
  isSystem: true,
);
const lateLabel = MailLabel(
  id: 'late',
  name: 'Late mutation',
  color: '#808080',
  isSystem: false,
);

MessageLabels metadata(
  String id,
  String account,
  List<MailLabel> labels, {
  String? folder,
}) => MessageLabels(
  accountId: account,
  folderId: folder,
  messageId: id,
  labels: labels,
);

Future<MessagePage> messages({
  String? accountId,
  String? folderId,
  required int offset,
}) async => const MessagePage(
  messages: [fixture.first, fixture.second],
  hasMore: false,
);

Future<MessagePage> saved({
  required String? accountId,
  required int offset,
}) async => fixture.emptyPage;

Widget page({
  required LoadMessageLabels load,
  String directory = '/fixture/one',
  String? accountId,
  MailboxView view = MailboxView.folders,
  LoadMessages loadMessages = messages,
  LoadSavedMessages? loadSaved,
  double textScale = 1,
  Locale locale = const Locale('en'),
}) => CupertinoApp(
  theme: const CupertinoThemeData(brightness: Brightness.dark),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context)
        .copyWith(textScaler: TextScaler.linear(textScale)),
    child: child!,
  ),
  home: MailboxPage(
    accounts: const AsyncSnapshot.withData(ConnectionState.done, [
      fixture.work,
      fixture.personal,
    ]),
    selectedAccountId: accountId,
    selectedFolderId: null,
    view: view,
    profileDirectory: directory,
    onSelectAccount: (_) {},
    onSelectFolder: (_) {},
    onSelectView: (_) {},
    onReload: () {},
    loadFolders: fixture.folders,
    loadMessages: loadMessages,
    loadStarredMessages: loadSaved ?? saved,
    loadSnoozedMessages: loadSaved ?? saved,
    onOpenMessage: (_) {},
    loadMessageLabels: load,
    locale: locale,
  ),
);

void main() {
  Future<void> show(
    WidgetTester tester,
    Widget app, {
    double width = 390,
  }) async {
    tester.view.physicalSize = Size(width, 1300);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'visible mail uses immutable scoped batches and plain custom labels',
    (tester) async {
      final labels = <MailLabel>[project, system];
      final calls = <List<MailSelection>>[];
      await show(
        tester,
        page(
          load: ({required directory, required selection}) async {
            expect(directory, '/fixture/one');
            expect(
              () => selection.add(selection.first),
              throwsUnsupportedError,
            );
            calls.add(selection);
            return [
              metadata('first', 'work', labels),
              metadata('second', 'personal', const []),
            ];
          },
        ),
      );
      expect(calls, [
        [
          const MailSelection(accountId: 'work', messageId: 'first'),
          const MailSelection(accountId: 'personal', messageId: 'second'),
        ],
      ]);
      expect(
        find.byKey(const ValueKey('message-labels-first')),
        findsOneWidget,
      );
      expect(find.text('Project'), findsOneWidget);
      expect(find.textContaining('System marker'), findsNothing);
      labels.add(lateLabel);
      await tester.pump();
      expect(find.textContaining('Late mutation'), findsNothing);
    },
  );

  testWidgets(
    'label failures are redacted and retry without hiding readable mail',
    (tester) async {
      var fail = true;
      await show(
        tester,
        page(
          load: ({required directory, required selection}) async {
            if (fail) throw StateError('PRIVATE_DATABASE_PATH');
            return [
              metadata('first', 'work', const [project]),
            ];
          },
        ),
      );
      expect(find.text(fixture.first.subject), findsOneWidget);
      expect(find.textContaining('PRIVATE_DATABASE_PATH'), findsNothing);
      expect(
        find.textContaining('Some labels could not be loaded'),
        findsOneWidget,
      );
      fail = false;
      await tap(tester, find.byKey(const ValueKey('retry-message-labels')));
      expect(
        find.byKey(const ValueKey('message-labels-first')),
        findsOneWidget,
      );
      expect(find.text('Project'), findsOneWidget);
      expect(find.byKey(const ValueKey('retry-message-labels')), findsNothing);
    },
  );

  testWidgets(
    'an obsolete profile completion cannot add labels to the replacement',
    (tester) async {
      final old = Completer<List<MessageLabels>>();
      await show(
        tester,
        page(load: ({required directory, required selection}) => old.future),
      );
      await tester.pumpWidget(
        page(
          directory: '/fixture/two',
          load: ({required directory, required selection}) async => [
            metadata('first', 'work', const [project]),
          ],
        ),
      );
      await tester.pumpAndSettle();
      old.complete([
        metadata('first', 'work', const [lateLabel]),
      ]);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('message-labels-first')),
        findsOneWidget,
      );
      expect(find.text('Project'), findsOneWidget);
      expect(find.textContaining('Late mutation'), findsNothing);
    },
  );

  testWidgets(
    'a later page failure retains earlier labels and retries only failed mail',
    (tester) async {
      var fail = true;
      final calls = <List<String>>[];
      await show(
        tester,
        page(
          loadMessages: ({accountId, folderId, required offset}) async =>
              MessagePage(
                messages: offset == 0 ? [fixture.first] : [fixture.second],
                hasMore: offset == 0,
              ),
          load: ({required directory, required selection}) async {
            calls.add(selection.map((value) => value.messageId).toList());
            if (selection.first.messageId == 'second' && fail) {
              throw StateError('fixture');
            }
            return [
              for (final value in selection)
                metadata(value.messageId, value.accountId, const [
                  project,
                ], folder: value.folderId),
            ];
          },
        ),
      );
      await tap(tester, find.text('Load more'));
      expect(
        find.byKey(const ValueKey('message-labels-first')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('message-labels-second')), findsNothing);
      fail = false;
      await tap(tester, find.byKey(const ValueKey('retry-message-labels')));
      expect(calls, [
        ['first'],
        ['second'],
        ['second'],
      ]);
      expect(
        find.byKey(const ValueKey('message-labels-second')),
        findsOneWidget,
      );
    },
  );

  testWidgets('saved views use each real folder and skip unfiled previews', (
    tester,
  ) async {
    const archived = MessagePreview(
      id: 'archived',
      accountId: 'work',
      readerFolderId: 'archive',
      subject: 'Archived',
      snippet: '',
      fromAddress: 'sender@example.invalid',
      fromName: '',
      dateSeconds: 1,
      isRead: true,
      isStarred: true,
      hasAttachments: false,
    );
    final calls = <List<MailSelection>>[];
    await show(
      tester,
      page(
        accountId: 'work',
        view: MailboxView.starred,
        loadSaved: ({required accountId, required offset}) async =>
            const MessagePage(
              messages: [archived, fixture.first],
              hasMore: false,
            ),
        load: ({required directory, required selection}) async {
          calls.add(selection);
          return [
            metadata('archived', 'work', const [project], folder: 'archive'),
          ];
        },
      ),
    );
    expect(calls, [
      [
        const MailSelection(
          accountId: 'work',
          folderId: 'archive',
          messageId: 'archived',
        ),
      ],
    ]);
    expect(
      find.byKey(const ValueKey('message-labels-archived')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('message-labels-first')), findsNothing);
  });

  for (final fault in ['foreign', 'duplicate']) {
    testWidgets('$fault metadata rejects the entire enrichment response', (
      tester,
    ) async {
      await show(
        tester,
        page(
          load: ({required directory, required selection}) async => [
            metadata('first', 'work', const [project]),
            metadata(
              fault == 'foreign' ? 'outside-selection' : 'first',
              'work',
              const [lateLabel],
            ),
          ],
        ),
      );
      expect(find.text(fixture.first.subject), findsOneWidget);
      expect(
        find.byKey(const ValueKey('message-labels-first')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('retry-message-labels')),
        findsOneWidget,
      );
    });
  }

  testWidgets('plain long labels retain narrow dark large-text layout', (
    tester,
  ) async {
    const label = MailLabel(
      id: 'long',
      name: '<b>项目标签与长名称</b> Project',
      color: '#ffffff',
      isSystem: false,
    );
    await show(
      tester,
      page(
        textScale: 3.2,
        locale: const Locale('zh'),
        load: ({required directory, required selection}) async => [
          metadata('first', 'work', const [label]),
        ],
      ),
      width: 320,
    );
    await tester.ensureVisible(
      find.byKey(const ValueKey('message-labels-first')),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('<b>项目标签与长名称</b>'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
