import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/attachment_export.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';
import 'support/profile_fixture.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import 'attachment_export_test.dart' show pumpAttachments;
import 'support/reader_fixture.dart';


class _RecordingUrlLauncher extends UrlLauncherPlatform {
  Uri? uri;
  Uint8List? bytes;
  var accepted = true;

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launch(
    String url, {
    required bool useSafariVC,
    required bool useWebView,
    required bool enableJavaScript,
    required bool enableDomStorage,
    required bool universalLinksOnly,
    required Map<String, String> headers,
    String? webOnlyWindowName,
  }) async {
    uri = Uri.parse(url);
    bytes = await File.fromUri(uri!).readAsBytes();
    return accepted;
  }
}

Future<bool> _unused({
  required String accountId,
  String? folderId,
  required String messageId,
  required String attachmentId,
  required bool Function() isCurrent,
}) async => throw StateError('Unexpected attachment action');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final originalUrlLauncher = UrlLauncherPlatform.instance;
  final urlLauncher = _RecordingUrlLauncher();
  final attachment = AttachmentExport(
    filename: 'report.pdf',
    bytes: Uint8List.fromList([1, 2, 3]),
  );

  tearDown(() {
    messenger.setMockMethodCallHandler(attachmentExportChannel, null);
    messenger.setMockMethodCallHandler(profileChannel, null);
    UrlLauncherPlatform.instance = originalUrlLauncher;
  });

  setUp(() {
    UrlLauncherPlatform.instance = urlLauncher;
    urlLauncher.uri = null;
    urlLauncher.bytes = null;
    urlLauncher.accepted = true;
  });

  test('open format policy rejects programs, active web content and paths', () {
    for (final name in ['report.PDF', '项目.txt', 'photo.heic', 'data.json']) {
      expect(canOpenAttachmentFilename(name), isTrue, reason: name);
    }
    for (final name in [
      '',
      'pdf',
      '.pdf',
      '../report.pdf',
      'a/b.pdf',
      r'a\b.pdf',
      'bad\n.pdf',
      'bad\u0000.txt',
      'run.command',
      'run.sh',
      'app.apk',
      'app.exe',
      'run.desktop',
      'page.html',
      'image.svg',
      'archive.zip',
      'report.pdf.exe',
    ]) {
      expect(canOpenAttachmentFilename(name), isFalse, reason: name);
    }
  });

  test('system open carries only bounded bytes and a filename', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(attachmentExportChannel, (call) async {
      calls.add(call);
      return call.method == 'prepareAttachmentOpen' ? 'opaque-token' : true;
    });
    expect(
      await openAttachmentToSystem(attachment, isCurrent: () => true),
      isTrue,
    );
    if (Platform.isWindows || Platform.isLinux) {
      expect(calls, isEmpty);
      expect(urlLauncher.uri?.scheme, 'file');
      expect(urlLauncher.bytes, attachment.bytes);
    } else {
      expect(calls.first.arguments, {
        'filename': 'report.pdf',
        'bytes': attachment.bytes,
      });
      expect(
        calls.map((call) => call.method).toList(),
        Platform.isAndroid
            ? ['prepareAttachmentOpen', 'finishAttachmentOpen']
            : ['openAttachment'],
      );
    }
    if (Platform.isAndroid) {
      expect(calls.last.arguments, {'token': 'opaque-token', 'present': true});
    }
  }, skip: !supportsAttachmentOpen);

  test(
    'invalid, oversized and obsolete opens never reach native dispatch',
    () async {
      var calls = 0;
      messenger.setMockMethodCallHandler(attachmentExportChannel, (_) async {
        calls++;
        return true;
      });
      for (final value in [
        AttachmentExport(filename: 'app.exe', bytes: Uint8List(0)),
        AttachmentExport(
          filename: 'large.pdf',
          bytes: Uint8List(maximumAttachmentExportBytes + 1),
        ),
      ]) {
        await expectLater(
          openAttachmentToSystem(value, isCurrent: () => true),
          throwsStateError,
        );
      }
      expect(
        await openAttachmentToSystem(attachment, isCurrent: () => false),
        isFalse,
      );
      expect(calls, 0);
    },
    skip: !supportsAttachmentOpen,
  );

  test('native submission suppresses null and superseded success', () async {
    messenger.setMockMethodCallHandler(
      attachmentExportChannel,
      (_) async => null,
    );
    expect(
      await openAttachmentToSystem(attachment, isCurrent: () => true),
      isFalse,
    );
    var current = true;
    messenger.setMockMethodCallHandler(attachmentExportChannel, (call) async {
      if (call.method == 'prepareAttachmentOpen') return 'opaque-token';
      current = false;
      return true;
    });
    expect(
      await openAttachmentToSystem(attachment, isCurrent: () => current),
      isFalse,
    );
  }, skip: !supportsAttachmentOpen || Platform.isWindows || Platform.isLinux);

  test('desktop dispatch failure removes its private temporary copy', () async {
    urlLauncher.accepted = false;
    expect(
      await openAttachmentToSystem(attachment, isCurrent: () => true),
      isFalse,
    );
    expect(urlLauncher.uri?.scheme, 'file');
    expect(await File.fromUri(urlLauncher.uri!).exists(), isFalse);
  }, skip: !Platform.isWindows && !Platform.isLinux);

  for (final changeProfile in [false, true]) {
    test(
      'scoped read suppresses obsolete opening (profile=$changeProfile)',
      () async {
        final profile = await buildAttachmentProfile();
        addTearDown(() => profile.delete(recursive: true));
        var directoryCalls = 0;
        messenger.setMockMethodCallHandler(profileChannel, (_) async {
          directoryCalls++;
          if (changeProfile && directoryCalls > 1) return '/different/profile';
          return profile.path;
        });
        var calls = 0;
        messenger.setMockMethodCallHandler(attachmentExportChannel, (_) async {
          calls++;
          return true;
        });
        expect(
          await openProfileAttachment(
            accountId: 'work',
            folderId: 'archive',
            messageId: 'message',
            attachmentId: 'attachment',
            isCurrent: () => !changeProfile ? false : true,
          ),
          isFalse,
        );
        expect(calls, 0);
      },
      skip: !supportsAttachmentOpen,
    );
  }

  test('Android obsolete prepared opens are explicitly discarded', () async {
    var current = true;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(attachmentExportChannel, (call) async {
      calls.add(call);
      if (call.method == 'prepareAttachmentOpen') {
        current = false;
        return 'opaque-token';
      }
      return false;
    });
    expect(
      await openAttachmentToSystem(attachment, isCurrent: () => current),
      isFalse,
    );
    expect(calls.last.method, 'finishAttachmentOpen');
    expect(calls.last.arguments, {'token': 'opaque-token', 'present': false});
  }, skip: !Platform.isAndroid);

  testWidgets(
    'opening confirms, serializes other actions, redacts and retries',
    (tester) async {
      var calls = 0;
      var pending = Completer<bool>();
      late bool Function() current;
      final detail = readerDetail(folderId: 'archive');
      Future<bool> open({
        required String accountId,
        String? folderId,
        required String messageId,
        required String attachmentId,
        required bool Function() isCurrent,
      }) {
        calls++;
        current = isCurrent;
        expect(
          (accountId, folderId, messageId, attachmentId),
          ('work', 'archive', 'message', 'attachment'),
        );
        return pending.future;
      }

      await pumpAttachments(
        tester,
        _unused,
        open: open,
        canOpen: true,
        detail: detail,
      );
      final button = find.byKey(const ValueKey('open-attachment-attachment'));
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(calls, 0);
      expect(find.textContaining('receiving app can read'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(calls, 0);

      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open'));
      await tester.pump();
      expect(calls, 1);
      expect(current(), isTrue);
      for (final action in ['save', 'share', 'open']) {
        expect(
          tester
              .widget<CupertinoButton>(
                find.byKey(ValueKey('$action-attachment-attachment')),
              )
              .onPressed,
          isNull,
        );
      }
      pending.completeError(StateError('/private/profile/secret'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Could not open.'), findsOneWidget);
      expect(find.textContaining('/private'), findsNothing);
      pending = Completer<bool>();
      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open'));
      await tester.pump();
      pending.complete(true);
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.textContaining('Submitted to the system'), findsOneWidget);
    },
  );

  testWidgets(
    'replacement invalidates confirmed opens and pending completions',
    (tester) async {
      var calls = 0;
      final pending = Completer<bool>();
      late bool Function() current;
      Future<bool> open({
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

      await pumpAttachments(tester, _unused, open: open, canOpen: true);
      final button = find.byKey(const ValueKey('open-attachment-attachment'));
      await tester.tap(button);
      await tester.pumpAndSettle();
      await pumpAttachments(
        tester,
        _unused,
        open: open,
        canOpen: true,
        detail: readerDetail(id: 'replacement', folderId: 'archive'),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(calls, 0);
      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open'));
      await tester.pump();
      expect(calls, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(current(), isFalse);
      pending.complete(true);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'programs and inline files have no open action; oversize opens disable',
    (tester) async {
      await pumpAttachments(
        tester,
        _unused,
        open: _unused,
        canOpen: true,
        detail: readerDetail(
          attachments: const [
            MessageAttachment(
              id: 'program',
              filename: 'run.command',
              mimeType: 'text/plain',
              size: 1,
              isInline: false,
            ),
            MessageAttachment(
              id: 'inline',
              filename: 'photo.png',
              mimeType: 'image/png',
              size: 1,
              isInline: true,
            ),
            MessageAttachment(
              id: 'large',
              filename: 'large.pdf',
              mimeType: 'application/pdf',
              size: maximumAttachmentExportBytes + 1,
              isInline: false,
            ),
          ],
        ),
      );
      expect(
        find.byKey(const ValueKey('open-attachment-program')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('open-attachment-inline')),
        findsNothing,
      );
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('open-attachment-large')),
            )
            .onPressed,
        isNull,
      );
      expect(
        find.byKey(const ValueKey('save-attachment-program')),
        findsOneWidget,
      );
    },
  );

  for (final chinese in [false, true]) {
    testWidgets(
      'open controls wrap at large text on a narrow dark page (zh=$chinese)',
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
          _unused,
          open: _unused,
          canOpen: true,
          chinese: chinese,
        );
        for (final action in ['save', 'share', 'open']) {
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
