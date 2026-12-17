import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/ios_gmail_receive.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/main.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/sync_mode_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

class _NoEditor extends ProfileMailActions {
  int fullGrants = 0;
  @override
  Future<bool> authorize({
    String? expectedDirectory,
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) async {
    if (!restoreOnly) fullGrants++;
    return false;
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Gmail receive from cold start, manual opt-in and foreground; never grants editing',
    (t) async {
      const sim = String.fromEnvironment('PEBBLE_DISPOSABLE_SIMULATOR');
      const cold = bool.fromEnvironment('PEBBLE_RECEIVE_RELAUNCH');
      const osCycle = bool.fromEnvironment('PEBBLE_TEST_OS_FOREGROUND');
      expect(sim, matches(RegExp(r'^[a-fA-F0-9-]{36}$')));
      final dir = await loadProfileDirectory();
      expect(dir, contains('/CoreSimulator/Devices/$sim/'));
      final marker = File('$dir/pebble-test-receive-synthetic');
      if (!cold) {
        if (!await marker.exists()) {
          expect(
            await profileChannel.invokeMethod<bool>('canCreateFirstProfile'),
            true,
          );
          await profileChannel.invokeMethod<void>('createFirstProfile');
          final db = sqlite3.open('$dir/db/pebble.db');
          for (final id in ['fixture-a', 'fixture-b']) {
            db.execute(
              "INSERT INTO accounts(id,email,display_name,provider,oauth_subject,auth_data,created_at,updated_at) VALUES(?,?,?,'gmail',?,X'01',1,1)",
              [id, '$id@example.invalid', id, 'subject-$id'],
            );
          }
          db.dispose();
          await marker.writeAsString('synthetic');
        }
        final reset = sqlite3.open('$dir/db/pebble.db');
        try {
          expect(
            reset
                .select(
                  "SELECT count(*) AS n FROM accounts WHERE id NOT IN ('fixture-a','fixture-b')",
                )
                .first['n'],
            0,
          );
          reset.execute("DELETE FROM messages WHERE account_id='fixture-a'");
          reset.execute(
            "UPDATE accounts SET sync_state=NULL WHERE id='fixture-a'",
          );
        } finally {
          reset.dispose();
        }
        await iosGmailReceive.choose(dir, 'fixture-a', 'off');
      } else {
        expect(await marker.exists(), true);
        expect(await iosGmailReceive.enabled(dir, 'fixture-a'), true);
      }
      int next = cold ? 3 : 1, requests = 0;
      bool reject = false;
      final ops = <String>[];
      // Forward consent/profile operations to the genuine Swift plugin; only
      // replace terminal network GET responses with controlled Gmail REST data.
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(profileChannel, (call) async {
        if (call.method.startsWith('gmailReceive')) ops.add(call.method);
        if (call.method == 'gmailReceiveGet') {
          final a = call.arguments as Map;
          requests++;
          if (a['accountId'] != 'fixture-a')
            throw StateError('Fixture received different account');
          if (reject) throw PlatformException(code: 'reconnect');
          final url = Uri.parse(a['url'] as String),
              last = Uri.parse(a['url'] as String).pathSegments.last;
          dynamic result;
          if (last == 'labels') {
            result = {
              'labels': [
                {'id': 'INBOX', 'name': 'Inbox', 'type': 'system'},
              ],
            };
          } else if (last == 'profile') {
            result = {
              'emailAddress': 'fixture-a@example.invalid',
              'historyId': '$next',
            };
          } else if (last == 'history') {
            result = {
              'historyId': '$next',
              'history': [
                if (int.parse(url.queryParameters['startHistoryId']!) < next)
                  {
                    'messagesAdded': [
                      {
                        'message': {'id': 'g$next'},
                      },
                    ],
                  },
              ],
            };
          } else if (last == 'messages') {
            result = {
              'messages': [
                if (url.queryParameters['labelIds'] == 'INBOX')
                  {'id': 'g$next'},
              ],
            };
          } else if (last.startsWith('g')) {
            result = {
              'id': last,
              'threadId': 't$last',
              'labelIds': ['INBOX', 'UNREAD'],
              'internalDate': '1760000000000',
              'snippet': 'Synthetic',
              'payload': {
                'mimeType': 'text/plain',
                'headers': [
                  {'name': 'From', 'value': 'Fake <sender@example.invalid>'},
                  {'name': 'Subject', 'value': 'Synthetic $last'},
                ],
                'body': {'data': 'dGVzdA'},
              },
            };
          } else {
            throw StateError('Unexpected test path');
          }
          return {
            'status': 200,
            'body': Uint8List.fromList(utf8.encode(jsonEncode(result))),
          };
        }
        final output = Completer<ByteData?>();
        ui.PlatformDispatcher.instance.sendPlatformMessage(
          profileChannel.name,
          const StandardMethodCodec().encodeMethodCall(call),
          output.complete,
        );
        final bytes = await output.future;
        return bytes == null
            ? null
            : const StandardMethodCodec().decodeEnvelope(bytes);
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(profileChannel, null),
      );
      final actions = _NoEditor();
      await t.pumpWidget(
        PebbleApp(
          locale: const Locale('en'),
          syncActions: actions,
          loadSyncAccounts: loadProfileSyncAccounts,
          loadUnreadCounts: loadProfileUnreadCounts,
        ),
      );
      Future<void> wait(bool Function() test) async {
        for (int n = 0; n < 130; n++) {
          await t.pump(const Duration(milliseconds: 85));
          if (test()) return;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(
          test(),
          true,
          reason:
              'synthetic stage: requests=$requests ops=$ops active=${binding.lifecycleState} enabled=${await iosGmailReceive.enabled(dir, "fixture-a")} labels=${find.byType(Text).evaluate().map((e) => (e.widget as Text).data).where((e) => e?.contains("Sync") == true || e?.contains("sync") == true).toList()}',
        );
      }

      int cached(String remote) {
        final db = sqlite3.open('$dir/db/pebble.db', mode: OpenMode.readOnly);
        try {
          return db.select(
                'SELECT count(*) AS n FROM messages WHERE account_id=? AND remote_id=?',
                ['fixture-a', remote],
              ).first['n']
              as int;
        } finally {
          db.dispose();
        }
      }

      await wait(
        () => find
            .byKey(const ValueKey('account-fixture-a'))
            .evaluate()
            .isNotEmpty,
      );
      Future<void> tap(Finder f) async {
        await t.ensureVisible(f.first);
        await t.tap(f.first);
        await t.pumpAndSettle();
      }

      await tap(find.byKey(const ValueKey('account-fixture-a')));
      final sync = find.byKey(const ValueKey('sync-selected-mailbox'));
      void cycle() {
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          binding.handleAppLifecycleStateChanged(state);
        }
      }

      if (!cold) {
        expect(requests, 0);
        await tap(sync);
        await tap(find.text('Cancel'));
        expect(requests, 0);
        await tap(sync);
        await tap(find.text('Allow automatic receive'));
      }
      await wait(() => cached('g$next') == 1);
      await wait(() => find.text('Synthetic g$next').evaluate().isNotEmpty);
      expect(await iosGmailReceive.enabled(dir, 'fixture-a'), true);
      expect(await iosGmailReceive.enabled(dir, 'fixture-b'), false);
      expect(actions.fullGrants, 0);
      await expectLater(
        profileChannel.invokeMethod<String>('getMasterDekHex'),
        throwsA(isA<PlatformException>()),
      );
      if (!cold) {
        await wait(() => find.text('Mailbox synced.').evaluate().isNotEmpty);
        next = 2;
        if (osCycle) {
          await File('$dir/test-await-external-background')
              .writeAsString('ready');
        } else {
          cycle();
        }
        await wait(() => cached('g2') == 1);
        await wait(() => find.text('Synthetic g2').evaluate().isNotEmpty);
        expect(find.text('How should this Gmail receive mail?'), findsNothing);
        await t.pumpAndSettle();
        reject = true;
        await tap(sync);
        await wait(
          () => find
              .textContaining('Google sign-in expired')
              .evaluate()
              .isNotEmpty,
        );
      } else {
        final countBefore = requests;
        await SyncModePreferences().save(
          dir,
          RealtimeMode.manual,
          isCurrent: () => true,
        );
        cycle();
        await Future<void>.delayed(const Duration(milliseconds: 550));
        await t.pump();
        expect(requests, countBefore);
        await iosGmailReceive.choose(dir, 'fixture-a', 'off');
        await SyncModePreferences().save(
          dir,
          RealtimeMode.balanced,
          isCurrent: () => true,
        );
        next = 4;
        cycle();
        await Future<void>.delayed(const Duration(milliseconds: 550));
        await t.pump();
        expect(cached('g4'), 0);
      }
      expect(actions.fullGrants, 0);
      await t.pumpWidget(const SizedBox.shrink());
      actions.dispose();
    },
  );
}
