import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/profile_editing_consent.dart';

class _FakeNative {
  final remembered = <String>{};
  int persisted = 0;
}

class _Actions extends ProfileMailActions {
  _Actions(this.fake, this.dir) : super(loadDirectory: () async => dir);
  final _FakeNative fake;
  final String dir;
  bool session = false;
  @override
  bool get supportsRememberedEditing => true;
  @override
  bool get authorized => session;
  @override
  Future<bool> authorize({
    String? expectedDirectory,
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) async {
    expect(expectedDirectory, dir);
    if (restoreOnly && !fake.remembered.contains(dir)) return false;
    return session = true;
  }

  @override
  Future<bool> rememberEditing(String wanted) async {
    if (!session || wanted != dir) return false;
    fake.persisted++;
    return fake.remembered.add(dir);
  }

  @override
  Future<bool> forgetRememberedEditing(String wanted) async =>
      wanted == dir && fake.remembered.remove(dir);
}

void main() {
  testWidgets('only an explicit scoped remember survives another session', (
    t,
  ) async {
    final fake = _FakeNative();
    int granted = 0;
    Future<void> show(_Actions actions) async {
      addTearDown(actions.dispose);
      await t.pumpWidget(
        CupertinoApp(
          key: ObjectKey(actions),
          home: Builder(
            builder: (c) => CupertinoButton(
              onPressed: () async {
                if (await allowProfileChanges(
                  context: c,
                  actions: actions,
                  directory: actions.dir,
                  isCurrent: () => c.mounted,
                )) {
                  granted++;
                }
              },
              child: const Text('Request edit'),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
    }

    Future<void> ask() async {
      await t.tap(find.text('Request edit'));
      await t.pumpAndSettle();
    }

    Future<void> select(String title) async {
      await t.tap(find.text(title));
      await t.pumpAndSettle();
    }

    await show(_Actions(fake, '/test-one'));
    await ask();
    await select('Cancel');
    expect(granted, 0);
    expect(fake.persisted, 0);
    await ask();
    await select('Just this time');
    expect(granted, 1);
    expect(fake.persisted, 0);
    await show(_Actions(fake, '/test-one'));
    await ask();
    expect(find.text('Allow editing this profile?'), findsOneWidget);
    await select('Allow and remember on this device');
    expect(granted, 2);
    expect(fake.persisted, 1);
    final reopened = _Actions(fake, '/test-one');
    await show(reopened);
    await ask();
    expect(find.text('Allow editing this profile?'), findsNothing);
    expect(granted, 3);
    expect(fake.persisted, 1);
    await show(_Actions(fake, '/test-two'));
    await ask();
    expect(find.text('Allow editing this profile?'), findsOneWidget);
    await select('Cancel');
    await reopened.forgetRememberedEditing('/test-one');
    await show(_Actions(fake, '/test-one'));
    await ask();
    expect(find.text('Allow editing this profile?'), findsOneWidget);
  });
}
