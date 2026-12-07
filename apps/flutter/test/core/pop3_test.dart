import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/pop3_provider.dart';
import 'package:pebble/src/core/pop3_sync.dart';

void main() {
  group('POP3 response parsing', () {
    test('UIDL lines extract numbers and uids', () {
      expect(parsePop3UidlLines('1 uid-a\r\n2 uid-b\r\n'), [
        (1, 'uid-a'),
        (2, 'uid-b'),
      ]);
      expect(() => parsePop3UidlLines('x uid-a\r\n'), throwsA(isA<Pop3Exception>()));
      expect(() => parsePop3UidlLines('1\r\n'), throwsA(isA<Pop3Exception>()));
    });
    test('LIST lines extract sizes by number', () {
      final sizes = parsePop3ListLines('1 120\r\n2 4096\r\n');
      expect(sizes[1], 120);
      expect(sizes[2], 4096);
      expect(() => parsePop3ListLines('1 big\r\n'), throwsA(isA<Pop3Exception>()));
    });
    test('command args reject line breaks', () {
      validatePop3CommandArg('POP3 username', 'user@example.com');
      expect(
        () => validatePop3CommandArg('POP3 username', 'user\r\nSTAT'),
        throwsA(isA<Pop3Exception>()),
      );
      expect(
        () => validatePop3CommandArg('POP3 password', 'pass\nQUIT'),
        throwsA(isA<Pop3Exception>()),
      );
    });
  });

  group('Pop3Config.fromJson', () {
    test('security variants and proxy', () {
      Map<String, dynamic> base(Map<String, dynamic> extra) => {
        'host': 'pop.example.com',
        'port': 995,
        'username': 'u',
        'password': 'p',
        ...extra,
      };
      expect(Pop3Config.fromJson(base({'security': 'Tls'})).security, Pop3Security.tls);
      expect(Pop3Config.fromJson(base({'security': 'starttls'})).security, Pop3Security.startTls);
      expect(Pop3Config.fromJson(base({'security': 'Plain'})).security, Pop3Security.plain);
      expect(Pop3Config.fromJson(base({'use_tls': false})).security, Pop3Security.plain);
      expect(Pop3Config.fromJson(base({})).security, Pop3Security.tls);
      final withProxy = Pop3Config.fromJson(base({
        'proxy': {'host': '127.0.0.1', 'port': 7890},
      }));
      expect(withProxy.proxyHost, '127.0.0.1');
      expect(withProxy.proxyPort, 7890);
    });
  });

  group('fetch selection and seen list', () {
    Pop3MessageRef ref(int number, String uid) =>
        Pop3MessageRef(number: number, uid: uid, size: 100);
    test('skips known uidls and keeps the newest limit, ascending', () {
      final messages = [
        ref(1, 'old-a'),
        ref(2, 'old-b'),
        ref(3, 'new-a'),
        ref(4, 'new-b'),
      ];
      final selected = selectPop3MessagesToFetch(messages, {'old-a'}, 2);
      expect(selected.map((m) => m.uid), ['new-a', 'new-b']);
      final all = selectPop3MessagesToFetch(messages, {'old-a'}, 50);
      expect(all.map((m) => m.uid), ['old-b', 'new-a', 'new-b']);
    });
    test('seen merge is a sorted union without unfetched messages', () {
      expect(mergeSeenUidls({'known-a'}, ['new-b']), ['known-a', 'new-b']);
      expect(mergeSeenUidls({'b', 'a'}, ['c', 'a']), ['a', 'b', 'c']);
    });
    test('reference collection uses both headers', () {
      final message = MailMessage(
        id: 'm1',
        accountId: 'a1',
        remoteId: 'uidl-1',
        messageIdHeader: '<current@example.com>',
        inReplyTo: '<parent@example.com>',
        referencesHeader: '<root@example.com> <parent@example.com>',
        threadId: null,
        subject: 'Re: hello',
        snippet: '',
        fromAddress: 'a@example.com',
        fromName: '',
        toList: const [],
        ccList: const [],
        bccList: const [],
        bodyText: '',
        bodyHtmlRaw: '',
        hasAttachments: false,
        isRead: false,
        isStarred: false,
        isDraft: false,
        date: 0,
        remoteVersion: null,
        isDeleted: false,
        deletedAt: null,
        createdAt: 0,
        updatedAt: 0,
      );
      expect(
        collectMessageReferenceIds(message).toSet(),
        {'<root@example.com>', '<parent@example.com>'},
      );
    });
  });
}
