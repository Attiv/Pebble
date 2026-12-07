import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/compose_page.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/mailto_intake.dart';
import 'package:pebble/main.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';

import 'mailbox_test.dart' as fixture;

class _Actions extends ProfileMailActions {
  bool enabled = true;
  int authorizations = 0;
  int sends = 0;

  @override
  bool get authorized => enabled;

  @override
  Future<bool> authorize({String? expectedDirectory, bool restoreOnly = false, bool autoStartSync = false}) async {
    if (restoreOnly) return enabled;
    authorizations++;
    return enabled;
  }

  @override
  Future<SavedEmailSignature> getEmailSignature({
    required String directory,
    required String accountId,
    required bool Function() isCurrent,
  }) async => const SavedEmailSignature(bodyText: '');

  @override
  Future<DeliveryStatus> sendCompose({
    required String directory,
    required String accountId,
    required ComposeRequest request,
    required bool Function() isCurrent,
  }) async {
    sends++;
    return DeliveryStatus.sent;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.vitta.pebble/mailto');
  const link =
      'mailto:alice+tag@example.invalid?subject=Mail%20link&body=Literal%20%3Cb%3Etext%3C%2Fb%3E';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var native = <Object?>[];

  setUp(() {
    native = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'takePendingMailtoUrls');
      final values = native;
      native = [];
      return values;
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> signal(WidgetTester tester) async {
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('pendingMailto'),
      ),
      (_) {},
    );
    await tester.pump();
  }

  test('startup input is bounded, deduplicated and parsed through the reader boundary', () {
    final intake = MailtoIntake(
      initialUrls: [
        'https://example.invalid',
        'mailto:alice@example.invalid?subject=%0ABcc%3Ainjected',
        link,
        link,
      ],
    );
    addTearDown(intake.dispose);
    expect(intake.pendingCount, 1);
    expect(intake.first!.draft.to, ['alice+tag@example.invalid']);
    expect(intake.first!.draft.bodyText, 'Literal <b>text</b>');
    expect(intake.first!.draft.attachments, isEmpty);
    final bounded = MailtoIntake(
      initialUrls: [
        for (var i = 0; i < 30; i++) 'mailto:person$i@example.invalid',
      ],
    );
    addTearDown(bounded.dispose);
    expect(bounded.pendingCount, 16);
  });

  testWidgets(
    'native cold intake and warm signals validate and deduplicate before review',
    (tester) async {
      final intake = MailtoIntake();
      addTearDown(intake.dispose);
      native = [
        link,
        link,
        42,
        'mailto:team@example.invalid?attach=file%3A%2F%2Fprivate',
      ];
      intake.start();
      await tester.pump();
      expect(intake.pendingCount, 2);
      native = [link, 'mailto:later@example.invalid'];
      await signal(tester);
      expect(intake.pendingCount, 3);
      final first = intake.first!;
      intake.dismiss(first);
      expect(intake.contains(first), isFalse);
      expect(intake.first!.draft.attachments, isEmpty);
    },
  );

  testWidgets(
    'a warm signal during a pending native read triggers another drain',
    (tester) async {
      final first = Completer<List<String>>();
      var reads = 0;
      messenger.setMockMethodCallHandler(channel, (_) async {
        reads++;
        return reads == 1 ? first.future : ['mailto:later@example.invalid'];
      });
      final intake = MailtoIntake();
      addTearDown(intake.dispose);
      intake.start();
      await tester.pump();
      await signal(tester);
      first.complete([link]);
      await tester.pump();
      expect(reads, 2);
      expect(intake.pendingCount, 2);
    },
  );

  testWidgets('a profile reset rejects an outstanding old intake completion', (
    tester,
  ) async {
    final first = Completer<List<String>>();
    messenger.setMockMethodCallHandler(channel, (_) => first.future);
    final intake = MailtoIntake(initialUrls: [link]);
    addTearDown(intake.dispose);
    intake.start();
    await tester.pump();
    intake.clear();
    first.complete(['mailto:old-profile@example.invalid']);
    await tester.pump();
    expect(intake.pendingCount, 0);
    expect(intake.failed, isFalse);
  });

