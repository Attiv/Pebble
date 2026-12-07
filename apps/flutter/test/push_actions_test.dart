import 'test_lifecycle.dart';

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

const _settings = PushSettings(
  enabled: true,
  serverUrl: 'https://push.example.invalid',
  deviceId: 'fixture',
  registered: false,
  hasPushToken: false,
);
const _profileChannel = MethodChannel('pebble/test-push-profile');
const _pushChannel = MethodChannel('pebble/test-push-token');
const _registeredSettings = PushSettings(
  enabled: true,
  serverUrl: 'https://push.example.invalid',
  deviceId: 'fixture',
  platform: 'android',
  registered: true,
  hasPushToken: true,
);
const _unregisteredSettings = PushSettings(
  enabled: false,
  serverUrl: 'https://push.example.invalid',
  deviceId: 'fixture-reset',
  platform: 'android',
  registered: false,
  hasPushToken: false,
);

class _PushProfile extends FakeWritableProfile {
  final registrations = <(String, String, String)>[];
  PushSettings settings = _settings;
  Completer<PushSettings>? pendingRegistration;
  var failRegistration = false;
  var settingsReads = 0;
  var unregistrations = 0;
  var failUnregister = false;
  PushSettings unregisterResult = _unregisteredSettings;
  Completer<PushSettings>? pendingUnregister;
  Completer<PushSettings>? pendingSettings;

  @override
  Future<PushSettings> pushSettings() async {
    settingsReads++;
    return pendingSettings == null ? settings : await pendingSettings!.future;
  }

  @override
  Future<PushSettings> savePushSettings({
    required PushSettings expected,
    required bool enabled,
    required String serverUrl,
  }) async => settings;

  @override
  Future<PushSettings> unregisterPushDevice({
    required PushSettings expected,
  }) async {
    expectSync(expected, same(settings));
    unregistrations++;
    if (failUnregister) throw StateError('fixture unregister failure');
    settings = pendingUnregister == null
        ? unregisterResult
        : await pendingUnregister!.future;
    return settings;
  }

  @override
  Future<PushSettings> registerPushDevice({
    required PushSettings expected,
    required String platform,
    required String pushToken,
    required String bundleId,
  }) async {
    expectSync(expected, same(settings));
    registrations.add((platform, pushToken, bundleId));
    if (failRegistration) throw StateError('fixture registration failure');
    return pendingRegistration == null
        ? settings
        : await pendingRegistration!.future;
  }
}

