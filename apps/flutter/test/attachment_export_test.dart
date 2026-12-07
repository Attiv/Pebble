import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/attachment_export.dart';
import 'package:pebble/message_attachments.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';
import 'support/profile_fixture.dart';

import 'support/reader_fixture.dart';


Future<void> pumpAttachments(
  WidgetTester tester,
  ExportAttachment save, {
  ExportAttachment? share,
  ExportAttachment? open,
  MessageDetail? detail,
  bool canSave = true,
  bool canShare = true,
  bool canOpen = false,
  bool chinese = false,
}) => tester.pumpWidget(
  CupertinoApp(
    home: CupertinoPageScaffold(
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: MessageAttachments(
            detail: detail ?? readerDetail(folderId: 'archive'),
            chinese: chinese,
            saveAttachment: save,
            shareAttachment: share ?? save,
            canSave: canSave,
            canShare: canShare,
            openAttachment: open,
            canOpen: canOpen,
          ),
        ),
      ),
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(attachmentExportChannel, null);
  });

  test(
    'system export carries only a safe name, bytes and protected profile',
    () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(attachmentExportChannel, (call) async {
            calls.add(call);
            return true;
          });
      final bytes = Uint8List.fromList([1, 2, 3]);
      expect(
        await exportAttachmentToSystem(
          AttachmentExport(filename: 'report.pdf', bytes: bytes),
          profileDirectory: '/synthetic/profile',
        ),
        isTrue,
      );
      expect(calls.single.method, 'saveAttachment');
      expect(calls.single.arguments, {
        'filename': 'report.pdf',
        'bytes': bytes,
        'profileDirectory': '/synthetic/profile',
      });
    },
  );

  test(
    'system cancellation and oversized payloads do not claim success',
    () async {
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(attachmentExportChannel, (call) async {
            calls++;
            return false;
          });
      expect(
        await exportAttachmentToSystem(
          AttachmentExport(filename: 'empty.txt', bytes: Uint8List(0)),
          profileDirectory: '/synthetic/profile',
        ),
        isFalse,
      );
      await expectLater(
        exportAttachmentToSystem(
          AttachmentExport(
            filename: 'huge.bin',
            bytes: Uint8List(maximumAttachmentExportBytes + 1),
          ),
          profileDirectory: '/synthetic/profile',
        ),
        throwsStateError,
      );
      expect(calls, 1);
    },
  );

  test(
    'sharing sends only the safe filename and bytes to the system',
    () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(attachmentExportChannel, (call) async {
            calls.add(call);
            return calls.length == 1 ? true : null;
          });
      final attachment = AttachmentExport(
        filename: 'report.txt',
        bytes: Uint8List.fromList([1, 2, 3]),
      );
      expect(
        await exportAttachmentToSystem(
          attachment,
          profileDirectory: '/synthetic/profile',
          share: true,
        ),
        isTrue,
      );
      expect(calls.single.method, 'shareAttachment');
      expect(calls.single.arguments, {
        'filename': 'report.txt',
        'bytes': attachment.bytes,
      });
      expect(
        await exportAttachmentToSystem(
          attachment,
          profileDirectory: '/synthetic/profile',
          share: true,
        ),
        isFalse,
      );
      await expectLater(
        exportAttachmentToSystem(
          AttachmentExport(
            filename: 'huge.bin',
            bytes: Uint8List(maximumAttachmentExportBytes + 1),
          ),
          profileDirectory: '/synthetic/profile',
          share: true,
        ),
        throwsStateError,
      );
      expect(calls, hasLength(2));
    },
  );

  for (final share in [false, true]) {
    test(
      'a reader closed before the profile read never opens an export panel (share=$share)',
      () async {
        final profile = await buildAttachmentProfile();
        addTearDown(() => profile.delete(recursive: true));
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          profileChannel,
          (_) async => profile.path,
        );
        addTearDown(
          () => messenger.setMockMethodCallHandler(profileChannel, null),
        );
        var saves = 0;
        messenger.setMockMethodCallHandler(attachmentExportChannel, (_) async {
          saves++;
          return true;
        });
        expect(
          await exportProfileAttachment(
            accountId: 'work',
            folderId: 'archive',
            messageId: 'message',
            attachmentId: 'attachment',
            isCurrent: () => false,
            share: share,
          ),
          isFalse,
        );
        expect(saves, 0);
      },
    );
  }

  test(
    'sharing reuses the scoped profile read before native dispatch',
    () async {
      final profile = await buildAttachmentProfile();
      addTearDown(() => profile.delete(recursive: true));
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        profileChannel,
        (_) async => profile.path,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(profileChannel, null),
      );
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(attachmentExportChannel, (call) async {
        calls.add(call);
        return true;
      });
      expect(
        await shareProfileAttachment(
          accountId: 'work',
          folderId: 'archive',
          messageId: 'message',
          attachmentId: 'attachment',
          isCurrent: () => true,
        ),
        isTrue,
      );
      expect(calls.single.method, 'shareAttachment');
      expect(calls.single.arguments['filename'], 'report.pdf');
      expect(calls.single.arguments['bytes'], [1, 2, 3]);
    },
  );

  testWidgets(
    'sharing preserves scope, serializes save, and retries cancellation and failure',
    (tester) async {
      var pending = Completer<bool>();
      var calls = 0;
      late bool Function() current;
      final detail = readerDetail(folderId: 'archive');
      Future<bool> share({
        required String accountId,
        String? folderId,
        required String messageId,
        required String attachmentId,
        required bool Function() isCurrent,
      }) {
        expect(
          (accountId, folderId, messageId, attachmentId),
          ('work', 'archive', 'message', 'attachment'),
        );
        current = isCurrent;
        calls++;
        return pending.future;
      }

      await pumpAttachments(
        tester,
        ({
          required accountId,
          folderId,
          required messageId,
          required attachmentId,
          required isCurrent,
        }) async {
          fail('Sharing must not call saving');
        },
        share: share,
        detail: detail,
      );
      final sharing = find.byKey(const ValueKey('share-attachment-attachment'));
      final saving = find.byKey(const ValueKey('save-attachment-attachment'));
      final onShare = tester.widget<CupertinoButton>(sharing).onPressed!;
      final onSave = tester.widget<CupertinoButton>(saving).onPressed!;
      onShare();
      onShare();
      onSave();
      await tester.pump();
      expect(calls, 1);
      expect(current(), isTrue);
      expect(tester.widget<CupertinoButton>(sharing).onPressed, isNull);
      expect(tester.widget<CupertinoButton>(saving).onPressed, isNull);
      pending.complete(false);
      await tester.pumpAndSettle();
      expect(find.text('Sharing cancelled'), findsOneWidget);
      pending = Completer<bool>();
      await tester.tap(sharing);
      pending.completeError(StateError('/private/profile/secret.db'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Could not share.'), findsOneWidget);
      expect(find.textContaining('secret.db'), findsNothing);
      pending = Completer<bool>();
      await tester.tap(sharing);
      pending.complete(true);
      await tester.pumpAndSettle();
      expect(find.text('Shared'), findsOneWidget);
      expect(calls, 3);
    },
  );

  testWidgets(
    'obsolete share actions and pending results cannot affect a replacement reader',
    (tester) async {
      final pending = Completer<bool>();
      var calls = 0;
      late bool Function() current;
      Future<bool> share({
        required String accountId,
        String? folderId,
        required String messageId,
        required String attachmentId,
        required bool Function() isCurrent,
      }) {
        calls++;
        current = isCurrent;
        return pending.future;
      }

      final first = readerDetail(folderId: 'archive');
      await pumpAttachments(tester, share, share: share, detail: first);
      final button = find.byKey(const ValueKey('share-attachment-attachment'));
      final obsolete = tester.widget<CupertinoButton>(button).onPressed!;
      await tester.tap(button);
      await pumpAttachments(
        tester,
        share,
        share: share,
        detail: readerDetail(id: 'new'),
      );
      expect(current(), isFalse);
      obsolete();
      expect(calls, 1);
      pending.complete(true);
      await tester.pumpAndSettle();
      expect(find.text('Shared'), findsNothing);
      final disposed = tester.widget<CupertinoButton>(button).onPressed!;
      await tester.pumpWidget(const SizedBox.shrink());
      // A removed widget must not start a new export through its old callback.
      disposed();
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'save preserves scope, suppresses duplicates, and allows retry after cancel',
    (tester) async {
      var pending = Completer<bool>();
      var calls = 0;
      late bool Function() current;
      Future<bool> save({
        required String accountId,
        String? folderId,
        required String messageId,
        required String attachmentId,
        required bool Function() isCurrent,
      }) {
        calls++;
        expect(
          (accountId, folderId, messageId, attachmentId),
          ('work', 'archive', 'message', 'attachment'),
        );
        current = isCurrent;
        return pending.future;
      }

      await pumpAttachments(tester, save);
      final button = find.byKey(const ValueKey('save-attachment-attachment'));
      final onPressed = tester.widget<CupertinoButton>(button).onPressed!;
      onPressed();
      onPressed();
      await tester.pump();
      expect(calls, 1);
      expect(current(), isTrue);
      expect(tester.widget<CupertinoButton>(button).onPressed, isNull);
      pending.complete(false);
      await tester.pumpAndSettle();
      expect(find.text('Save cancelled'), findsOneWidget);
      pending = Completer<bool>();
      await tester.tap(button);
      pending.complete(true);
      await tester.pumpAndSettle();
      expect(find.text('Saved'), findsOneWidget);
      expect(calls, 2);
    },
  );

  testWidgets('failed saves redact native errors and can be retried', (
    tester,
  ) async {
    var calls = 0;
    await pumpAttachments(tester, ({
      required accountId,
      folderId,
      required messageId,
      required attachmentId,
      required isCurrent,
    }) async {
      if (calls++ == 0) throw StateError('/private/profile/secret.db');
      return true;
    });
    final button = find.byKey(const ValueKey('save-attachment-attachment'));
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not save.'), findsOneWidget);
    expect(find.textContaining('secret.db'), findsNothing);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.text('Saved'), findsOneWidget);
  });

  testWidgets('replacement and disposal invalidate pending export callbacks', (
    tester,
  ) async {
    final pending = Completer<bool>();
    late bool Function() current;
    Future<bool> save({
      required String accountId,
      String? folderId,
      required String messageId,
      required String attachmentId,
      required bool Function() isCurrent,
    }) {
      current = isCurrent;
      return pending.future;
    }

    await pumpAttachments(tester, save);
    await tester.tap(find.byKey(const ValueKey('save-attachment-attachment')));
    expect(current(), isTrue);
    await pumpAttachments(tester, save, detail: readerDetail(id: 'new'));
    expect(current(), isFalse);
    pending.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('Saved'), findsNothing);

    final closing = Completer<bool>();
    await pumpAttachments(tester, ({
      required accountId,
      folderId,
      required messageId,
      required attachmentId,
      required isCurrent,
    }) {
      current = isCurrent;
      return closing.future;
    });
    await tester.tap(find.byKey(const ValueKey('save-attachment-attachment')));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(current(), isFalse);
    closing.complete(true);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('unsupported platforms keep metadata without a save action', (
    tester,
  ) async {
    await pumpAttachments(
      tester,
      ({
        required accountId,
        folderId,
        required messageId,
        required attachmentId,
        required isCurrent,
      }) async {
        fail('Unsupported export must not run');
      },
      canSave: false,
      canShare: false,
    );
    expect(find.textContaining('Project plan.pdf'), findsOneWidget);
    expect(find.byType(CupertinoButton), findsNothing);
    expect(
      find.textContaining('not available on this platform'),
      findsOneWidget,
    );
  });

  testWidgets('save-only platforms expose the picker but not sharing', (
    tester,
  ) async {
    var saves = 0;
    await pumpAttachments(tester, ({
      required accountId,
      folderId,
      required messageId,
      required attachmentId,
      required isCurrent,
    }) async {
      expect(
        (accountId, folderId, messageId, attachmentId),
        ('work', 'archive', 'message', 'attachment'),
      );
      expect(isCurrent(), isTrue);
      saves++;
      return false;
    }, canShare: false);
    expect(find.textContaining('system file picker'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('share-attachment-attachment')),
      findsNothing,
    );
    await tester.tap(find.byKey(const ValueKey('save-attachment-attachment')));
    await tester.pumpAndSettle();
    expect(find.text('Save cancelled'), findsOneWidget);
    expect(saves, 1);
  });

  testWidgets('inline and invalid-size attachments cannot start saving', (
    tester,
  ) async {
    await pumpAttachments(
      tester,
      ({
        required accountId,
        folderId,
        required messageId,
        required attachmentId,
        required isCurrent,
      }) async {
        fail('Unavailable attachment must not be exported');
      },
      detail: readerDetail(
        attachments: const [
          MessageAttachment(
            id: 'inline',
            filename: 'logo.png',
            mimeType: 'image/png',
            size: 1,
            isInline: true,
          ),
          MessageAttachment(
            id: 'large',
            filename: 'huge.bin',
            mimeType: 'application/octet-stream',
            size: maximumAttachmentExportBytes + 1,
            isInline: false,
          ),
          MessageAttachment(
            id: 'negative',
            filename: 'invalid.bin',
            mimeType: 'application/octet-stream',
            size: -1,
            isInline: false,
          ),
        ],
      ),
    );
    for (final action in ['save', 'share']) {
      expect(find.byKey(ValueKey('$action-attachment-inline')), findsNothing);
      for (final id in ['large', 'negative']) {
        expect(
          tester
              .widget<CupertinoButton>(
                find.byKey(ValueKey('$action-attachment-$id')),
              )
              .onPressed,
          isNull,
        );
      }
    }
  });

  for (final chinese in [false, true]) {
    testWidgets(
      'attachment controls fit narrow dark layouts at maximum text size (zh=$chinese)',
      (tester) async {
        tester.view.physicalSize = const Size(320, 740);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = 3.2;
        tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        await pumpAttachments(
          tester,
          ({
            required accountId,
            folderId,
            required messageId,
            required attachmentId,
            required isCurrent,
          }) async => true,
          chinese: chinese,
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const ValueKey('save-attachment-attachment')),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        for (final action in ['save', 'share']) {
          final button = find.byKey(ValueKey('$action-attachment-attachment'));
          await tester.ensureVisible(button);
          await tester.pumpAndSettle();
          expect(tester.getSize(button).height, greaterThanOrEqualTo(44));
          expect(tester.getRect(button).right, lessThanOrEqualTo(320));
        }
        expect(tester.takeException(), isNull);
      },
    );
  }
}
