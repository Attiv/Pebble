import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:pebble/src/core/platform_services.dart';

/// Splits FINAL_SCHEMA.sql into statements; triggers end only at a
/// line that is exactly `END;` and comment lines are skipped.
List<String> splitSchema(String schema) {
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in schema.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.startsWith('--')) continue;
    buffer.writeln(line);
    if (!inTrigger &&
        RegExp(r'CREATE\s+TRIGGER', caseSensitive: false).hasMatch(line)) {
      inTrigger = true;
    }
    if (inTrigger) {
      if (trimmed == 'END;') {
        statements.add(buffer.toString());
        buffer.clear();
        inTrigger = false;
      }
    } else if (trimmed.endsWith(';')) {
      statements.add(buffer.toString());
      buffer.clear();
    }
  }
  final rest = buffer.toString().trim();
  if (rest.isNotEmpty) statements.add(rest);
  return statements;
}

Directory makeProfile() {
  final dir = Directory.systemTemp.createTempSync('pebble-platform-');
  Directory('${dir.path}/db').createSync(recursive: true);
  final db = sqlite3.open('${dir.path}/db/pebble.db');
  final schema = File('FINAL_SCHEMA.sql').readAsStringSync();
  for (final statement in splitSchema(schema)) {
    db.execute(statement);
  }
  db.execute('PRAGMA user_version = 20');
  db.dispose();
  return dir;
}

Matcher stateError(String message) => throwsA(
      predicate((Object? e) => e is StateError && e.message == message),
    );

const uuidA = '123e4567-e89b-12d3-a456-426614174000';
const uuidB = '223e4567-e89b-12d3-a456-426614174001';
const uuidC = '323e4567-e89b-12d3-a456-426614174002';
const uuidD = '423e4567-e89b-12d3-a456-426614174003';
const uuidE = '523e4567-e89b-12d3-a456-426614174004';

