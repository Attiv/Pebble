import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/privacy.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

List<String> splitSchema(String sql) {
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in sql.split('\n')) {
    if (line.trim().startsWith('--')) continue;
    buffer.writeln(line);
    if (line.contains('CREATE TRIGGER')) inTrigger = true;
    if (inTrigger) {
      if (line.trim() == 'END;') {
        statements.add(buffer.toString());
        buffer.clear();
        inTrigger = false;
      }
    } else if (line.trim().endsWith(';')) {
      statements.add(buffer.toString());
      buffer.clear();
    }
  }
  final rest = buffer.toString().trim();
  if (rest.isNotEmpty) statements.add(rest);
  return statements;
}

const guard = PrivacyGuard();

void main() {
  group('tracker', () {
    test('known tracker domains', () {
      expect(isKnownTracker('tracking.mailchimp.com'), isTrue);
      expect(isKnownTracker('t.hubspot.com'), isTrue);
      expect(isKnownTracker('email.sendgrid.net'), isTrue);
      expect(isKnownTracker('example.com'), isFalse);
      expect(isKnownTracker('google.com'), isFalse);
    });

    test('tracking pixel detection', () {
      expect(isTrackingPixel('1', '1'), isTrue);
      expect(isTrackingPixel('0', '0'), isTrue);
      expect(isTrackingPixel('100', '50'), isFalse);
      expect(isTrackingPixel(null, null), isFalse);
      expect(isTrackingPixel('1', null), isTrue);
      expect(isTrackingPixel(null, '0'), isTrue);
    });
  });

  group('sanitizer', () {
    test('preserves inline png in all privacy modes', () {
      const source =
          'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX1sAAAAASUVORK5CYII=';
      for (final mode in [
        const PrivacyStrict(),
        const PrivacyLoadOnce(),
        const PrivacyOff(),
        const PrivacyTrustedSender('sender@example.com'),
      ]) {
        final result =
            guard.renderMessageHtml('<img width="200" src="$source">', '', mode);
        expect(result.html, contains(source));
        expect(result.imagesBlocked, 0);
        expect(result.trackersBlocked, isEmpty);
      }
    });

    test('rejects unsafe data image sources', () {
      for (final source in [
        'data:text/html;base64,PHNjcmlwdD4=',
        'data:image/svg+xml;base64,PHN2Zz4=',
        'data:image/png,not-base64',
        'data:image/png;base64,',
        'data:image/png;base64,<>',
      ]) {
        for (final mode in [const PrivacyStrict(), const PrivacyOff()]) {
          final result =
              guard.renderSafeHtml('<img src="$source">', mode);
          expect(result.html, isNot(contains('src=')), reason: result.html);
        }
      }
    });

    test('rejects data urls outside image sources', () {
      const html =
          '<a href="data:image/png;base64,aGVsbG8=">Open</a><blockquote cite="DATA:text/html;base64,aGVsbG8=">Quote</blockquote>';
      final result = guard.renderSafeHtml(html, const PrivacyOff());
      expect(result.html, isNot(contains('href=')));
      expect(result.html, isNot(contains('cite=')));
    });

    test('removes script tags', () {
      final result = guard.renderSafeHtml(
        "<p>Hello</p><script>alert('xss')</script><p>World</p>",
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('script')));
      expect(result.html, isNot(contains('alert')));
      expect(result.html, contains('Hello'));
      expect(result.html, contains('World'));
    });

    test('removes event handlers', () {
      final result = guard.renderSafeHtml(
        '<p onmouseover="alert(1)">Hello</p>',
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('onmouseover')));
      expect(result.html, contains('Hello'));
    });

    test('blocks javascript urls', () {
      final result = guard.renderSafeHtml(
        '<a href="javascript:alert(1)">Click me</a>',
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('javascript:')));
      expect(result.html, contains('Click me'));
    });

    test('removes iframe tags', () {
      final result = guard.renderSafeHtml(
        '<p>Before</p><iframe src="https://evil.com">content</iframe><p>After</p>',
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('iframe')));
      expect(result.html, contains('Before'));
      expect(result.html, contains('After'));
    });

    test('removes style tags in strict mode', () {
      final result = guard.renderSafeHtml(
        '<p>Hello</p><style>body { color: red; }</style><p>World</p>',
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('<style>')));
      expect(result.html, isNot(contains('color: red')));
      expect(result.html, contains('Hello'));
      expect(result.html, contains('World'));
    });

    test('blocks tracking pixel', () {
      final result = guard.renderSafeHtml(
        '<p>Hello</p><img src="https://tracker.example.com/pixel.gif" width="1" height="1"><p>World</p>',
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('tracker.example.com')));
      expect(result.trackersBlocked, hasLength(1));
      expect(result.trackersBlocked[0].trackerType, 'pixel');
      expect(result.trackersBlocked[0].domain, 'tracker.example.com');
    });

    test('blocks known tracker domain', () {
      final result = guard.renderSafeHtml(
        '<p>Hello</p><img src="https://tracking.mailchimp.com/open.gif" width="100" height="50"><p>World</p>',
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('mailchimp.com')));
      expect(result.trackersBlocked, hasLength(1));
      expect(result.trackersBlocked[0].trackerType, 'domain');
    });

    test('blocks external images in strict mode', () {
      final result = guard.renderSafeHtml(
        '<p>Hello</p><img src="https://example.com/photo.jpg"><p>World</p>',
        const PrivacyStrict(),
      );
      expect(result.html, contains('blocked-image'));
      expect(result.imagesBlocked, 1);
    });

    test('allows images in load once mode', () {
      final result = guard.renderSafeHtml(
        '<p>Hello</p><img src="https://example.com/photo.jpg"><p>World</p>',
        const PrivacyLoadOnce(),
      );
      expect(result.html, contains('https://example.com/photo.jpg'));
      expect(result.imagesBlocked, 0);
    });

    test(
      'network-path newsletter images are inert until consent and usable after',
      () {
        const raw =
            '<img src="//pictures.example.test/banner.png?a=1&amp;b=2" '
            'width="320" height="80">';
        final strict = guard.renderMessageHtml(raw, '', const PrivacyStrict());
        expect(strict.html, isNot(contains('<img')));
        expect(strict.imagesBlocked, 1);
        final allowed = guard.renderMessageHtml(
          raw,
          '',
          const PrivacyLoadOnce(),
        );
        expect(
          allowed.html,
          contains(
            'src="https://pictures.example.test/banner.png?a=1&amp;b=2"',
          ),
        );
        expect(allowed.imagesBlocked, 0);
      },
    );

    test(
      'srcset-only newsletter images use a single policy-checked source',
      () {
        const raw =
            '<img srcset="//pictures.example.test/cover,a.png 320w, '
            'https://other.example.test/resized.png 720w" alt="Cover">';
        final strict = guard.renderMessageHtml(raw, '', const PrivacyStrict());
        expect(strict.imagesBlocked, 1);
        expect(strict.html, isNot(contains('<img')));
        final allowed = guard.renderMessageHtml(
          raw,
          '',
          const PrivacyLoadOnce(),
        );
        expect(
          allowed.html,
          contains('src="https://pictures.example.test/cover,a.png"'),
        );
        expect(allowed.html, isNot(contains('other.example.test')));
        expect(allowed.html, isNot(contains('srcset')));
      },
    );

    test('newsletter image fallbacks do not grant tracker or unsafe sources', () {
      for (final raw in [
        '<img src="//tracking.mailchimp.com/open.gif">',
        '<img srcset="//tracking.mailchimp.com/open.gif 1x">',
        '<img width="1" height="1" srcset="//pictures.example.test/pixel 1x">',
        '<img src="//tracking.mailchimp.com/open.gif" srcset="//pictures.example.test/a 1x">',
      ]) {
        final rendered = guard.renderMessageHtml(
          raw,
          '',
          const PrivacyLoadOnce(),
        );
        expect(rendered.html, isNot(contains('<img')), reason: raw);
        expect(rendered.trackersBlocked, hasLength(1), reason: raw);
      }
      for (final candidate in [
        'file:///example.png',
        'cid:missing',
        'javascript:void(0)',
        '/no-base.png',
        'https:///missing-host.png',
        'https://account:secret@example.test/a.png',
      ]) {
        final rendered = guard.renderMessageHtml(
          '<img srcset="$candidate 1x">',
          '',
          const PrivacyLoadOnce(),
        );
        expect(rendered.html, isNot(contains('src=')), reason: candidate);
      }
      final existing = guard.renderMessageHtml(
        '<img src="https://pictures.example.test/original" '
            'srcset="//other.example.test/alternate 2x">',
        '',
        const PrivacyLoadOnce(),
      );
      expect(
        existing.html,
        contains('src="https://pictures.example.test/original"'),
      );
      expect(existing.html, isNot(contains('other.example.test')));
    });

    test('still blocks trackers in load once mode', () {
      final result = guard.renderSafeHtml(
        '<img src="https://tracking.mailchimp.com/open.gif" width="100" height="50">',
        const PrivacyLoadOnce(),
      );
      expect(result.html, isNot(contains('mailchimp.com')));
      expect(result.trackersBlocked, hasLength(1));
    });

    test('trusted sender loads tracking pixels', () {
      final result = guard.renderSafeHtml(
        '<p>Hello</p><img src="https://tracker.example.com/pixel.gif" width="1" height="1"><p>World</p>',
        const PrivacyTrustedSender('trusted@example.com'),
      );
      expect(result.html, contains('tracker.example.com'));
      expect(result.trackersBlocked, isEmpty);
      expect(result.imagesBlocked, 0);
    });

    test('trusted sender loads known tracker domains', () {
      final result = guard.renderSafeHtml(
        '<p>Hello</p><img src="https://tracking.mailchimp.com/open.gif" width="100" height="50"><p>World</p>',
        const PrivacyTrustedSender('trusted@example.com'),
      );
      expect(result.html, contains('mailchimp.com'));
      expect(result.trackersBlocked, isEmpty);
      expect(result.imagesBlocked, 0);
    });

    test('load once keeps blocking pixels while loading photos', () {
      final result = guard.renderSafeHtml(
        '<img src="https://tracker.example.com/pixel.gif" width="1" height="1"><img src="https://example.com/photo.jpg" width="640" height="480">',
        const PrivacyLoadOnce(),
      );
      expect(result.html, isNot(contains('tracker.example.com')));
      expect(result.html, contains('https://example.com/photo.jpg'));
      expect(result.trackersBlocked, hasLength(1));
      expect(result.imagesBlocked, 0);
    });

    test('trusted sender allows non-tracker remote images', () {
      final result = guard.renderSafeHtml(
        '<img src="https://example.com/photo.jpg" width="640" height="480">',
        const PrivacyTrustedSender('trusted@example.com'),
      );
      expect(result.html, contains('https://example.com/photo.jpg'));
      expect(result.trackersBlocked, isEmpty);
      expect(result.imagesBlocked, 0);
    });

    test('removes svg with event handlers', () {
      final result = guard.renderSafeHtml(
        '<p>Before</p><svg onload="alert(1)"><circle r="10"/></svg><p>After</p>',
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('onload')));
      expect(result.html, isNot(contains('svg')));
      expect(result.html, contains('Before'));
      expect(result.html, contains('After'));
    });

    test('blocks css url exfiltration', () {
      final result = guard.renderSafeHtml(
        "<p style=\"background: url('https://evil.com/steal')\">text</p>",
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('evil.com')));
    });

    test('blocks escaped css url exfiltration', () {
      final result = guard.renderSafeHtml(
        "<p style=\"background: u\\72l('https://evil.com/steal')\">text</p>",
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('evil.com')));
    });

    test('blocks css import in style attribute', () {
      final result = guard.renderSafeHtml(
        "<div style=\"@import url('https://evil.com/exfil.css')\">text</div>",
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('evil.com')));
    });

    test('allows safe css properties', () {
      final result = guard.renderSafeHtml(
        '<p style="color: red; font-size: 14px; margin: 10px">text</p>',
        const PrivacyStrict(),
      );
      expect(result.html, contains('color: red'));
      expect(result.html, contains('font-size: 14px'));
    });

    test('allows safe background shorthand for email buttons', () {
      final result = guard.renderSafeHtml(
        '<a style="background: #f38020; color: #ffffff; border: 1px solid #f38020">Open dashboard</a>',
        const PrivacyStrict(),
      );
      expect(result.html, contains('background: #f38020'));
      expect(result.html, contains('color: #ffffff'));
    });

    test('preserves hidden preheader clipping styles', () {
      final result = guard.renderSafeHtml(
        '<div style="max-width:0px;max-height:0px;overflow-x:hidden;overflow-y:hidden;visibility:hidden;opacity:0">preview</div>',
        const PrivacyStrict(),
      );
      expect(result.html, contains('max-width:0px'));
      expect(result.html, contains('max-height:0px'));
      expect(result.html, contains('overflow-x:hidden'));
      expect(result.html, contains('overflow-y:hidden'));
      expect(result.html, contains('visibility:hidden'));
      expect(result.html, contains('opacity:0'));
    });

    test('uses body fragment from full documents', () {
      final result = guard.renderSafeHtml(
        '<html><head><title>Leaked subject</title><style>p{color:red}</style></head><body><p>Visible body</p></body></html>',
        const PrivacyStrict(),
      );
      expect(result.html, contains('Visible body'));
      expect(result.html, isNot(contains('Leaked subject')));
      expect(result.html, isNot(contains('p{color:red}')));
    });

    test('drops title text from fragment documents', () {
      final result = guard.renderSafeHtml(
        '<!doctype html><title>Leaked subject</title><div>Visible body</div>',
        const PrivacyLoadOnce(),
      );
      expect(result.html, contains('Visible body'));
      expect(result.html, isNot(contains('Leaked subject')));
    });

    test('preserves body container styles', () {
      final result = guard.renderSafeHtml(
        '<html><body style="margin:0; padding:48px 0; background-color:#e6e9ed">'
        '<table style="border-radius:20px; background-color:#ffffff"><tr><td>Visible body</td></tr></table>'
        '</body></html>',
        const PrivacyLoadOnce(),
      );
      expect(result.html, contains('pebble-email-body'));
      expect(result.html, contains('padding:48px 0'));
      expect(result.html, contains('background-color:#e6e9ed'));
      expect(result.html, contains('border-radius:20px'));
      expect(result.html, contains('Visible body'));
    });

    test('load once preserves embedded styles without leaking head text',
        () {
      final result = guard.renderSafeHtml(
        '<html><head><title>Leaked subject</title><style>.hero{color:red}</style></head><body><style>.cta{font-weight:bold}</style><p class="hero cta">Visible body</p></body></html>',
        const PrivacyLoadOnce(),
      );
      expect(result.html, contains('<style>'));
      expect(result.html, contains('.hero{color:red}'));
      expect(result.html, contains('.cta{font-weight:bold}'));
      expect(result.html, contains('Visible body'));
      expect(result.html, isNot(contains('Leaked subject')));
    });

    test('load once drops external stylesheet links', () {
      final result = guard.renderSafeHtml(
        '<html><head><link rel="stylesheet" href="https://cdn.example.com/mail.css"></head><body><p>Visible body</p></body></html>',
        const PrivacyLoadOnce(),
      );
      expect(result.html, isNot(contains('cdn.example.com')));
      expect(result.html, isNot(contains('<link')));
      expect(result.html, contains('Visible body'));
    });

    test('trusted sender drops external stylesheet links', () {
      final result = guard.renderSafeHtml(
        '<html><head><link rel="stylesheet" href="https://cdn.example.com/mail.css"></head><body><p>Visible body</p></body></html>',
        const PrivacyTrustedSender('trusted@example.com'),
      );
      expect(result.html, isNot(contains('cdn.example.com')));
      expect(result.html, isNot(contains('<link')));
      expect(result.html, contains('Visible body'));
    });

    test('load once filters remote loads from embedded style tags', () {
      final result = guard.renderSafeHtml(
        '<html><head><style>@import url("https://cdn.example.com/mail.css"); .hero{color:red} .tracking{background:url("https://tracker.example.com/pixel")}</style></head><body><p class="hero tracking">Visible body</p></body></html>',
        const PrivacyLoadOnce(),
      );
      expect(result.html, contains('.hero{color:red}'));
      expect(result.html, isNot(contains('@import')));
      expect(result.html, isNot(contains('cdn.example.com')));
      expect(result.html, isNot(contains('tracker.example.com')));
    });

    test('off preserves external stylesheet links', () {
      final result = guard.renderSafeHtml(
        '<html><head><link rel="stylesheet" href="https://cdn.example.com/mail.css"></head><body><p>Visible body</p></body></html>',
        const PrivacyOff(),
      );
      expect(result.html, contains('rel="stylesheet"'));
      expect(result.html, contains('https://cdn.example.com/mail.css'));
      expect(result.html, contains('Visible body'));
    });

    test('off preserves remote loads in embedded style tags', () {
      final result = guard.renderSafeHtml(
        '<html><head><style>@import url("https://cdn.example.com/mail.css"); .tracking{background:url("https://tracker.example.com/pixel")}</style></head><body><p class="tracking">Visible body</p></body></html>',
        const PrivacyOff(),
      );
      expect(result.html, contains('@import'));
      expect(result.html, contains('cdn.example.com'));
      expect(result.html, contains('tracker.example.com'));
    });

    test('blocks position properties', () {
      final result = guard.renderSafeHtml(
        '<div style="position: fixed; top: 0; left: 0; z-index: 9999">overlay</div>',
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('position')));
      expect(result.html, isNot(contains('z-index')));
    });

    test('img tag end respects quoted gt', () {
      final result = guard.renderSafeHtml(
        '<p>Before</p><img alt="hi>there" src="https://tracking.mailchimp.com/open.gif" width="100" height="50"><p>After</p>',
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('mailchimp.com')));
      expect(result.trackersBlocked, hasLength(1));
    });

    test('data-src is not treated as src', () {
      final result = guard.renderSafeHtml(
        '<img data-src="https://example.com/local.jpg" src="https://tracking.mailchimp.com/open.gif" width="100" height="50">',
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('mailchimp.com')));
      expect(result.trackersBlocked, hasLength(1));
    });
  });

  group('linkify', () {
    test('linkifies plain text urls and emails', () {
      final result = guard.renderMessageHtml(
        '',
        'Visit https://example.com/path and contact support@example.com.',
        const PrivacyStrict(),
      );
      expect(
        result.html,
        contains(
            '<a href="https://example.com/path" target="_blank" rel="noopener noreferrer">https://example.com/path</a>'),
      );
      expect(
        result.html,
        contains(
            '<a href="mailto:support@example.com" target="_blank" rel="noopener noreferrer">support@example.com</a>'),
      );
      expect(result.html, contains('<pre'));
    });

    test('linkifies html text nodes', () {
      final result = guard.renderMessageHtml(
        '<p>Open https://example.com or mail team@example.org</p>',
        '',
        const PrivacyStrict(),
      );
      expect(
        result.html,
        contains(
            '<a href="https://example.com" target="_blank" rel="noopener noreferrer">https://example.com</a>'),
      );
      expect(
        result.html,
        contains(
            '<a href="mailto:team@example.org" target="_blank" rel="noopener noreferrer">team@example.org</a>'),
      );
    });

    test('does not double escape ampersands in urls', () {
      final html = guard.renderMessageHtml(
        '<p>Copy this link: https://example.com/wp-login.php?login=a&amp;key=b&amp;action=rp</p>',
        '',
        const PrivacyStrict(),
      );
      expect(html.html, isNot(contains('&amp;amp;')));
      expect(
        html.html,
        contains(
            '<a href="https://example.com/wp-login.php?login=a&amp;key=b&amp;action=rp" target="_blank" rel="noopener noreferrer">https://example.com/wp-login.php?login=a&amp;key=b&amp;action=rp</a>'),
      );

      final text = guard.renderMessageHtml(
        '',
        'Copy this link: https://example.com/wp-login.php?login=a&key=b&action=rp',
        const PrivacyStrict(),
      );
      expect(text.html, isNot(contains('&amp;amp;')));
      expect(
        text.html,
        contains(
            '<a href="https://example.com/wp-login.php?login=a&amp;key=b&amp;action=rp" target="_blank" rel="noopener noreferrer">https://example.com/wp-login.php?login=a&amp;key=b&amp;action=rp</a>'),
      );
    });

    test('linkify still works around common entities', () {
      final result = guard.renderMessageHtml(
        '<p>Visit https://example.com/a?x=1&amp;y=2&nbsp;now &copy; 2026 &#169;</p>',
        '',
        const PrivacyStrict(),
      );
      expect(result.html, isNot(contains('&amp;amp;')));
      expect(result.html, contains('<a href="https://example.com/a?x=1&amp;y=2"'));
      expect(
        result.html.contains('\u00A9') ||
            result.html.contains('&copy;') ||
            result.html.contains('&#169;'),
        isTrue,
        reason: result.html,
      );
    });

    test('does not wrap existing links again', () {
      final result = guard.renderMessageHtml(
        '<p><a href="https://example.com">https://example.com</a> support@example.com</p>',
        '',
        const PrivacyStrict(),
      );
      expect('<a href="https://example.com"'.allMatches(result.html).length, 1);
      expect(
        result.html,
        contains(
            '<a href="mailto:support@example.com" target="_blank" rel="noopener noreferrer">support@example.com</a>'),
      );
    });
  });

  group('cid inlining', () {
    test('cid image is replaced with local data url', () async {
      final file = File(
          '${Directory.systemTemp.path}/pebble-cid-test-${DateTime.now().microsecondsSinceEpoch}');
      await file.writeAsBytes([1, 2, 3]);
      addTearDown(() async {
        if (await file.exists()) await file.delete();
      });
      final attachment = MailAttachmentRecord(
        id: 'att1',
        messageId: 'message-1',
        filename: 'image.png',
        mimeType: 'IMAGE/PNG; name=image.png',
        size: 3,
        localPath: file.path,
        contentId: '<Image 001@example.com>',
        isInline: true,
      );
      final html = inlineCidImages(
        '<p><img alt="inline" src="CID:%49mage%20001@example.com"></p>',
        [attachment],
      );
      expect(html, contains('src="data:image/png;base64,AQID"'));
      expect(html, isNot(contains('CID:')));
    });

    test('rejects unsafe mime types and preserves missing images', () async {
      final file = File(
          '${Directory.systemTemp.path}/pebble-cid-test-${DateTime.now().microsecondsSinceEpoch}');
      await file.writeAsBytes([1, 2, 3]);
      addTearDown(() async {
        if (await file.exists()) await file.delete();
      });
      final attachment = MailAttachmentRecord(
        id: 'att1',
        messageId: 'message-1',
        filename: 'image.svg',
        mimeType: 'image/svg+xml',
        size: 3,
        localPath: file.path,
        contentId: 'image@example.com',
        isInline: true,
      );
      const html =
          '<img src="cid:image@example.com"><img src="cid:missing@example.com">';
      expect(inlineCidImages(html, [attachment]), html);
    });
  });

  group('stored message rendering', () {
    late Directory dir;
    late String dbPath;
    late PebbleStoreWriter store;

    const message = MailMessage(
      id: 'm1',
      accountId: 'a1',
      remoteId: 'r-m1',
      subject: 'Hi',
      snippet: '',
      fromAddress: 'sender@example.invalid',
      fromName: '',
      bodyText: '',
      bodyHtmlRaw: '',
      hasAttachments: false,
      isRead: false,
      isStarred: false,
      isDraft: false,
      date: 100,
      isDeleted: false,
      createdAt: 1,
      updatedAt: 1,
    );

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('pebble_privacy');
      dbPath = '${dir.path}/pebble.db';
      final schema = await File('FINAL_SCHEMA.sql').readAsString();
      final db = sqlite3.open(dbPath);
      for (final statement in splitSchema(schema)) {
        db.execute(statement);
      }
      db.execute('PRAGMA user_version = 20');
      db.execute(
        'INSERT INTO accounts (id, email, display_name, color, provider, '
        'auth_data, sync_state, created_at, updated_at, account_label, '
        'provider_display_name, oauth_subject) VALUES '
        "('a1', 'a1@example.com', 'Name', '', 'imap', NULL, NULL, 1, 1, NULL, NULL, NULL)",
      );
      db.dispose();
      store = PebbleStoreWriter.open(dbPath);
    });

    tearDown(() async {
      store.close();
      await dir.delete(recursive: true);
    });

    test('persisted trust cannot be escalated or reused for another sender',
        () {
      final mode = resolveMessagePrivacyMode(
        store,
        message,
        const PrivacyTrustedSender('other@example.invalid'),
      );
      expect(mode, isA<PrivacyStrict>());
    });

    test('matching trusted-sender request without persisted trust is strict',
        () {
      final mode = resolveMessagePrivacyMode(
        store,
        message,
        const PrivacyTrustedSender('sender@example.invalid'),
      );
      expect(mode, isA<PrivacyStrict>());
    });

    test('persisted all trust upgrades strict to trusted sender', () {
      store.trustSender(const TrustedSenderRecord(
        accountId: 'a1',
        email: 'sender@example.invalid',
        trustType: 'all',
        createdAt: 1,
      ));
      final mode = resolveMessagePrivacyMode(
        store,
        message,
        const PrivacyStrict(),
      );
      expect(mode, isA<PrivacyTrustedSender>());
      expect((mode as PrivacyTrustedSender).sender, 'sender@example.invalid');
    });

    test('persisted images trust upgrades strict to load once', () {
      store.trustSender(const TrustedSenderRecord(
        accountId: 'a1',
        email: 'sender@example.invalid',
        trustType: 'images',
        createdAt: 1,
      ));
      final mode = resolveMessagePrivacyMode(
        store,
        message,
        const PrivacyStrict(),
      );
      expect(mode, isA<PrivacyLoadOnce>());
    });

    test('off stays off even with persisted trust', () {
      store.trustSender(const TrustedSenderRecord(
        accountId: 'a1',
        email: 'sender@example.invalid',
        trustType: 'all',
        createdAt: 1,
      ));
      final mode = resolveMessagePrivacyMode(
        store,
        message,
        const PrivacyOff(),
      );
      expect(mode, isA<PrivacyOff>());
    });

    test('renderStoredMessage inlines cid images end to end', () async {
      final file = File('${dir.path}/cid.png');
      await file.writeAsBytes([1, 2, 3]);
      const htmlMessage = MailMessage(
        id: 'm1',
        accountId: 'a1',
        remoteId: 'r-m1',
        subject: 'Hi',
        snippet: '',
        fromAddress: 'sender@example.invalid',
        fromName: '',
        bodyText: '',
        bodyHtmlRaw: '<p><img src="cid:img1@example.com"></p>',
        hasAttachments: true,
        isRead: false,
        isStarred: false,
        isDraft: false,
        date: 100,
        isDeleted: false,
        createdAt: 1,
        updatedAt: 1,
      );
      store.insertFolder(const FolderRecord(
        id: 'inbox-a',
        accountId: 'a1',
        remoteId: 'INBOX',
        name: 'Inbox',
        role: 'inbox',
      ));
      store.insertMessage(htmlMessage, const ['inbox-a']);
      final db = sqlite3.open(dbPath);
      db.execute(
        'INSERT INTO attachments (id, message_id, filename, mime_type, '
        'size, local_path, content_id, is_inline) VALUES '
        "('att1', 'm1', 'img.png', 'image/png', 3, ?, 'img1@example.com', 1)",
        [file.path],
      );
      db.dispose();
      final result =
          renderStoredMessage(store, htmlMessage, const PrivacyStrict());
      expect(result.html, contains('data:image/png;base64,AQID'));
    });
  });
}
