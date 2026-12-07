import 'test_lifecycle.dart';

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'backup_page_test.dart' show FakeBackupPreview;
import 'mail_actions_test.dart' show FakeWritableProfile;

class BackupWriter extends FakeWritableProfile {
  List<int>? received;
  Completer<bool>? pendingRun;
  int runs = 0;
  @override
  Future<BackupRestorePreview> previewSettingsBackup({
    required List<int> data,
  }) async {
    received = List<int>.of(data);
    return FakeBackupPreview();
  }

  @override
  Future<bool> runDueAutoBackup() async {
    runs++;
    final pending = pendingRun;
    return pending == null ? false : await pending.future;
  }
}

void main() {
  const channel = MethodChannel('pebble/test-backup-boundary');
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async =>
              call.method == 'authorizeProfileEditing' ? true : null,
        );
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets(
    'restore input is copied before asynchronous profile validation',
    (tester) async {
      final writer = BackupWriter();
      Completer<String>? gate;
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () => gate?.future ?? Future.value('/fixture'),
        openProfile: ({required profileDir}) async => writer,
      );
      await actions.authorize(expectedDirectory: '/fixture');
      await tester.pump();
      gate = Completer<String>();
      final data = Uint8List.fromList([1, 2, 3]);
      final pending = actions.previewSettingsBackup(
        directory: '/fixture',
        data: data,
        isCurrent: () => true,
      );
      data[0] = 9;
      gate.complete('/fixture');
      await pending;
      expect(writer.received, [1, 2, 3]);
      actions.dispose();
      await tester.pump();
    },
  );
  testWidgets(
    'backup timer status does not refresh mail and ignores completions after stopping',
    (tester) async {
      tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
      final writer = BackupWriter()..pendingRun = Completer<bool>();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture',
        openProfile: ({required profileDir}) async => writer,
      );
      await actions.authorize(expectedDirectory: '/fixture');
      await tester.pump();
      var mailNotifications = 0;
      actions.addListener(() => mailNotifications++);
      await actions.setAutoBackupEnabled(true);
      await tester.pump();
      expect(writer.runs, 1);
      expect(actions.backupStatus.value.running, isTrue);
      expect(mailNotifications, 0);
      await actions.setAutoBackupEnabled(false);
      writer.pendingRun!.complete(true);
      await tester.pump();
      await tester.pump();
      expect(actions.backupStatus.value, (
        enabled: false,
        running: false,
        failed: false,
      ));
      expect(mailNotifications, 0);
      actions.dispose();
      await tester.pump();
    },
  );
}
