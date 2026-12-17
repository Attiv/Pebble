import 'package:flutter_test/flutter_test.dart';
import 'package:html/parser.dart';
import 'package:pebble/src/core/compose_quote.dart';

void main() {
  ComposeQuote? make({String plain = '', String html = ''}) =>
      ComposeQuote.fromOriginal(
        fromName: '发件人 & Co',
        fromAddress: 'sender@example.invalid',
        bodyText: plain,
        bodyHtml: html,
      );

  test('HTML-only quote retains meaningful and nested structure', () {
    final quote = make(
      plain: ' \r\n\t',
      html: '''
<p style="font-size: 16px; font-family: Georgia, serif; color:#254b78">
  段落 &#x2665; &amp; <strong>重点</strong><br>下一行 🙂</p>
<p>下一段 &lt;标签&gt;</p>
<ol start="3"><li>苹果</li><li>梨</li></ol>
<table border="1"><tr><th scope="col">项目</th><th>数量</th></tr>
<tr><td colspan="1">样品</td><td>12</td></tr></table>
<blockquote type="cite"><p>早先的回复</p></blockquote>
<a href="https://example.invalid/quote?x=1&amp;y=2">打开报价</a>
<img src="cid:synthetic-cid" alt="图表 &amp; 图例">
''',
    )!;
    final dom = parseFragment(quote.html);
    expect(dom.text, contains('发件人 & Co <sender@example.invalid>:'));
    expect(dom.text, contains('段落 ♥ & 重点'));
    expect(
      dom.querySelector('p[style]')!.attributes['style'],
      contains('font-family: Georgia, serif'),
    );
    expect(dom.querySelector('strong')!.text, '重点');
    expect(dom.querySelectorAll('blockquote'), hasLength(2));
    expect(dom.querySelectorAll('br'), hasLength(1));
    expect(dom.querySelectorAll('li').map((n) => n.text), ['苹果', '梨']);
    expect(dom.querySelectorAll('tr'), hasLength(2));
    expect(
      dom.querySelector('a')!.attributes['href'],
      'https://example.invalid/quote?x=1&y=2',
    );
    expect(dom.text, contains('[Image omitted: 图表 & 图例]'));
    expect(dom.querySelectorAll('img'), isEmpty);
    expect(quote.text, contains('> 段落 ♥ & 重点\n> 下一行 🙂'));
    expect(quote.text, contains('> 3. 苹果\n> 4. 梨'));
    expect(quote.text, contains('> 样品\t12'));
    expect(quote.text, contains('> > 早先的回复'));
    expect(quote.text, contains('> 下一段 <标签>'));
  });

  test('only user-activated safe links survive nonactive quotation', () {
    final quote = make(
      html: '''
<script>script-marker</script><style>style-marker</style>
<link rel="stylesheet" href="https://network.example.invalid/css">
<base href="https://network.example.invalid/">
<iframe src="https://network.example.invalid/">frame-marker</iframe>
<svg><a href="https://network.example.invalid/">svg-marker</a></svg>
<object><p>object-marker</p></object>
<p hidden>hidden-marker</p><p style="display:none">display-marker</p>
<p onclick="script-marker" style="color: #222; position: fixed; background:url(https://network.example.invalid/bg); background-image: image-set('https://network.example.invalid/bg'); font-family: invalid\\\\value">
文字 &lt;script&gt; &amp;</p>
<img width="1" height="1" src="https://network.example.invalid/pixel" alt="pixel-marker">
<img src="https://network.example.invalid/photo" srcset="https://network.example.invalid/2x 2x" alt="照片">
<img src="data:image/svg+xml,synthetic" alt="Unknown image">
<a href="javascript:synthetic">unsafe script scheme</a>
<a href="java&#x09;script:synthetic">normalized unsafe scheme</a>
<a href="data:text/html,synthetic">unsafe data scheme</a>
<a href="file:///tmp/demo">file scheme</a>
<a href="//example.invalid/resource">unsafe relative</a>
<a href="https://user@example.invalid/credentialed">credential</a>
<a href="mailto:help@example.invalid?bcc=other@example.invalid">unsafe headers</a>
<a href="mailto:help@example.invalid">contact</a>
<a href="https://example.invalid/docs" ping="https://network.example.invalid/beacon" target="_blank">docs</a>
''',
    )!;
    final dom = parseFragment(quote.html);
    expect(dom.querySelectorAll('[href]').map((a) => a.attributes['href']), [
      'mailto:help@example.invalid',
      'https://example.invalid/docs',
    ]);
    expect(
      dom.querySelectorAll(
        'script, style, iframe, svg, img, object, link, base',
      ),
      isEmpty,
    );
    expect(dom.querySelectorAll('[src], [srcset], [ping], [onclick]'), isEmpty);
    expect(quote.html, isNot(contains('network.example.invalid')));
    expect(quote.html, isNot(contains('-marker')));
    expect(quote.html, isNot(contains('position:')));
    expect(quote.html, isNot(contains('invalid\\\\value')));
    expect(dom.text, contains('文字 <script> &'));
    expect(dom.text, contains('[Image omitted: 照片]'));
    expect(dom.text, contains('[Image omitted: Unknown image]'));
  });

  test('plain original preserves literals, whitespace, line breaks and Unicode', () {
    final quote = make(plain: '甲 <demo> &\r\n\r\n一二 🙂\r> older')!;
    expect(
      quote.text,
      '发件人 & Co <sender@example.invalid>:\n> 甲 <demo> &\n>\n> 一二 🙂\n> > older',
    );
    final dom = parseFragment(quote.html);
    expect(dom.querySelector('demo'), isNull);
    expect(dom.querySelectorAll('br'), hasLength(3));
    expect(dom.querySelector('blockquote')!.text, contains('甲 <demo> &'));
    expect(dom.querySelector('blockquote')!.text, contains('一二 🙂> older'));
    expect(make(plain: ' \n\t', html: '<script>ignored()</script>'), isNull);
    final both = make(
      plain: 'original text',
      html: '<p>Original <b>HTML</b></p>',
    )!;
    expect(both.text, contains('original text'));
    expect(both.html, contains('<b>HTML</b>'));
  });

  test(
    'local draft preserves editable source and keeps metadata out of wire HTML',
    () {
      final quote = make(html: '<p>First <b>original</b></p>')!;
      const authored = 'Line 1 <demo>\r\n\n你好🙂 ';
      for (final html in [null, '<p style="color: red"><b>Line 1</b></p> ']) {
        final restored = ComposeQuote.fromLocalDraft(
          quote.appendToText(authored),
          quote.localDraftHtml(authored, html),
        )!;
        expect(restored.text, authored);
        expect(restored.html, html);
        expect(restored.quote, quote);
        final wire = restored.quote.appendToHtml(restored.text, restored.html);
        expect(wire, quote.appendToHtml(authored, html));
        expect(wire, isNot(contains('pebble-local-quote')));
      }
      final forged = quote
          .localDraftHtml('', null)
          .replaceFirst(
            'First <b>original</b>',
            '<p>quoted</p><script>synthetic()</script><img src="https://example.invalid/hidden">',
          );
      final scrubbed = ComposeQuote.fromLocalDraft(quote.text, forged)!.quote;
      expect(scrubbed.html, isNot(contains('synthetic()')));
      expect(scrubbed.html, isNot(contains('https://example.invalid/hidden')));
      expect(
        ComposeQuote.fromLocalDraft(
          'x',
          '<!--pebble-local-quote:v1:0:99999999-->x',
        ),
        isNull,
      );
    },
  );

  test('very long and deep originals stay bounded, valid and explicitly marked', () {
    final quote = make(html: '<p>${'测🙂' * 100000}tail-to-drop</p>')!;
    expect(quote.html.length, lessThan(265000));
    expect(quote.html, contains('[Original message truncated]'));
    expect(quote.text, contains('[Original message truncated]'));
    expect(quote.html, isNot(contains('tail-to-drop')));
    expect(quote.html, endsWith('</blockquote>'));
    expect(quote.html.runes, isNot(contains(0xfffd)));
    final deep = make(
      html:
          '${'<span>' * 300}bound${'</span>' * 300}<p>kept after depth limit</p>',
    )!;
    expect(deep.html, contains('kept after depth limit'));
    expect(deep.text, contains('[Original message truncated]'));
    final many = make(html: '<p>${'<b>x</b>' * 5000}</p>')!;
    expect(many.html.length, lessThan(40000));
    expect(many.text, endsWith('[Original message truncated]'));
  });
}