class _PushActions extends ProfileMailActions {
  _PushActions(_PushProfile writer, {Future<String> Function()? loadDirectory})
    : super(
        channel: _profileChannel,
        pushChannel: _pushChannel,
        loadDirectory: loadDirectory ?? () async => '/fixture/profile',
        openProfile: ({required profileDir}) async => writer,
      );
  var permission = NotificationPermissionStatus.authorized;
  var tokenRefreshEnabled = false;
  String? tokenCleanupPlatform;
  var permissionRequests = 0;
  @override
  bool get pushRegistrationSupported => true;
  @override
  bool get pushTokenRefreshSupported => tokenRefreshEnabled;
  @override
  String? get pushTokenCleanupPlatform => tokenCleanupPlatform;
  @override
  Future<NotificationPermissionStatus> getMobilePushPermission() async =>
      permission;
  @override
  Future<NotificationPermissionStatus> requestMobilePushPermission() async {
    permissionRequests++;
    return permission;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          _profileChannel,
          (call) async =>
              call.method == 'authorizeProfileEditing' ? true : null,
        );
  });
  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_profileChannel, null);
    messenger.setMockMethodCallHandler(_pushChannel, null);
  });

  testWidgets(
    'registration requires authorization and OS permission before requesting a token',
    (tester) async {
      final profile = _PushProfile();
      final actions = _PushActions(profile);
      addTearDown(actions.dispose);
      var nativeRequests = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pushChannel, (call) async {
            expect(call.method, 'requestToken');
            nativeRequests++;
            return {
              'platform': 'ios',
              'pushToken': 'fixture-native-token',
              'bundleId': 'com.vitta.pebble',
            };
          });
      Future<PushSettings> register() => actions.registerPushDevice(
        directory: '/fixture/profile',
        expected: _settings,
        isCurrent: () => true,
      );
      await expectLater(register(), throwsStateError);
      await actions.authorize();
      await tester.pump();
      actions.permission = NotificationPermissionStatus.denied;
      await expectLater(register(), throwsStateError);
      expect(nativeRequests, 0);
      actions.permission = NotificationPermissionStatus.authorized;
      await register();
      expect(nativeRequests, 1);
      expect(profile.registrations, [
        ('ios', 'fixture-native-token', 'com.vitta.pebble'),
      ]);
    },
  );

  testWidgets('Android FCM token is passed to the authorized relay writer', (
    tester,
  ) async {
    final profile = _PushProfile();
    final actions = _PushActions(profile);
    addTearDown(actions.dispose);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pushChannel, (call) async {
          expect(call.method, 'requestToken');
          return {
            'platform': 'android',
            'pushToken': 'fixture-fcm-token',
            'bundleId': 'com.vitta.pebble',
          };
        });
    await actions.authorize();
    await tester.pump();

    await actions.registerPushDevice(
      directory: '/fixture/profile',
      expected: _settings,
      isCurrent: () => true,
    );

    expect(profile.registrations, [
      ('android', 'fixture-fcm-token', 'com.vitta.pebble'),
    ]);
  });

  testWidgets(
    'revoking editing while awaiting the native token prevents relay dispatch and retains the writer until return',
    (tester) async {
      final profile = _PushProfile();
      final actions = _PushActions(profile);
      addTearDown(actions.dispose);
      final token = Completer<Map<String, String>>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pushChannel, (_) => token.future);
      await actions.authorize();
      await tester.pump();
      final result = actions.registerPushDevice(
        directory: '/fixture/profile',
        expected: _settings,
        isCurrent: () => true,
      );
      final failure = expectLater(result, throwsStateError);
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      token.complete({
        'platform': 'ios',
        'pushToken': 'obsolete-token',
        'bundleId': 'com.vitta.pebble',
      });
      await failure;
      expect(profile.registrations, isEmpty);
      expect(profile.disposals, 1);
    },
  );

  group('native token cleanup', () {
    late _PushProfile profile;
    late _PushActions actions;
    late String directory;
    late bool needsCleanup;
    late bool failCleanup;
    late bool cleanupResult;
    late int cleanupAttempts;
    Completer<bool>? pendingCleanup;

    setUp(() async {
      profile = _PushProfile()..settings = _registeredSettings;
      directory = '/fixture/profile';
      actions = _PushActions(profile, loadDirectory: () async => directory);
      needsCleanup = true;
      failCleanup = false;
      cleanupResult = true;
      cleanupAttempts = 0;
      pendingCleanup = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pushChannel, (call) async {
            switch (call.method) {
              case 'needsTokenCleanup':
                return needsCleanup;
              case 'unregisterToken':
                cleanupAttempts++;
                if (failCleanup) {
                  throw PlatformException(code: 'fixture unavailable');
                }
                final success = pendingCleanup == null
                    ? cleanupResult
                    : await pendingCleanup!.future;
                if (success) needsCleanup = false;
                return success;
              default:
                throw MissingPluginException();
            }
          });
      await Future<void>.value();
    });

    Future<void> authorize(WidgetTester tester) async {
      addTearDown(actions.dispose);
      await actions.authorize();
      await tester.pump();
      actions.tokenCleanupPlatform = 'android';
    }

    testWidgets('cleanup requires profile authorization', (tester) async {
      addTearDown(actions.dispose);
      actions.tokenCleanupPlatform = 'android';
      await actions.refreshNativePushTokenCleanup();
      expect(profile.settingsReads, 0);
      expect(cleanupAttempts, 0);
    });

    testWidgets('already cleared native state avoids profile writes', (
      tester,
    ) async {
      await authorize(tester);
      needsCleanup = false;
      await actions.refreshNativePushTokenCleanup();
      expect(profile.settingsReads, 0);
      expect(cleanupAttempts, 0);
    });

    testWidgets(
      'only matching disabled and fully unregistered profiles permit cleanup',
      (tester) async {
        await authorize(tester);
        for (final settings in [
          _registeredSettings,
          _settings,
          const PushSettings(
            enabled: false,
            serverUrl: 'https://push.example.invalid',
            deviceId: 'fixture',
            registered: false,
            hasPushToken: false,
          ),
          const PushSettings(
            enabled: true,
            serverUrl: 'https://push.example.invalid',
            deviceId: 'fixture-reset',
            platform: 'android',
            registered: false,
            hasPushToken: false,
          ),
          const PushSettings(
            enabled: false,
            serverUrl: 'https://push.example.invalid',
            deviceId: 'fixture',
            platform: 'android',
            registered: true,
            hasPushToken: true,
          ),
          const PushSettings(
            enabled: false,
            serverUrl: 'https://push.example.invalid',
            deviceId: 'fixture',
            platform: 'android',
            registered: false,
            hasPushToken: true,
          ),
          const PushSettings(
            enabled: false,
            serverUrl: 'https://push.example.invalid',
            deviceId: 'fixture',
            platform: 'ios',
            registered: false,
            hasPushToken: false,
          ),
        ]) {
          profile.settings = settings;
          await actions.refreshNativePushTokenCleanup();
        }
        expect(cleanupAttempts, 0);
        profile.settings = _unregisteredSettings;
        actions.permission = NotificationPermissionStatus.denied;
        await actions.refreshNativePushTokenCleanup();
        expect(cleanupAttempts, 1);
        expect(actions.permissionRequests, 0);
        expect(needsCleanup, isFalse);
      },
    );

    for (final platform in ['android', 'ios']) {
      testWidgets(
        '$platform cleanup waits for the successful Rust unregister receipt',
        (tester) async {
          await authorize(tester);
          actions.tokenCleanupPlatform = platform;
          final cleared = PushSettings(
            enabled: false,
            serverUrl: _registeredSettings.serverUrl,
            deviceId: 'fixture-reset',
            platform: platform,
            registered: false,
            hasPushToken: false,
          );
          final remote = Completer<PushSettings>();
          profile.pendingUnregister = remote;
          final result = actions.unregisterPushDevice(
            directory: directory,
            expected: _registeredSettings,
            isCurrent: () => true,
          );
          await tester.pump();
          expect(cleanupAttempts, 0);
          remote.complete(cleared);
          expect(await result, same(cleared));
          expect(cleanupAttempts, 1);
        },
      );
    }

    testWidgets(
      'remote failure preserves registration and never cancels the native token',
      (tester) async {
        await authorize(tester);
        profile.failUnregister = true;
        await expectLater(
          actions.unregisterPushDevice(
            directory: directory,
            expected: _registeredSettings,
            isCurrent: () => true,
          ),
          throwsStateError,
        );
        expect(profile.settings, same(_registeredSettings));
        await actions.refreshNativePushTokenCleanup();
        expect(cleanupAttempts, 0);
        expect(needsCleanup, isTrue);
      },
    );

    for (final failure in ['exception', 'false result']) {
      testWidgets(
        'native $failure preserves the remote receipt and permits cleanup-only retry',
        (tester) async {
          await authorize(tester);
          failCleanup = failure == 'exception';
          cleanupResult = false;
          expect(
            await actions.unregisterPushDevice(
              directory: directory,
              expected: _registeredSettings,
              isCurrent: () => true,
            ),
            same(_unregisteredSettings),
          );
          expect(needsCleanup, isTrue);
          failCleanup = false;
          cleanupResult = true;
          await actions.refreshNativePushTokenCleanup();
          expect(needsCleanup, isFalse);
          expect(cleanupAttempts, 2);
          expect(profile.unregistrations, 1);
        },
      );
    }

    testWidgets(
      'duplicate cleanup serializes and retains a revoked writer until native completion',
      (tester) async {
        await authorize(tester);
        profile.settings = _unregisteredSettings;
        pendingCleanup = Completer<bool>();
        final cleanup = actions.refreshNativePushTokenCleanup();
        await tester.pump();
        await actions.refreshNativePushTokenCleanup();
        expect(cleanupAttempts, 1);
        actions.close();
        expect(profile.disposals, 0);
        pendingCleanup!.complete(true);
        await cleanup;
        expect(profile.disposals, 1);
      },
    );

    testWidgets(
      'revocation before metadata completes prevents native dispatch',
      (tester) async {
        await authorize(tester);
        profile.pendingSettings = Completer<PushSettings>();
        final cleanup = actions.refreshNativePushTokenCleanup();
        await tester.pump();
        actions.close();
        profile.pendingSettings!.complete(_unregisteredSettings);
        await cleanup;
        expect(cleanupAttempts, 0);
        expect(profile.disposals, 1);
        expect(needsCleanup, isTrue);
      },
    );

    testWidgets(
      'profile replacement before native dispatch revokes the old writer',
      (tester) async {
        await authorize(tester);
        profile.pendingSettings = Completer<PushSettings>();
        final cleanup = actions.refreshNativePushTokenCleanup();
        await tester.pump();
        directory = '/fixture/other-profile';
        profile.pendingSettings!.complete(_unregisteredSettings);
        await cleanup;
        expect(cleanupAttempts, 0);
        expect(actions.authorized, isFalse);
        expect(needsCleanup, isTrue);
      },
    );

    testWidgets('new push settings invalidate pending cleanup', (tester) async {
      await authorize(tester);
      profile.pendingSettings = Completer<PushSettings>();
      final cleanup = actions.refreshNativePushTokenCleanup();
      await tester.pump();
      await actions.savePushSettings(
        directory: directory,
        expected: _registeredSettings,
        enabled: true,
        serverUrl: _registeredSettings.serverUrl,
        isCurrent: () => true,
      );
      profile.pendingSettings!.complete(_unregisteredSettings);
      await cleanup;
      expect(cleanupAttempts, 0);
      expect(needsCleanup, isTrue);
    });

    testWidgets(
      'a revoked unregister receipt leaves native cleanup for the next authorization',
      (tester) async {
        await authorize(tester);
        profile.pendingUnregister = Completer<PushSettings>();
        final unregister = actions.unregisterPushDevice(
          directory: directory,
          expected: _registeredSettings,
          isCurrent: () => true,
        );
        final failure = expectLater(unregister, throwsStateError);
        await tester.pump();
        actions.close();
        expect(profile.disposals, 0);
        profile.pendingUnregister!.complete(_unregisteredSettings);
        await failure;
        expect(cleanupAttempts, 0);
        expect(profile.disposals, 1);
        expect(profile.settings, same(_unregisteredSettings));
        expect(needsCleanup, isTrue);
      },
    );

    testWidgets('newer settings cancel an undispatched unregister operation', (
      tester,
    ) async {
      await authorize(tester);
      final unregister = actions.unregisterPushDevice(
        directory: directory,
        expected: _registeredSettings,
        isCurrent: () => true,
      );
      final failure = expectLater(unregister, throwsStateError);
      await actions.savePushSettings(
        directory: directory,
        expected: _registeredSettings,
        enabled: true,
        serverUrl: _registeredSettings.serverUrl,
        isCurrent: () => true,
      );
      await failure;
      expect(profile.unregistrations, 0);
      expect(cleanupAttempts, 0);
    });

    testWidgets(
      'authorization resume and timer recover pending cleanup without re-deleting the relay',
      (tester) async {
        addTearDown(actions.dispose);
        profile.settings = _unregisteredSettings;
        actions.tokenCleanupPlatform = 'android';
        failCleanup = true;
        await actions.authorize();
        await tester.pump();
        expect(cleanupAttempts, 1);
        expect(needsCleanup, isTrue);
        failCleanup = false;
        actions.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await tester.pump();
        expect(needsCleanup, isFalse);
        needsCleanup = true;
        await tester.pump(const Duration(seconds: 30));
        expect(needsCleanup, isFalse);
        expect(cleanupAttempts, 3);
        expect(profile.unregistrations, 0);
      },
    );
  });

  group('Android token refresh', () {
    late _PushProfile profile;
    late _PushActions actions;
    late String directory;
    String? pendingRevision;
    late List<String> acknowledgements;
    late int tokenRequests;
    late bool failAcknowledgement;
    Completer<Map<String, String>>? pendingToken;

    Map<String, String> tokenPayload(String revision) => {
      'platform': 'android',
      'pushToken': 'token-$revision',
      'bundleId': 'com.vitta.pebble',
      'refreshRevision': revision,
    };

    setUp(() {
      profile = _PushProfile()..settings = _registeredSettings;
      directory = '/fixture/profile';
      actions = _PushActions(profile, loadDirectory: () async => directory);
      pendingRevision = 'revision-1';
      acknowledgements = [];
      tokenRequests = 0;
      failAcknowledgement = false;
      pendingToken = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pushChannel, (call) async {
            switch (call.method) {
              case 'getPendingTokenRefresh':
                return pendingRevision;
              case 'requestToken':
                tokenRequests++;
                return pendingToken == null
                    ? tokenPayload(pendingRevision!)
                    : await pendingToken!.future;
              case 'acknowledgeTokenRefresh':
                if (failAcknowledgement) {
                  throw PlatformException(code: 'fixture unavailable');
                }
                final revision = call.arguments as String;
                acknowledgements.add(revision);
                if (pendingRevision != revision) return false;
                pendingRevision = null;
                return true;
              default:
                throw MissingPluginException();
            }
          });
    });

    Future<void> authorize(WidgetTester tester) async {
      addTearDown(actions.dispose);
      await actions.authorize();
      await tester.pump();
      actions.tokenRefreshEnabled = true;
    }

    testWidgets(
      'refresh requires existing registration and never asks for permission',
      (tester) async {
        actions.tokenRefreshEnabled = true;
        await actions.refreshPushRegistration();
        expect(profile.settingsReads, 0);
        actions.tokenRefreshEnabled = false;
        await authorize(tester);
        for (final settings in [
          _settings,
          const PushSettings(
            enabled: false,
            serverUrl: 'https://push.example.invalid',
            deviceId: 'fixture',
            platform: 'android',
            registered: true,
            hasPushToken: true,
          ),
          const PushSettings(
            enabled: true,
            serverUrl: 'https://push.example.invalid',
            deviceId: 'fixture',
            platform: 'ios',
            registered: true,
            hasPushToken: true,
          ),
          const PushSettings(
            enabled: true,
            serverUrl: 'https://push.example.invalid',
            deviceId: 'fixture',
            platform: 'android',
            registered: true,
            hasPushToken: false,
          ),
        ]) {
          profile.settings = settings;
          await actions.refreshPushRegistration();
        }
        profile.settings = _registeredSettings;
        actions.permission = NotificationPermissionStatus.denied;
        await actions.refreshPushRegistration();
        expect(tokenRequests, 0);
        expect(acknowledgements, isEmpty);
        actions.permission = NotificationPermissionStatus.authorized;
        await actions.refreshPushRegistration();
        expect(profile.registrations, [
          ('android', 'token-revision-1', 'com.vitta.pebble'),
        ]);
        expect(acknowledgements, ['revision-1']);
        expect(actions.permissionRequests, 0);
      },
    );

    testWidgets('no marker avoids profile or token work', (tester) async {
      await authorize(tester);
      pendingRevision = null;
      await actions.refreshPushRegistration();
      expect(profile.settingsReads, 0);
      expect(tokenRequests, 0);
      expect(profile.registrations, isEmpty);
    });

    testWidgets(
      'duplicate passes serialize and old completion preserves a newer rotation',
      (tester) async {
        await authorize(tester);
        final registration = Completer<PushSettings>();
        profile.pendingRegistration = registration;
        final first = actions.refreshPushRegistration();
        await tester.pump();
        expect(profile.registrations, hasLength(1));
        pendingRevision = 'revision-2';
        await actions.refreshPushRegistration();
        expect(tokenRequests, 1);
        registration.complete(_registeredSettings);
        await first;
        expect(pendingRevision, 'revision-2');
        profile.pendingRegistration = null;
        await actions.refreshPushRegistration();
        expect(profile.registrations, [
          ('android', 'token-revision-1', 'com.vitta.pebble'),
          ('android', 'token-revision-2', 'com.vitta.pebble'),
        ]);
        expect(pendingRevision, isNull);
      },
    );

    testWidgets('registration or acknowledgement failure remains retryable', (
      tester,
    ) async {
      await authorize(tester);
      profile.failRegistration = true;
      await actions.refreshPushRegistration();
      expect(pendingRevision, 'revision-1');
      expect(acknowledgements, isEmpty);
      profile.failRegistration = false;
      failAcknowledgement = true;
      await actions.refreshPushRegistration();
      expect(pendingRevision, 'revision-1');
      failAcknowledgement = false;
      await actions.refreshPushRegistration();
      expect(profile.registrations, hasLength(3));
      expect(pendingRevision, isNull);
    });

    testWidgets('native token failure preserves the revision for retry', (
      tester,
    ) async {
      await authorize(tester);
      pendingToken = Completer<Map<String, String>>();
      final refresh = actions.refreshPushRegistration();
      await tester.pump();
      pendingToken!.completeError(
        PlatformException(code: 'fixture unavailable'),
      );
      await refresh;
      expect(profile.registrations, isEmpty);
      expect(acknowledgements, isEmpty);
      expect(pendingRevision, 'revision-1');
      pendingToken = null;
      await actions.refreshPushRegistration();
      expect(pendingRevision, isNull);
    });

    testWidgets('suspension before dispatch preserves the pending revision', (
      tester,
    ) async {
      await authorize(tester);
      pendingToken = Completer<Map<String, String>>();
      final refresh = actions.refreshPushRegistration();
      await tester.pump();
      tester.binding.setTestLifecycleState(AppLifecycleState.paused);
      addTearDown(() {
        tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
      });
      pendingToken!.complete(tokenPayload('revision-1'));
      await refresh;
      expect(profile.registrations, isEmpty);
      expect(acknowledgements, isEmpty);
      expect(pendingRevision, 'revision-1');
    });

    testWidgets(
      'revoking while obtaining a token prevents upload and retains the writer',
      (tester) async {
        await authorize(tester);
        pendingToken = Completer<Map<String, String>>();
        final refresh = actions.refreshPushRegistration();
        await tester.pump();
        actions.close();
        expect(profile.disposals, 0);
        pendingToken!.complete(tokenPayload('revision-1'));
        await refresh;
        expect(profile.registrations, isEmpty);
        expect(acknowledgements, isEmpty);
        expect(pendingRevision, 'revision-1');
        expect(profile.disposals, 1);
      },
    );

    testWidgets('revoking a dispatched registration preserves the marker', (
      tester,
    ) async {
      await authorize(tester);
      final registration = Completer<PushSettings>();
      profile.pendingRegistration = registration;
      final refresh = actions.refreshPushRegistration();
      await tester.pump();
      expect(profile.registrations, hasLength(1));
      actions.close();
      expect(profile.disposals, 0);
      registration.complete(_registeredSettings);
      await refresh;
      expect(acknowledgements, isEmpty);
      expect(pendingRevision, 'revision-1');
      expect(profile.disposals, 1);
    });

    for (final operation in ['disable', 'change server', 'unregister']) {
      testWidgets('$operation invalidates a pending token refresh', (
        tester,
      ) async {
        await authorize(tester);
        pendingToken = Completer<Map<String, String>>();
        final refresh = actions.refreshPushRegistration();
        await tester.pump();
        if (operation == 'unregister') {
          await actions.unregisterPushDevice(
            directory: directory,
            expected: _registeredSettings,
            isCurrent: () => true,
          );
        } else {
          await actions.savePushSettings(
            directory: directory,
            expected: _registeredSettings,
            enabled: operation != 'disable',
            serverUrl: operation == 'change server'
                ? 'https://other.example.invalid'
                : _registeredSettings.serverUrl,
            isCurrent: () => true,
          );
        }
        pendingToken!.complete(tokenPayload('revision-1'));
        await refresh;
        expect(profile.registrations, isEmpty);
        expect(acknowledgements, isEmpty);
        expect(pendingRevision, 'revision-1');
      });
    }

    testWidgets('profile replacement before dispatch revokes the old writer', (
      tester,
    ) async {
      await authorize(tester);
      pendingToken = Completer<Map<String, String>>();
      final refresh = actions.refreshPushRegistration();
      await tester.pump();
      directory = '/fixture/other-profile';
      pendingToken!.complete(tokenPayload('revision-1'));
      await refresh;
      expect(profile.registrations, isEmpty);
      expect(acknowledgements, isEmpty);
      expect(actions.authorized, isFalse);
      expect(profile.disposals, 1);
    });

    testWidgets('manual registration acknowledges its captured revision', (
      tester,
    ) async {
      await authorize(tester);
      await actions.registerPushDevice(
        directory: directory,
        expected: _registeredSettings,
        isCurrent: () => true,
      );
      expect(acknowledgements, ['revision-1']);
      expect(pendingRevision, isNull);
    });

    testWidgets('resume and periodic passes pick up durable rotations', (
      tester,
    ) async {
      await authorize(tester);
      actions.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(pendingRevision, isNull);
      pendingRevision = 'revision-2';
      await tester.pump(const Duration(seconds: 30));
      expect(pendingRevision, isNull);
      expect(profile.registrations, hasLength(2));
    });
  });
}
