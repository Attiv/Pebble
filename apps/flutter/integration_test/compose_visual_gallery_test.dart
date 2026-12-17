import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/compose_navigation.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

class _GalleryActions extends ProfileMailActions {
  @override
  bool get authorized => true;
  @override
  Future<bool> authorize({
    String? expectedDirectory,
    bool restoreOnly = false,
    bool autoStartSync = false,
  }) async => true;
  @override
  Future<SavedEmailSignature> getEmailSignature({
    required String directory,
    required String accountId,
    required bool Function() isCurrent,
  }) async => const SavedEmailSignature(bodyText: '');
}

const account = AccountSummary(
  id: 'synthetic',
  email: 'studio@example.invalid',
  provider: 'imap',
  displayName: 'Pebble 工作室',
);
const draft = ComposeDraft(
  to: ['editor@example.invalid', 'print@example.invalid'],
  cc: ['review@example.invalid'],
  bcc: [],
  subject: '周五的样刊确认',
  bodyText: '林晓，你好：\n\n样刊和配色表已经整理好了。请在周五下午前看看封面、第二页图例，以及印刷备注里的两处更新。\n\n有需要调整的地方，直接回复这封邮件就好。\n\n谢谢！\n陈青',
  attachments: [
    ComposeFile(id: 'pdf', filename: '样刊-颜色与印刷备注.pdf', size: 410624),
  ],
);
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('isolated production compose route and rendered editor', (
    t,
  ) async {
    final gallery = _GalleryActions();
    addTearDown(gallery.dispose);
    final name = const String.fromEnvironment('GALLERY_NAME');
    final location = const String.fromEnvironment('GALLERY_DIRECTORY');
    expect(name, isNotEmpty);
    expect(location, isNotEmpty);
    // This explicitly does not mount Pebble's real profile/root.
    final key = GlobalKey();
    final temp = await Directory.systemTemp.createTemp(
      'pebble-compose-gallery-',
    );
    addTearDown(() => temp.delete(recursive: true));
    for (final theme in [Brightness.light, Brightness.dark]) {
      await t.pumpWidget(
        RepaintBoundary(
          key: key,
          child: CupertinoApp(
            key: ValueKey(theme),
            debugShowCheckedModeBanner: false,
            locale: const Locale('zh'),
            supportedLocales: const [Locale('zh')],
            localizationsDelegates: GlobalCupertinoLocalizations.delegates,
            theme: CupertinoThemeData(brightness: theme),
            home: Builder(
              builder: (c) => CupertinoPageScaffold(
                child: Center(
                  child: CupertinoButton(
                    onPressed: () => openComposePage(
                      context: c,
                      directory: temp.path,
                      actions: gallery,
                      account: account,
                      initial: draft,
                    ),
                    child: const Text('Fixture'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('Fixture'));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('compose-subject')), findsOneWidget);
      expect(find.byKey(const ValueKey('compose-body')), findsOneWidget);
      final boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final img = await boundary.toImage(
        pixelRatio: Platform.isMacOS ? 1.5 : 2,
      );
      final bytes = (await img.toByteData(format: ui.ImageByteFormat.png))!
          .buffer
          .asUint8List();
      img.dispose();
      if (Platform.isIOS && const bool.fromEnvironment('GALLERY_STDOUT')) {
        // flutter test removes the disposable application after exit. Output synthetic
        // screenshots in bounded lines so the host can save them afterwards.
        final encoded = base64Encode(bytes);
        for (var i = 0; i < encoded.length; i += 720) {
          final end = i + 720 < encoded.length ? i + 720 : encoded.length;
          print(
            'PEB_COMPOSE_${theme.name.toUpperCase()}_$i:${encoded.substring(i, end)}',
          );
        }
      }
      final output = Platform.isMacOS
          ? location
          : '${Directory.systemTemp.path}/pebble-compose-frames';
      await Directory(output).create(recursive: true);
      await File('$output/${name}-${theme.name}.png').writeAsBytes(bytes);
    }
  });
}