  testWidgets(
    'redacted intake failure preserves existing input and supports retry',
    (tester) async {
      messenger.setMockMethodCallHandler(channel, (_) async {
        throw PlatformException(
          code: 'unavailable',
          message: 'PRIVATE_NATIVE_DIAGNOSTICS',
        );
      });
      final intake = MailtoIntake(initialUrls: [link]);
      addTearDown(intake.dispose);
      intake.start();
      await tester.pump();
      expect(intake.failed, isTrue);
      expect(intake.pendingCount, 1);
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => ['mailto:retry@example.invalid'],
      );
      await intake.refresh();
      expect(intake.failed, isFalse);
      expect(intake.pendingCount, 2);
    },
  );

  testWidgets('startup arguments remain available without a native channel', (
    tester,
  ) async {
    messenger.setMockMethodCallHandler(channel, null);
    final intake = MailtoIntake(initialUrls: [link]);
    addTearDown(intake.dispose);
    intake.start();
    await tester.pump();
    expect(intake.failed, isFalse);
    expect(intake.pendingCount, 1);
  });

  final review = find.byKey(const ValueKey('review-pending-mailto'));
  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  PebbleApp app(MailtoIntake intake, _Actions actions, LoadSyncAccounts load) =>
      PebbleApp(
        locale: const Locale('en'),
        mailtoIntake: intake,
        syncActions: actions,
        loadSyncAccounts: load,
        loadAccounts: fixture.accounts,
        loadFolders: fixture.folders,
        loadMessages: fixture.messages,
        loadBoard: fixture.emptyBoard,
      );

  Future<void> show(
    WidgetTester tester,
    MailtoIntake intake,
    _Actions actions,
  ) async {
    tester.view.physicalSize = const Size(390, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      intake.dispose();
      actions.dispose();
    });
    await tester.pumpWidget(
      app(
        intake,
        actions,
        () async => (
          directory: '/fixture/work',
          accounts: [fixture.work, fixture.personal],
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'a link waits for review and sender selection before opening an unsent draft',
    (tester) async {
      final intake = MailtoIntake(initialUrls: [link]);
      final actions = _Actions();
      await show(tester, intake, actions);
      expect(find.byType(ComposePage), findsNothing);
      expect(find.textContaining('alice+tag'), findsNothing);
      await tap(tester, review);
      expect(find.text('Choose sending account'), findsOneWidget);
      await tap(
        tester,
        find.widgetWithText(CupertinoActionSheetAction, fixture.personal.email),
      );
      final page = tester.widget<ComposePage>(find.byType(ComposePage));
      expect(page.account.id, fixture.personal.id);
      expect(page.initial.to, ['alice+tag@example.invalid']);
      expect(page.initial.subject, 'Mail link');
      expect(actions.sends, 0);
      expect(intake.pendingCount, 1);
      final element = tester.element(find.byType(ComposePage));
      Navigator.of(element).removeRoute(ModalRoute.of(element)!);
      await tester.pumpAndSettle();
      expect(intake.pendingCount, 0);
    },
  );

  testWidgets('cancelling or denying editing preserves the waiting link', (
    tester,
  ) async {
    final intake = MailtoIntake(initialUrls: [link]);
    final actions = _Actions()..enabled = false;
    await show(tester, intake, actions);
    await tap(tester, review);
    await tap(
      tester,
      find.widgetWithText(CupertinoActionSheetAction, 'Cancel'),
    );
    expect(intake.pendingCount, 1);
    await tap(tester, review);
    await tap(
      tester,
      find.widgetWithText(CupertinoActionSheetAction, fixture.work.email),
    );
    await tap(tester, find.widgetWithText(CupertinoDialogAction, 'Cancel'));
    expect(actions.authorizations, 0);
    expect(intake.pendingCount, 1);
    await tap(tester, review);
    await tap(
      tester,
      find.widgetWithText(CupertinoActionSheetAction, fixture.work.email),
    );
    await tap(
      tester,
      find.widgetWithText(CupertinoDialogAction, 'Allow editing'),
    );
    expect(actions.authorizations, 1);
    expect(intake.pendingCount, 1);
    expect(find.byType(ComposePage), findsNothing);
  });

  testWidgets('another native link never replaces the current composer input', (
    tester,
  ) async {
    final intake = MailtoIntake(initialUrls: [link]);
    final actions = _Actions();
    await show(tester, intake, actions);
    await tap(tester, review);
    await tap(
      tester,
      find.widgetWithText(CupertinoActionSheetAction, fixture.work.email),
    );
    final body = find.byKey(const ValueKey('compose-body'));
    await tester.ensureVisible(body);
    await tester.enterText(body, 'Keep this unsaved draft');
    native = ['mailto:next@example.invalid?subject=Other'];
    await signal(tester);
    await tester.pumpAndSettle();
    expect(find.byType(ComposePage), findsOneWidget);
    expect(
      tester.widget<CupertinoTextField>(body).controller!.text,
      'Keep this unsaved draft',
    );
    expect(
      tester.widget<ComposePage>(find.byType(ComposePage)).initial.subject,
      'Mail link',
    );
    expect(intake.pendingCount, 2);
    expect(actions.sends, 0);
  });

  testWidgets('profile replacement invalidates an open sender picker', (
    tester,
  ) async {
    final intake = MailtoIntake(initialUrls: [link]);
    final actions = _Actions();
    await show(tester, intake, actions);
    await tap(tester, review);
    await tester.pumpWidget(
      app(
        intake,
        actions,
        () async => (
          directory: '/fixture/other',
          accounts: [fixture.work, fixture.personal],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tap(
      tester,
      find.widgetWithText(CupertinoActionSheetAction, fixture.work.email),
    );
    expect(actions.authorizations, 0);
    expect(find.byType(ComposePage), findsNothing);
    expect(intake.pendingCount, 0);
  });
}
