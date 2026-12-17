import '../test/support/reader_fixture.dart' show readerDetail;
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/rendering.dart';
// Local-only visual smoke test. The optional host driver exports synthetic
// screenshots only, never touching a real profile or mailbox.
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/main.dart';
import 'package:pebble/rust_api.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const account = AccountSummary(
    id: 'studio',
    email: 'studio@example.invalid',
    displayName: '工作室',
    provider: 'imap',
  );
  const people = ['陈青', '林晓', '许川', '陆南'];
  const titles = ['周五的设计评审', '新刊打样已寄出', '周末去海边走走？', '十二月的工作清单'];
  const snippets = [
    '新版封面和字体样张都整理好了，周五一起看一下。',
    '两本样书今天已寄出，附上本周的印刷记录。',
    '天气不错，想约你一起去看日落。',
    '下周的交付和会议时间汇总在这里。',
  ];
  final mail = MessagePage(
    hasMore: false,
    messages: List.generate(
      4,
      (i) => MessagePreview(
        id: 'demo-$i',
        accountId: 'studio',
        subject: titles[i],
        snippet: snippets[i],
        fromName: people[i],
        fromAddress: 'person$i@example.invalid',
        dateSeconds: 1796600000 - i * 3600,
        isRead: i > 1,
        isStarred: i == 0,
        hasAttachments: i == 1,
      ),
    ),
  );
  final contacts = SavedContactPage(
    hasMore: false,
    contacts: List.generate(
      4,
      (i) => SavedContact(
        id: 'person$i',
        displayName: people[i],
        notes: '',
        isFavorite: i == 0,
        emails: [
          SavedContactEmail(
            address: 'person$i@example.invalid',
            label: '工作',
            isPrimary: true,
          ),
        ],
      ),
    ),
  );
  testWidgets('synthetic mail can navigate the mobile visual surfaces', (
    tester,
  ) async {
    final boundary=GlobalKey();
    final out=const bool.fromEnvironment('PEBBLE_MATRIX_CAPTURE')?await Directory.systemTemp.createTemp('pebble-main-gallery-'):null;
    if(out!=null)print('PEBBLE_MAIN=${out.path}');
    Future<void> capture(String name) async {
      if(out!=null){
        final r=await (boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage(pixelRatio:2);
        final d=(await r.toByteData(format:ui.ImageByteFormat.png))!;
        await File('${out.path}/$name.png').writeAsBytes(d.buffer.asUint8List(d.offsetInBytes,d.lengthInBytes));r.dispose();
      }
      if (!const bool.fromEnvironment('PEBBLE_CAPTURE_PREVIEWS')) return;
      await binding.takeScreenshot(name);
    }

    await tester.pumpWidget(
      RepaintBoundary(key:boundary,child:PebbleApp(
        locale: const Locale('zh'),
        loadAccounts: () async => const [account],
        loadFolders: (_) async => const [],
        loadMessageDetail:({required accountId,folderId,required messageId,required privacyMode})async=>readerDetail(
          accountId:accountId,id:messageId,folderId:folderId,subject:titles.first,fromName:people.first,bodyHtml:'<p>新版封面和字体样张都整理好了，周五一起看一下。</p>',attachments:const[],imagesBlocked:0,trackersBlocked:const[]),
        loadMessages: ({accountId, folderId, required offset}) async => mail,
        loadBoard: ({
          required accountId,
          required column,
          required offset,
        }) async => mail,
        loadContacts: ({query, required favoriteOnly, required offset}) async =>
            contacts,
        searchMessages: ({required accountId, required query}) async => mail,
      )),
    );
    await tester.pumpAndSettle();
    expect(find.text(titles[0]), findsOneWidget);
    await capture('02-inbox');
    if(const bool.fromEnvironment('PEBBLE_MATRIX_CAPTURE')){
      await tester.tap(find.text(titles.first).first);await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('message-subject')),findsOneWidget);
      await capture('07-reader');
      await tester.tap(find.byType(CupertinoNavigationBarBackButton));await tester.pumpAndSettle();
    }
    Future<void> tab(String name) async {
      await tester.tap(
        find
            .descendant(
              of: find.byType(CupertinoTabBar),
              matching: find.text(name),
            )
            .first,
      );
      await tester.pumpAndSettle();
    }

    await tab('看板');
    expect(find.byKey(const ValueKey('board-column-todo')), findsOneWidget);
    await capture('03-board');
    await tab('搜索');
    expect(find.byKey(const ValueKey('mail-search-query')), findsOneWidget);
    await capture('04-search');
    await tab('联系人');
    expect(find.byKey(const ValueKey('contact-person0')), findsOneWidget);
    await capture('05-contacts');
    await tab('设置');
    await capture('06-settings');
  });
}
