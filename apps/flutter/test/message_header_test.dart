import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/message_header.dart';
import 'package:pebble/message_reading_theme.dart';
import 'package:pebble/rust_api.dart';

import 'support/reader_fixture.dart';

double contrast(Color foreground, Color background) {
  final ink = Color.alphaBlend(foreground, background).computeLuminance();
  final paper = background.computeLuminance();
  return (math.max(ink, paper) + 0.05) / (math.min(ink, paper) + 0.05);
}

void main() {
  test(
    'sender initials preserve graphemes and handle missing display names',
    () {
      expect(
        messageSenderInitials('Project team', 'ignored@example.invalid'),
        'PT',
      );
      expect(messageSenderInitials('', 'first.last@example.invalid'), 'FL');
      expect(messageSenderInitials('   ', 'alice@example.invalid'), 'AL');
      expect(messageSenderInitials('张小明 团队', ''), '张');
      expect(messageSenderInitials('👩🏽‍💻 Team', ''), '👩🏽‍💻T');
      expect(messageSenderInitials('e\u0301mile', ''), 'E\u0301M');
      expect(messageSenderInitials('', ''), '?');
      expect(messageSenderInitials(' -- ', ''), '?');
    },
  );

  Future<void> pumpHeader(
    WidgetTester tester, {
    MessageReadingTheme theme = MessageReadingTheme.card,
    bool dark = false,
    bool chinese = false,
    double textScale = 1,
    MessageDetail? detail,
  }) async {
    var recipientsExpanded = false;
    await tester.pumpWidget(
      CupertinoApp(
        locale: chinese ? const Locale('zh') : const Locale('en'),
        supportedLocales: const [Locale('en'), Locale('zh')],
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        theme: CupertinoThemeData(
          brightness: dark ? Brightness.dark : Brightness.light,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: CupertinoPageScaffold(
          child: SingleChildScrollView(
            child: StatefulBuilder(
              builder: (context, setState) => MessageHeader(
                detail: detail ?? readerDetail(),
                chinese: chinese,
                readingTheme: theme,
                recipientsExpanded: recipientsExpanded,
                onToggleRecipients: () => setState(() {
                  recipientsExpanded = !recipientsExpanded;
                }),
                onShowAddresses: (_, _) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final theme in MessageReadingTheme.values) {
    for (final dark in [false, true]) {
      testWidgets(
        '${theme.name} header has readable ink in ${dark ? 'dark' : 'light'} appearance',
        (tester) async {
          await pumpHeader(tester, theme: theme, dark: dark);
          final header = find.byKey(ValueKey('message-header-${theme.name}'));
          final surface =
              (tester.widget<Container>(header).decoration! as BoxDecoration)
                  .color!;
          final subject = tester.widget<Text>(
            find.byKey(const ValueKey('message-subject')),
          );
          expect(
            contrast(subject.style!.color!, surface),
            greaterThanOrEqualTo(4.5),
          );
          final identity = find.text('Project team <team@example.invalid>');
          expect(
            contrast(tester.widget<Text>(identity).style!.color!, surface),
            greaterThanOrEqualTo(4.5),
          );
          final metadataStyle = tester
              .widget<Text>(find.textContaining('To: Reader'))
              .style!;
          expect(
            contrast(metadataStyle.color!, surface),
            greaterThanOrEqualTo(4.5),
          );
          final avatar = find.byKey(const ValueKey('message-sender-avatar'));
          final avatarSurface =
              (tester.widget<Container>(avatar).decoration! as BoxDecoration)
                  .color!;
          final monogram = tester.widget<Text>(
            find.descendant(of: avatar, matching: find.byType(Text)),
          );
          expect(
            contrast(monogram.style!.color!, avatarSurface),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            subject.textAlign,
            theme == MessageReadingTheme.letter
                ? TextAlign.center
                : TextAlign.start,
          );
          expect(subject.style!.fontFamily, switch (theme) {
            MessageReadingTheme.letter => 'Georgia',
            MessageReadingTheme.claude => 'Iowan Old Style',
            _ => isNot(anyOf('Georgia', 'Iowan Old Style')),
          });
          expect(tester.takeException(), isNull);
        },
      );

      testWidgets(
        '${theme.name} wraps long Chinese envelope at maximum text in ${dark ? 'dark' : 'light'} appearance',
        (tester) async {
          tester.view.physicalSize = const Size(320, 740);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          await pumpHeader(
            tester,
            theme: theme,
            dark: dark,
            chinese: true,
            textScale: 3.2,
            detail: readerDetail(
              subject: '一封包含很长主题和完整收件信息的邮件',
              fromName: '张小明 团队',
              fromAddress: '${'sender' * 12}@example.invalid',
              toList: [
                EmailRecipient(
                  name: '项目团队',
                  address: '${'recipient' * 12}@example.invalid',
                ),
              ],
              ccList: const [],
              bccList: const [
                EmailRecipient(address: 'private@example.invalid'),
              ],
            ),
          );
          expect(find.text('张'), findsOneWidget);
          expect(find.textContaining('抄送:'), findsNothing);
          final bcc = find.text('密送: private@example.invalid');
          await tester.ensureVisible(bcc);
          await tester.pumpAndSettle();
          expect(bcc.hitTestable(), findsOneWidget);
          expect(
            tester
                .getSize(find.byKey(ValueKey('message-header-${theme.name}')))
                .width,
            lessThanOrEqualTo(320),
          );
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets('empty subject and sender use plain-text fallbacks', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pumpHeader(
      tester,
      detail: readerDetail(
        subject: ' ',
        fromName: '',
        fromAddress: '<script>@example.invalid',
        toList: const [],
        ccList: const [],
      ),
    );
    expect(find.text('(No subject)'), findsOneWidget);
    expect(find.text('<script>@example.invalid'), findsOneWidget);
    expect(find.textContaining('To:'), findsNothing);
    expect(find.textContaining('Cc:'), findsNothing);
    expect(
      tester.getSemantics(find.byKey(const ValueKey('message-subject'))),
      matchesSemantics(
        label: '(No subject)',
        isHeader: true,
        textDirection: TextDirection.ltr,
      ),
    );
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets(
    'recipient budget spans groups and ignores duplicate or empty addresses',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpHeader(
        tester,
        detail: readerDetail(
          toList: const [
            EmailRecipient(name: ' One ', address: ' one@example.invalid '),
            EmailRecipient(address: 'ONE@example.invalid'),
            EmailRecipient(address: ' '),
          ],
          ccList: const [
            EmailRecipient(address: 'copy@example.invalid'),
            EmailRecipient(address: 'other@example.invalid'),
          ],
          bccList: const [
            EmailRecipient(address: 'private@example.invalid'),
            EmailRecipient(address: '<script>@example.invalid'),
          ],
        ),
      );
      final toggle = find.byKey(const ValueKey('message-toggle-recipients'));
      expect(find.text('To: One <one@example.invalid>'), findsOneWidget);
      expect(find.textContaining('other@example.invalid'), findsOneWidget);
      expect(find.textContaining('Bcc:'), findsNothing);
      expect(find.text('Show 2 more recipients'), findsOneWidget);
      expect(tester.getSize(toggle).height, greaterThanOrEqualTo(44));
      expect(
        tester.getSemantics(toggle),
        isSemantics(
          label: 'Show 2 more recipients',
          isButton: true,
          isFocusable: true,
          hasTapAction: true,
          hasExpandedState: true,
          isExpanded: false,
        ),
      );
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(
        find.text('Bcc: private@example.invalid, <script>@example.invalid'),
        findsOneWidget,
      );
      expect(find.text('Show fewer recipients'), findsOneWidget);
      expect(tester.getSemantics(toggle), isSemantics(isExpanded: true));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.textContaining('Bcc:'), findsNothing);
      expect(find.text('Show 2 more recipients'), findsOneWidget);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );

  testWidgets(
    'three recipients need no disclosure and groups keep their own addresses',
    (tester) async {
      await pumpHeader(
        tester,
        detail: readerDetail(
          toList: const [EmailRecipient(address: 'same@example.invalid')],
          ccList: const [EmailRecipient(address: 'SAME@example.invalid')],
          bccList: const [EmailRecipient(address: 'private@example.invalid')],
        ),
      );
      expect(find.text('To: same@example.invalid'), findsOneWidget);
      expect(find.text('Cc: SAME@example.invalid'), findsOneWidget);
      expect(find.text('Bcc: private@example.invalid'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('message-toggle-recipients')),
        findsNothing,
      );
    },
  );

  for (final chinese in [false, true]) {
    testWidgets('full date includes local year and time in chinese=$chinese', (
      tester,
    ) async {
      await pumpHeader(
        tester,
        chinese: chinese,
        detail: readerDetail(
          dateSeconds:
              DateTime(2022, 1, 2, 23, 7).millisecondsSinceEpoch ~/ 1000,
        ),
      );
      final date = tester
          .widget<Text>(find.byKey(const ValueKey('message-date')))
          .data!;
      expect(date, contains('2022'));
      expect(date, endsWith('23:07'));
      if (chinese) {
        expect(date, startsWith('2022年'));
        expect(date, contains('1月2日'));
      } else {
        expect(date, contains('Jan 2 2022'));
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'out-of-range date has a localized fallback in chinese=$chinese',
      (tester) async {
        for (final seconds in [
          -9223372036854775808,
          -8640000000001,
          8640000000001,
          9223372036854775807,
        ]) {
          await pumpHeader(
            tester,
            chinese: chinese,
            detail: readerDetail(dateSeconds: seconds),
          );
          expect(
            find.text(chinese ? '日期不可用' : 'Date unavailable'),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        }
      },
    );
  }

  for (final theme in MessageReadingTheme.values) {
    for (final dark in [false, true]) {
      testWidgets(
        '${theme.name} recipient disclosure fits 320pt at 3.2x in dark=$dark',
        (tester) async {
          tester.view.physicalSize = const Size(320, 740);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          await pumpHeader(
            tester,
            theme: theme,
            dark: dark,
            chinese: true,
            textScale: 3.2,
            detail: readerDetail(
              toList: List.generate(
                4,
                (index) => EmailRecipient(
                  name: '项目成员 $index',
                  address: '${'recipient' * 10}$index@example.invalid',
                ),
              ),
              ccList: const [],
              bccList: const [
                EmailRecipient(address: 'private@example.invalid'),
              ],
            ),
          );
          final toggle = find.byKey(
            const ValueKey('message-toggle-recipients'),
          );
          final header = find.byKey(ValueKey('message-header-${theme.name}'));
          final surface =
              (tester.widget<Container>(header).decoration! as BoxDecoration)
                  .color!;
          final label = tester.widget<Text>(find.text('展开其余 2 位收件人'));
          expect(
            contrast(label.style!.color!, surface),
            greaterThanOrEqualTo(4.5),
          );
          await tester.ensureVisible(toggle);
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          final bcc = find.text('密送: private@example.invalid');
          await tester.ensureVisible(bcc);
          await tester.pumpAndSettle();
          expect(bcc.hitTestable(), findsOneWidget);
          await tester.ensureVisible(toggle);
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          expect(find.textContaining('密送:'), findsNothing);
          expect(tester.getSize(header).width, lessThanOrEqualTo(320));
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
