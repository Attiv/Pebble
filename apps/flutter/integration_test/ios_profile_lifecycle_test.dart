import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/gmail_beta_pending.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'real iOS scene exercises read only and remembered editor, then revokes',
    (tester) async {
      await tester.pumpWidget(
        const CupertinoApp(home: Text('Offline Pebble lifecycle fixture')),
      );
      await tester.runAsync(() async {
        expect(Platform.isIOS, isTrue);
        const sim = String.fromEnvironment('PEBBLE_DISPOSABLE_SIMULATOR');
        expect(sim, matches(RegExp(r'^[0-9a-fA-F-]{36}$')));
        final dir = await loadProfileDirectory();
        expect(dir, contains('/CoreSimulator/Devices/$sim/'));
        final marker = File('$dir/pebble-profile-lifecycle-synthetic');
        if (!marker.existsSync()) {
          expect(
            await profileChannel.invokeMethod<bool>('canCreateFirstProfile'),
            isTrue,
          );
          await profileChannel.invokeMethod<void>('createFirstProfile');
          marker.writeAsStringSync('empty synthetic test only', flush: true);
        }
        final id = File('$dir/.pebble-lifecycle-fixture');
        final signal = File('$dir/.pebble-lifecycle-signal');
        if (signal.existsSync()) signal.deleteSync();
        Future<void> waitFor(int phase) async {
          id.writeAsStringSync('$phase', flush: true);
          final end = DateTime.now().add(const Duration(seconds: 75));
          while (!signal.existsSync() ||
              signal.readAsStringSync() != '$phase') {
            if (DateTime.now().isAfter(end))
              fail('external app switch fixture timed out at stage $phase');
            await Future<void>.delayed(const Duration(milliseconds: 125));
          }
        }

        final a = ProfileMailActions();
        ProfileMailActions? reopened;
        const pending = NativeGmailBetaPending();
        final label = 'a' * 64, other = 'b' * 64, flow = 'p' * 43;
        try {
          final counts = await loadProfileUnreadCounts(
            directory: dir,
            accountId: null,
          );
          expect(counts.accounts, isEmpty);
          expect(await pending.save(dir, label, flow), isTrue);
          expect(await a.forgetRememberedEditing(dir), isTrue);
          expect(
            await a.authorize(expectedDirectory: dir, restoreOnly: true),
            isFalse,
          );
          await waitFor(1);
          for (
            int tries = 0;
            tries < 40 &&
                WidgetsBinding.instance.lifecycleState !=
                    AppLifecycleState.resumed;
            tries++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          expect(
            WidgetsBinding.instance.lifecycleState,
            AppLifecycleState.resumed,
          );
          expect(await pending.load(dir, label), flow);
          expect(await pending.load(dir, other), isNull);
          final countsAfterReturn = await loadProfileUnreadCounts(
            directory: dir,
            accountId: null,
          );
          expect(countsAfterReturn.accounts, isEmpty);
          expect(await a.authorize(expectedDirectory: dir), isTrue);
          expect(await a.rememberEditing(dir), isTrue);
          await waitFor(2);
          for (int i = 0; i < 160 && (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed || a.editingPaused); i++) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          expect(a.authorized, isTrue,reason:'remembered grant was lost');
          expect(a.editingPaused, isFalse,reason:'writer did not reopen after returning to the app; lifecycle='+WidgetsBinding.instance.lifecycleState.toString());
          a.close();
          await Future<void>.delayed(const Duration(milliseconds: 600));
          reopened = ProfileMailActions();
          expect(
            await reopened.authorize(expectedDirectory: dir, restoreOnly: true),
            isTrue,
          );
          expect(await reopened.forgetRememberedEditing(dir), isTrue);
          reopened.close();
          await Future<void>.delayed(const Duration(milliseconds: 600));
          expect(
            await reopened.authorize(expectedDirectory: dir, restoreOnly: true),
            isFalse,
          );
        } finally {
          try {
            await pending.clear(dir, label);
          } catch (_) {}
          try {
            await (reopened ?? a).forgetRememberedEditing(dir);
          } catch (_) {}
          reopened?.dispose();
          a.dispose();
          if (id.existsSync()) id.deleteSync();
          if (signal.existsSync()) signal.deleteSync();
        }
      });
    },
  );
}