void main() {
  group('health', () {
    test('reports the account count for a readable profile', () {
      final profile = makeProfile();
      addTearDown(() => profile.deleteSync(recursive: true));
      expect(checkProfileHealth(profile.path),
          'Pebble is healthy. 0 account(s) configured.');
    });

    test('rejects empty, relative and missing profiles like the bridge', () {
      expect(() => checkProfileHealth(''),
          stateError('Profile directory path is empty'));
      expect(() => checkProfileHealth('relative/dir'),
          stateError('Profile directory path must be absolute'));
      expect(() => checkProfileHealth('/nonexistent-pebble-profile'),
          stateError('Existing profile database is unavailable'));
    });

    test('source version is present', () {
      expect(flutterSourceVersion(), isNotEmpty);
    });
  });

  group('release info', () {
    test('compares semver, prereleases and legacy tags', () {
      for (final (tag, current, newer) in [
        ('v0.1.10', '0.1.9', true),
        ('v1.0.0-beta.1', '1.0.0', false),
        ('v1.0.0', '1.0.0', false),
        ('nightly', 'custom', true),
      ]) {
        final info = parseReleaseInfo({'tag_name': tag}, current);
        expect(info.isNewer, newer, reason: '$tag vs $current');
        expect(info.releaseUrl, pebbleReleasesUrl);
      }
    });

    test('rejects missing tags and foreign release destinations', () {
      expect(() => parseReleaseInfo({}, '1.0.0'),
          stateError('Missing tag_name in response'));
      for (final url in [
        'http://github.com/QingJ01/Pebble/releases',
        'https://github.com.evil.test/QingJ01/Pebble/releases',
        'https://github.com/other/repo/releases',
        'https://user@github.com/QingJ01/Pebble/releases',
        'https://github.com/QingJ01/Pebble/releases?next=evil',
      ]) {
        expect(
          () => parseReleaseInfo(
              {'tag_name': 'v1.0.1', 'html_url': url}, '1.0.0'),
          stateError('Invalid release URL'),
          reason: url,
        );
      }
      final ok = parseReleaseInfo({
        'tag_name': 'v1.0.1',
        'html_url': 'https://github.com/QingJ01/Pebble/releases/tag/v1.0.1',
      }, '1.0.0');
      expect(ok.latestVersion, '1.0.1');
      expect(ok.isNewer, isTrue);
    });

    test('update check maps every failure to the friendly message',
        () async {
      final okClient = MockClient((request) async {
        expect(request.url.host, 'api.github.com');
        return http.Response(
            jsonEncode({'tag_name': 'v0.2.0'}), 200);
      });
      final update =
          await checkFlutterUpdate(client: okClient, currentVersion: '0.1.10');
      expect(update.latestVersion, '0.2.0');
      expect(update.isNewer, isTrue);

      final failing = MockClient((request) async => http.Response('', 404));
      await expectLater(
        checkFlutterUpdate(client: failing, currentVersion: '0.1.10'),
        stateError(
            'Update information is unavailable. Check the connection and retry.'),
      );
    });
  });

  group('temporary export pruning', () {
    test('removes only expired generated copies', () {
      final root = Directory.systemTemp.createTempSync('pebble-prune-');
      addTearDown(() => root.deleteSync(recursive: true));
      final names = [
        'pebble-export-$uuidA',
        'pebble-share-$uuidB',
        'pebble-open-$uuidC',
        'pebble-calendar-$uuidD',
        'pebble-attachment-open-ABC123',
      ];
      for (final name in names) {
        Directory('${root.path}/$name').createSync();
        File('${root.path}/$name/copy.pdf').writeAsStringSync('exported copy');
      }
      Directory('${root.path}/pebble-export-$uuidE').createSync();
      File('${root.path}/pebble-invite-$uuidA.ics').writeAsStringSync('cal');
      Directory('${root.path}/pebble-export-personal').createSync();
      File('${root.path}/pebble-export-personal/keep.pdf')
          .writeAsStringSync('user data');

      final now = DateTime.now();
      expect(pruneExpiredTemporaryExports(rootPath: root.path, now: now), 0);
      final future = now.add(const Duration(minutes: 61));
      expect(
          pruneExpiredTemporaryExports(rootPath: root.path, now: future), 7);
      expect(
          File('${root.path}/pebble-export-personal/keep.pdf').existsSync(),
          isTrue);
      expect(
          pruneExpiredTemporaryExports(rootPath: root.path, now: future), 0);
    });

    test('retains multi-file, nested and personal entries', () {
      final root = Directory.systemTemp.createTempSync('pebble-prune2-');
      addTearDown(() => root.deleteSync(recursive: true));
      final multiple = Directory('${root.path}/pebble-share-$uuidA')
        ..createSync();
      File('${multiple.path}/one').writeAsStringSync('one');
      File('${multiple.path}/two').writeAsStringSync('two');
      final nested = Directory('${root.path}/pebble-export-$uuidB/nested')
        ..createSync(recursive: true);
      File('${nested.path}/keep').writeAsStringSync('keep');
      File('${root.path}/pebble-invite-personal.ics')
          .writeAsStringSync('user copy');
      final future = DateTime.now().add(const Duration(minutes: 61));
      expect(
          pruneExpiredTemporaryExports(rootPath: root.path, now: future), 0);
      expect(File('${multiple.path}/one').existsSync(), isTrue);
      expect(File('${nested.path}/keep').existsSync(), isTrue);
    });
  });

  group('app log', () {
    test('reads the tail with truncation', () {
      final profile = makeProfile();
      addTearDown(() => profile.deleteSync(recursive: true));
      Directory('${profile.path}/logs').createSync();
      final log = File('${profile.path}/logs/pebble.log');
      log.writeAsStringSync('hello log');
      final snapshot = readAppLog(profile.path);
      expect(snapshot.content, 'hello log');
      expect(snapshot.truncated, isFalse);
      expect(snapshot.path, log.path);

      log.writeAsStringSync('a' * 100);
      final tail = readAppLog(profile.path, maxBytes: 10);
      expect(tail.truncated, isTrue);
      expect(tail.content, 'a' * 10);
    });

    test('missing log is an empty snapshot; bad dirs are rejected', () {
      final profile = makeProfile();
      addTearDown(() => profile.deleteSync(recursive: true));
      final snapshot = readAppLog(profile.path);
      expect(snapshot.content, '');
      expect(snapshot.truncated, isFalse);
      expect(() => readAppLog('/nonexistent-pebble-profile'),
          stateError('Application data directory is unavailable'));
      final bare = Directory.systemTemp.createTempSync('pebble-nodb-');
      addTearDown(() => bare.deleteSync(recursive: true));
      expect(() => readAppLog(bare.path),
          stateError('Existing profile database is unavailable'));
    });
  });

  group('background images', () {
    final png = Uint8List.fromList(
        [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3]);

    test('imports a signature-checked image and deletes only that file',
        () {
      final profile = makeProfile();
      addTearDown(() => profile.deleteSync(recursive: true));
      final image = importBackgroundImageFromProfile(profile.path, png);
      expect(image.filename, endsWith('.png'));
      expect(image.size, png.length);
      expect(File(image.path).readAsBytesSync(), png);
      expect(image.path, contains('backgrounds'));

      deleteBackgroundImageFromProfile(profile.path, image.path);
      expect(File(image.path).existsSync(), isFalse);
      expect(
          Directory('${profile.path}/backgrounds').existsSync(), isTrue);
    });

    test('rejects non-images, oversized files and outside paths', () {
      final profile = makeProfile();
      addTearDown(() => profile.deleteSync(recursive: true));
      expect(
        () => importBackgroundImageFromProfile(
            profile.path, Uint8List.fromList(utf8.encode('<svg/>'))),
        stateError('Background image must be PNG, JPEG, GIF, or WebP'),
      );
      expect(
        () => importBackgroundImageFromProfile(profile.path, Uint8List(0)),
        stateError('Background image file is empty'),
      );
      expect(
        () => importBackgroundImageFromProfile(
            profile.path, Uint8List(maxBackgroundImageBytes + 1)),
        stateError('Background image is too large (max 10 MB)'),
      );
      final outside = File('${profile.path}/outside.png')
        ..writeAsStringSync('protected');
      expect(
        () => deleteBackgroundImageFromProfile(profile.path, outside.path),
        stateError(
            "Background image path is outside Pebble's background directory"),
      );
      expect(outside.readAsStringSync(), 'protected');
      expect(
        () => deleteBackgroundImageFromProfile(profile.path, 'relative.png'),
        stateError('Background image path must be absolute'),
      );
      // A missing file inside the backgrounds directory is a no-op.
      deleteBackgroundImageFromProfile(
          profile.path, '${profile.path}/backgrounds/background-nope.png');
    });

    test('rejects a backgrounds symlink escaping the profile', () {
      final profile = makeProfile();
      final external = Directory.systemTemp.createTempSync('pebble-ext-');
      addTearDown(() {
        profile.deleteSync(recursive: true);
        external.deleteSync(recursive: true);
      });
      Link('${profile.path}/backgrounds').createSync(external.path);
      expect(
        () => importBackgroundImageFromProfile(profile.path, png),
        stateError('Background image directory is outside the profile'),
      );
      expect(external.listSync(), isEmpty);
    });
  });
}
