import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/attachment_export.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'concurrent profile bootstrap initializes one bridge and reads an isolated store',
    (tester) async {
      final profiles = await Future.wait([
        loadProfileDirectory(),
        loadProfileDirectory(),
      ]);
      expect(profiles[0], profiles[1]);
      expect(RustLib.instance.initialized, isTrue);
      await initialize();

      expect(await listAccounts(), isEmpty);
    },
  );

  testWidgets(
    'platform bootstrap resolves the native profile without opening it',
    (tester) async {
      final nativeDirectory =
          Platform.isIOS || Platform.isAndroid || Platform.isMacOS
          ? await profileChannel.invokeMethod<String>('getProfileDirectory')
          : null;
      final directory = await resolveProfileDirectory(
        platformDir: nativeDirectory,
      );
      expect(File(directory).isAbsolute, isTrue);
      if (Platform.isIOS || Platform.isAndroid) {
        expect(directory, nativeDirectory);
      }
      if (Platform.isAndroid) {
        expect(directory.endsWith('/files'), isFalse);
      }
    },
  );

  testWidgets('missing profile read fails without creating a database', (
    tester,
  ) async {
    final fixture = await Directory.systemTemp.createTemp('pebble-bridge-');
    addTearDown(() => fixture.delete(recursive: true));
    final missing = Directory('${fixture.path}/missing');
    await expectLater(
      openWritableMailProfile(profileDir: missing.path),
      throwsA(
        allOf(
          contains('Editing is unavailable'),
          isNot(contains(missing.path)),
        ),
      ),
    );
    expect(await missing.exists(), isFalse);
    await expectLater(
      listAccountsFromProfile(profileDir: missing.path),
      throwsA(anything),
    );
    await expectLater(
      listFoldersFromProfile(profileDir: missing.path, accountId: 'work'),
      throwsA(anything),
    );
    await expectLater(
      listStarredMessagesFromProfile(
        profileDir: missing.path,
        accountId: 'work',
        limit: 50,
        offset: 0,
      ),
      throwsA(contains('Existing profile database is unavailable')),
    );
    await expectLater(
      listMessagesFromProfile(profileDir: missing.path, limit: 50, offset: 0),
      throwsA(anything),
    );
    await expectLater(
      getMessageDetailFromProfile(
        profileDir: missing.path,
        accountId: 'work',
        messageId: 'message',
        privacyMode: MessagePrivacyMode.strict,
      ),
      throwsA(anything),
    );
    await expectLater(
      readAttachmentFromProfile(
        profileDir: missing.path,
        accountId: 'work',
        messageId: 'message',
        attachmentId: 'attachment',
      ),
      throwsA(anything),
    );
    await expectLater(
      listContactsFromProfile(
        profileDir: missing.path,
        favoriteOnly: false,
        limit: 50,
        offset: 0,
      ),
      throwsA(contains('Existing profile database is unavailable')),
    );
    await expectLater(
      getMessageContactFromProfile(
        profileDir: missing.path,
        accountId: 'work',
        messageId: 'message',
        address: 'sender@example.invalid',
      ),
      throwsA(contains('Existing profile database is unavailable')),
    );
    expect(await missing.exists(), isFalse);
  });

  testWidgets('message bridge validates page and folder scope arguments', (
    tester,
  ) async {
    await expectLater(
      listContactsFromProfile(
        profileDir: '/unused',
        query: 'test',
        favoriteOnly: true,
        limit: 101,
        offset: 0,
      ),
      throwsA(contains('Contact page size must be between 1 and 100')),
    );
    await expectLater(
      listStarredMessagesFromProfile(
        profileDir: '/unused',
        accountId: 'work',
        limit: 0,
        offset: 0,
      ),
      throwsA(contains('Message page size must be between 1 and 100')),
    );
    await expectLater(
      listMessagesFromProfile(profileDir: '/unused', limit: 0, offset: 0),
      throwsA(anything),
    );
    await expectLater(
      listMessagesFromProfile(
        profileDir: '/unused',
        folderId: 'unscoped',
        limit: 50,
        offset: 0,
      ),
      throwsA(anything),
    );
  });

  testWidgets(
    'native save channel rejects unsafe names without opening a picker',
    (tester) async {
      for (final filename in [
        '',
        '../secret',
        r'folder\secret',
        '.hidden',
        'a\nb',
      ]) {
        await expectLater(
          attachmentExportChannel.invokeMethod<bool>('saveAttachment', {
            'filename': filename,
            'bytes': Uint8List.fromList([1, 2, 3]),
            'profileDirectory': '/synthetic/profile',
          }),
          throwsA(isA<PlatformException>()),
        );
      }
    },
    skip: !supportsAttachmentSave,
  );

  testWidgets('Android validates both attachment actions before dispatch', (
    tester,
  ) async {
    expect(supportsAttachmentSave, isTrue);
    expect(supportsAttachmentShare, isTrue);
    for (final method in ['saveAttachment', 'prepareAttachmentShare']) {
      await expectLater(
        attachmentExportChannel.invokeMethod<Object>(method, {
          'filename': 'fixture.txt',
          'bytes': 'not a byte array',
        }),
        throwsA(
          isA<PlatformException>().having(
            (error) => error.code,
            'code',
            'attachment_unavailable',
          ),
        ),
      );
    }
  }, skip: !Platform.isAndroid);

  testWidgets(
    'native attachment opening rejects unsafe formats before handoff',
    (tester) async {
      for (final filename in [
        '../a.pdf',
        'a\\b.pdf',
        'run.command',
        'app.apk',
        'page.html',
        'image.svg',
        'report.pdf.exe',
      ]) {
        await expectLater(
          attachmentExportChannel.invokeMethod<Object>(
            Platform.isAndroid ? 'prepareAttachmentOpen' : 'openAttachment',
            {
              'filename': filename,
              'bytes': Uint8List.fromList([1, 2, 3]),
            },
          ),
          throwsA(
            isA<PlatformException>().having(
              (error) => error.code,
              'code',
              'attachment_unavailable',
            ),
          ),
        );
      }
    },
    skip: !supportsAttachmentOpen,
  );

  testWidgets(
    'Android open tokens reject share dispatch and cannot be reused',
    (tester) async {
      final token = await attachmentExportChannel.invokeMethod<String>(
        'prepareAttachmentOpen',
        {
          'filename': 'synthetic-open.txt',
          'bytes': Uint8List.fromList([1, 2, 3]),
        },
      );
      expect(token, isNotNull);
      expect(
        await attachmentExportChannel.invokeMethod<bool>(
          'finishAttachmentShare',
          {'token': token, 'present': true},
        ),
        isFalse,
      );
      expect(
        await attachmentExportChannel.invokeMethod<bool>(
          'finishAttachmentOpen',
          {'token': token, 'present': false},
        ),
        isFalse,
      );
    },
    skip: !Platform.isAndroid,
  );

  testWidgets(
    'an obsolete Android share discards its private copy without opening the chooser',
    (tester) async {
      final profile = await profileChannel.invokeMethod<String>(
        'getProfileDirectory',
      );
      final cache = Directory('$profile/cache/attachment-shares');
      await cache.create(recursive: true);
      final old = await cache.createTemp('expired-fixture-');
      addTearDown(() async {
        if (await old.exists()) await old.delete(recursive: true);
      });
      await File('${old.path}/fixture.txt').writeAsString('synthetic');
      final filename =
          '${old.uri.pathSegments.where((part) => part.isNotEmpty).last}.txt';
      // The native startup/prepare sweep uses the entry directory's timestamp.
      final touch = await Process.run('/system/bin/touch', [
        '-t',
        '202001010000',
        old.path,
      ]);
      expect(touch.exitCode, 0);
      var checks = 0;
      expect(
        await exportAttachmentToSystem(
          AttachmentExport(
            filename: filename,
            bytes: Uint8List.fromList([1, 2, 3]),
          ),
          profileDirectory: '/synthetic/unused',
          share: true,
          isCurrent: () {
            checks++;
            return false;
          },
        ),
        isFalse,
      );
      expect(checks, 1);
      Future<bool> hasPreparedCopy() => cache
          .list()
          .asyncMap((entry) => File('${entry.path}/$filename').exists())
          .any((exists) => exists);
      for (var i = 0; i < 10 && await hasPreparedCopy(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(await hasPreparedCopy(), isFalse);
      expect(await old.exists(), isFalse);
    },
    skip: !Platform.isAndroid,
  );
}
