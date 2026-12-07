import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

class _Profile extends FakeWritableProfile {
  final lists = <(String, String?)>[];
  final copies = <(String, String)>[];
  Completer<ComposeDraft>? pendingCopy;
  @override
  Future<RemoteComposePage> listRemoteCompose({
    required String accountId,
    String? cursor,
  }) async {
    lists.add((accountId, cursor));
    return const RemoteComposePage(drafts: []);
  }

  @override
  Future<ComposeDraft> recoverRemoteCompose({
    required String accountId,
    required String remoteId,
  }) async {
    copies.add((accountId, remoteId));
    return await pendingCopy!.future;
  }
}

void main() {
  const channel = MethodChannel('pebble/test-remote-drafts');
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
    'remote drafts require authorization, current page and the original directory',
    (tester) async {
      final profile = _Profile();
      var directory = '/fixture/work';
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => directory,
        openProfile: ({required profileDir}) async => profile,
      );
      Future<RemoteComposePage> list({bool current = true}) =>
          actions.listRemoteCompose(
            directory: '/fixture/work',
            accountId: 'work',
            cursor: 'opaque',
            isCurrent: () => current,
          );
      await expectLater(list(), throwsStateError);
      expect(profile.lists, isEmpty);
      await actions.authorize();
      await tester.pump();
      await expectLater(list(current: false), throwsStateError);
      expect(profile.lists, isEmpty);
      await list();
      expect(profile.lists, [('work', 'opaque')]);
      directory = '/fixture/replaced';
      await expectLater(list(), throwsStateError);
      expect(profile.lists, hasLength(1));
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'accepted recovery retains a retiring writer and rejects stale output',
    (tester) async {
      final profile = _Profile()..pendingCopy = Completer<ComposeDraft>();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      final writing = actions.recoverRemoteCompose(
        directory: '/fixture/work',
        accountId: 'work',
        remoteId: 'remote',
        isCurrent: () => true,
      );
      final result = expectLater(writing, throwsStateError);
      await tester.pump();
      expect(profile.copies, [('work', 'remote')]);
      actions.close();
      expect(profile.disposals, 0);
      profile.pendingCopy!.complete(
        const ComposeDraft(
          draftId: 'local',
          to: [],
          cc: [],
          bcc: [],
          subject: 'copy',
          bodyText: '',
          attachments: [],
        ),
      );
      await result;
      await tester.pump();
      expect(profile.disposals, 1);
      actions.dispose();
    },
  );
}
