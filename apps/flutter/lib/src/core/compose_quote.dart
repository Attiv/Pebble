import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' show parseFragment;

const _elementEsc = HtmlEscape(HtmlEscapeMode.element);
const _attrEsc = HtmlEscape(HtmlEscapeMode.attribute);
const _maxQuoteChars = 256 * 1024;
const _maxQuoteNodes = 6000;
const _maxSourceTagMarkers = 12000;
const _maxQuoteDepth = 48;
const _truncatedNote = '[Original message truncated]';
const _headerPrefix = '<div style="margin-top: 1em">';
const _quotePrefix =
    '<blockquote style="margin: 0.4em 0 0 0.5em; padding-left: 0.8em; border-left: 2px solid #b8c4d1" type="cite">';

String _newlines(String text) =>
    text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

String composePlainTextHtml(String text) =>
    '<p style="white-space: pre-wrap">${_elementEsc.convert(_newlines(text)).replaceAll('\n', '<br>')}</p>';

String _cut(String text, int limit) {
  if (text.length <= limit) return text;
  final end = text.codeUnitAt(limit - 1);
  return text.substring(0, end >= 0xd800 && end <= 0xdbff ? limit - 1 : limit);
}

/// Read-only quotation, separate from the reply editor and its formatting.
class ComposeQuote {
  const ComposeQuote._(this.text, this.html);

  final String text;
  final String html;

  static ComposeQuote? fromOriginal({
    required String fromName,
    required String fromAddress,
    required String bodyText,
    required String bodyHtml,
  }) {
    final original = _QuoteSanitizer().sanitize(bodyHtml);
    final htmlText = _plainFromHtml(original.html);
    final plain = bodyText.trim().isEmpty ? htmlText : _newlines(bodyText);
    if (plain.trim().isEmpty && original.html.trim().isEmpty) return null;

    final name = _singleLine(fromName);
    final address = _singleLine(fromAddress);
    final sender = switch ((name, address)) {
      ('', '') => 'Original message',
      ('', _) => address,
      (_, '') => name,
      _ => '$name <$address>',
    };
    final limited = _cut(plain, _maxQuoteChars);
    final quoteText = [
      '$sender:',
      for (final line in limited.split('\n')) line.isEmpty ? '>' : '> $line',
      if (original.truncated || limited.length < plain.length)
        '> $_truncatedNote',
    ].join('\n');
    final quotedHtml = htmlText.trim().isEmpty
        ? composePlainTextHtml(limited)
        : original.html;
    return ComposeQuote._(
      quoteText,
      '$_headerPrefix${_elementEsc.convert(sender)}:</div>'
      '$_quotePrefix$quotedHtml'
      '${original.truncated || limited.length < plain.length ? '<p>$_truncatedNote</p>' : ''}'
      '</blockquote>',
    );
  }

  String appendToText(String authored) =>
      authored.isEmpty ? text : '$authored\n\n$text';

  String appendToHtml(String authored, String? authoredHtml) =>
      '${authoredHtml ?? (authored.isEmpty ? '' : composePlainTextHtml(authored))}$html';

  // Only written to the existing local draft row, never sent to a recipient
  // or uploaded to a draft server. Keep the HTML itself renderable by older
  // readers and avoid changing the shared Apple/Dart database schema.
  String localDraftHtml(String authored, String? authoredHtml) =>
      '<!--pebble-local-quote:v1:${authored.length}:${authoredHtml?.length ?? -1}-->'
      '${appendToHtml(authored, authoredHtml)}';

  static ({String text, String? html, ComposeQuote quote})? fromLocalDraft(
    String storedText,
    String storedHtml,
  ) {
    final marker = _localMarker.matchAsPrefix(storedHtml);
    if (marker == null) return null;
    final textEnd = int.parse(marker[1]!);
    final richLength = int.parse(marker[2]!);
    if (textEnd > storedText.length) return null;

    final authored = storedText.substring(0, textEnd);
    final separator = textEnd == 0 ? '' : '\n\n';
    if (!storedText.startsWith(separator, textEnd)) return null;
    final authoredHtmlLength = richLength >= 0
        ? richLength
        : authored.isEmpty
        ? 0
        : composePlainTextHtml(authored).length;
    final htmlEnd = marker.end + authoredHtmlLength;
    if (htmlEnd > storedHtml.length ||
        !storedHtml.startsWith(_headerPrefix, htmlEnd)) {
      return null;
    }
    if (richLength < 0 &&
        authored.isNotEmpty &&
        !storedHtml.startsWith(composePlainTextHtml(authored), marker.end)) {
      return null;
    }

    // Parse again at the local-draft boundary. Even a forged marker imported
    // from another client cannot reintroduce active material into the quote.
    final quoteHtml = _QuoteSanitizer(forLocalDraft: true)
        .sanitize(storedHtml.substring(htmlEnd));
    final quoteText = storedText.substring(textEnd + separator.length);
    if (quoteText.isEmpty || quoteHtml.html.trim().isEmpty) return null;
    return (
      text: authored,
      html: richLength < 0 ? null : storedHtml.substring(marker.end, htmlEnd),
      quote: ComposeQuote._(quoteText, quoteHtml.html),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ComposeQuote && text == other.text && html == other.html;

  @override
  int get hashCode => Object.hash(text, html);
}

final _localMarker = RegExp(
  r'<!--pebble-local-quote:v1:(\d{1,8}):(-1|\d{1,8})-->',
);
String _singleLine(String value) =>
    _cut(value.replaceAll(RegExp(r'[\x00-\x1f\x7f]+'), ' ').trim(), 1024);

const _tags = {
  'a',
  'abbr',
  'b',
  'blockquote',
  'br',
  'caption',
  'center',
  'code',
  'dd',
  'del',
  'div',
  'dl',
  'dt',
  'em',
  'font',
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'hr',
  'i',
  'ins',
  'kbd',
  'li',
  'mark',
  'ol',
  'p',
  'pre',
  's',
  'small',
  'span',
  'strong',
  'sub',
  'sup',
  'table',
  'tbody',
  'td',
  'tfoot',
  'th',
  'thead',
  'tr',
  'tt',
  'u',
  'ul',
};
const _omitSubtree = {
  'applet',
  'audio',
  'base',
  'button',
  'canvas',
  'embed',
  'frame',
  'frameset',
  'head',
  'iframe',
  'input',
  'link',
  'math',
  'meta',
  'noembed',
  'noframes',
  'noscript',
  'object',
  'script',
  'select',
  'style',
  'svg',
  'template',
  'textarea',
  'title',
  'video',
  'xmp',
};
const _voidTags = {'br', 'hr'};
final _tagMarker = RegExp('<');
final _hiddenStyle = RegExp(
  r'(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*hidden)\s*(?:!\s*important\s*)?(?:;|$)',
  caseSensitive: false,
);

class _QuoteSanitizer {
  _QuoteSanitizer({this.forLocalDraft = false});

  // Stored safe output may be larger than the input after escaping and
  // inserting placeholders. It also has two intentional wrapper elements.
  final bool forLocalDraft;
  int _nodes = 0;
  bool _truncated = false;
  int get _nodeLimit =>
      forLocalDraft ? 2 * _maxQuoteNodes + 10 : _maxQuoteNodes;

  ({String html, bool truncated}) sanitize(String html) {
    if (html.isEmpty) return (html: '', truncated: false);
    var source = _cut(
      html,
      forLocalDraft ? 24 * _maxQuoteChars : _maxQuoteChars,
    );
    if (!forLocalDraft) {
      // Bound parser work as well as traversal work, including malformed mail
      // with tens of thousands of markup tokens in a short fragment.
      var markers = 0;
      for (final match in _tagMarker.allMatches(source)) {
        if (++markers <= _maxSourceTagMarkers) continue;
        source = source.substring(0, match.start);
        break;
      }
    }
    _truncated = source.length < html.length;
    final root = parseFragment(source);
    final output = StringBuffer();
    for (final n in root.nodes) {
      _write(n, output, 0);
      if (_nodes > _nodeLimit) break;
    }
    return (html: output.toString(), truncated: _truncated);
  }

  void _write(dom.Node node, StringBuffer out, int depth) {
    if (++_nodes > _nodeLimit ||
        depth > _maxQuoteDepth + (forLocalDraft ? 2 : 0)) {
      _truncated = true;
      return;
    }
    if (node is dom.Text) {
      // Escape to keep entity-decoded HTML-looking text literal on reopen.
      out.write(_elementEsc.convert(node.data));
      return;
    }
    if (node is! dom.Element) return;
    final tag = node.localName;
    final attrs = node.attributes;
    final style = attrs['style'] ?? '';
    if (_omitSubtree.contains(tag) ||
        attrs.containsKey('hidden') ||
        _hiddenStyle.hasMatch(style)) {
      return;
    }

    if (tag == 'img' || tag == 'image') {
      final width = int.tryParse(attrs['width'] ?? '');
      final height = int.tryParse(attrs['height'] ?? '');
      if ((width != null && width <= 1) || (height != null && height <= 1)) {
        return;
      }
      final alt = _singleLine(attrs['alt'] ?? '');
      out.write(
        '<span>${_elementEsc.convert(alt.isEmpty ? '[Image omitted]' : '[Image omitted: $alt]')}</span>',
      );
      return;
    }

    final keep = _tags.contains(tag);
    if (keep) {
      out.write('<$tag');
      void attr(String name, String value) =>
          out.write(' $name="${_attrEsc.convert(value)}"');

      final safe = _safeStyle(style);
      if (safe.isNotEmpty) attr('style', safe);
      if (tag == 'a') {
        final href = _safeLink(attrs['href']);
        if (href != null) attr('href', href);
      }
      if (tag == 'blockquote' && attrs['type'] == 'cite') attr('type', 'cite');

      final direction = attrs['dir']?.toLowerCase();
      if (direction == 'ltr' || direction == 'rtl' || direction == 'auto') {
        attr('dir', direction!);
      }
      if (tag == 'td' || tag == 'th') {
        for (final name in ['colspan', 'rowspan']) {
          final span = _positiveInt(attrs[name], 20);
          if (span != null) attr(name, '$span');
        }
      }
      if (tag == 'th') {
        final scope = attrs['scope']?.toLowerCase();
        if (const {'col', 'row', 'colgroup', 'rowgroup'}.contains(scope)) {
          attr('scope', scope!);
        }
      }
      if (tag == 'table') {
        for (final (name, max) in [
          ('border', 8),
          ('cellpadding', 32),
          ('cellspacing', 32),
        ]) {
          final size = _positiveInt(attrs[name], max, min: 0);
          if (size != null) attr(name, '$size');
        }
      }
      if (tag == 'table' || tag == 'td' || tag == 'th') {
        final width = attrs['width'];
        if (width != null && _boundedLength(width, 1200, 100, units: true)) {
          attr('width', width);
        }
        final bg = attrs['bgcolor'];
        if (bg != null && _safeColor(bg)) attr('bgcolor', bg);
      }
      final align = attrs['align']?.toLowerCase();
      if (const {'left', 'right', 'center', 'justify'}.contains(align)) {
        attr('align', align!);
      }
      if (tag == 'font') {
        final face = attrs['face'];
        final color = attrs['color'];
        final size = _positiveInt(attrs['size'], 7);
        if (face != null && _fontFamily.hasMatch(face)) attr('face', face);
        if (color != null && _safeColor(color)) attr('color', color);
        if (size != null) attr('size', '$size');
      }
      if (tag == 'ol') {
        final start = _positiveInt(attrs['start'], 999);
        if (start != null) attr('start', '$start');
      }
      out.write('>');
      if (_voidTags.contains(tag)) return;
    }
    for (final child in node.nodes) {
      _write(child, out, depth + 1);
      if (_nodes > _nodeLimit) break;
    }
    if (keep) out.write('</$tag>');
  }
}

int? _positiveInt(String? raw, int max, {int min = 1}) {
  final n = int.tryParse(raw ?? '');
  return n != null && n >= min && n <= max ? n : null;
}

final _invalidUrl = RegExp(r'[\s\x00-\x1f\x7f\\]');
final _mailbox = RegExp(r'^[^@\s<>/?#%]+@[^@\s<>/?#%]+\.[^@\s<>/?#%]+$');
String? _safeLink(String? raw) {
  final value = raw?.trim();
  if (value == null ||
      value.isEmpty ||
      value.length > 2048 ||
      _invalidUrl.hasMatch(value)) {
    return null;
  }
  final uri = Uri.tryParse(value);
  if (uri == null || uri.hasFragment && uri.scheme == 'mailto') return null;
  if (uri.scheme == 'http' || uri.scheme == 'https') {
    return uri.host.isNotEmpty && uri.userInfo.isEmpty ? uri.toString() : null;
  }
  if (uri.scheme == 'mailto' &&
      !uri.hasAuthority &&
      !uri.hasQuery &&
      _mailbox.hasMatch(uri.path)) {
    return uri.toString();
  }
  return null;
}

final _fontFamily = RegExp(r"""^[a-zA-Z0-9 \u0080-\uFFFF,"'_-]{1,100}$""");
final _color = RegExp(
  r'^(?:#[0-9a-f]{3,8}|[a-z]{2,24}|(?:rgba?|hsla?)\([0-9 %.,/+_-]{1,45}\))$',
  caseSensitive: false,
);
bool _safeColor(String value) => _color.hasMatch(value);
final _length = RegExp(r'^(\d{1,4}(?:\.\d{1,2})?)(px|pt|rem|em|%)?$');
bool _boundedLength(
  String value,
  int absolute,
  int percent, {
  bool units = false,
}) {
  final m = _length.firstMatch(value.toLowerCase());
  if (m == null) return false;
  final length = double.parse(m[1]!);
  return switch (m[2]) {
    '%' => length <= percent,
    'em' || 'rem' => length <= (absolute <= 150 ? 4 : 30),
    'px' || 'pt' => length <= absolute,
    _ => units && length <= absolute || length == 0,
  };
}

String _safeStyle(String raw) {
  final declarations = <String>[];
  for (final decl in _cut(raw, 1024).split(';')) {
    final sep = decl.indexOf(':');
    if (sep < 0) continue;
    final prop = decl.substring(0, sep).trim().toLowerCase();
    final value = decl.substring(sep + 1).trim();
    final v = value.toLowerCase();
    final valid = switch (prop) {
      'color' || 'background-color' || 'border-color' => _safeColor(v),
      'font-family' => _fontFamily.hasMatch(value),
      'font-size' => _boundedLength(v, 80, 200),
      'font-weight' =>
        const {'normal', 'bold', 'bolder', 'lighter'}.contains(v) ||
            RegExp(r'^[1-9]00$').hasMatch(v),
      'font-style' => const {'normal', 'italic', 'oblique'}.contains(v),
      'text-align' => const {
        'start',
        'end',
        'left',
        'right',
        'center',
        'justify',
      }.contains(v),
      'vertical-align' => const {
        'baseline',
        'top',
        'middle',
        'bottom',
        'sub',
        'super',
      }.contains(v),
      'text-decoration' =>
        v.split(' ').length <= 3 &&
            v
                .split(' ')
                .every(
                  const {
                    'none',
                    'underline',
                    'overline',
                    'line-through',
                  }.contains,
                ),
      'white-space' => const {
        'normal',
        'pre',
        'pre-wrap',
        'pre-line',
      }.contains(v),
      'border-collapse' => v == 'collapse' || v == 'separate',
      'list-style-type' => const {
        'disc',
        'circle',
        'square',
        'decimal',
        'lower-alpha',
        'upper-alpha',
        'lower-roman',
        'upper-roman',
        'none',
      }.contains(v),
      'padding' ||
      'padding-left' ||
      'padding-right' ||
      'padding-top' ||
      'padding-bottom' ||
      'margin' ||
      'margin-left' ||
      'margin-right' ||
      'margin-top' ||
      'margin-bottom' =>
        v.split(' ').length <= 4 &&
            v.split(' ').every((x) => _boundedLength(x, 60, 20)),
      'border' ||
      'border-left' ||
      'border-right' ||
      'border-top' ||
      'border-bottom' => _safeBorder(v),
      _ => false,
    };
    if (valid) {
      // Preserve indentation but allow narrow readers to wrap long lines.
      declarations.add(
        '$prop: ${prop == 'white-space' && v == 'pre' ? 'pre-wrap' : value}',
      );
    }
    if (declarations.length == 12) break;
  }
  return declarations.join('; ');
}

bool _safeBorder(String v) {
  if (v == 'none') return true;
  final parts = v.split(' ');
  return parts.length == 3 &&
      _boundedLength(parts[0], 8, 0) &&
      const {'solid', 'dashed', 'dotted', 'double'}.contains(parts[1]) &&
      _safeColor(parts[2]);
}

final _htmlWhite = RegExp(r'[\t\r\n\f ]+');
final _linePadding = RegExp(r'[ \t]+\n|\n[ ]+');
String _plainFromHtml(String safeHtml) {
  if (safeHtml.isEmpty) return '';

  String read(dom.Node node) {
    if (node is dom.Text) return node.data.replaceAll(_htmlWhite, ' ');
    if (node is! dom.Element) return '';
    final tag = node.localName;
    String content() => node.nodes.map(read).join();
    switch (tag) {
      case 'br':
        return '\n';
      case 'hr':
        return '\n—\n';
      case 'pre':
        return '\n\n${node.text}\n\n';
      case 'tr':
        return '${node.children.map((c) => read(c).trim()).join('\t')}\n';
      case 'ol':
      case 'ul':
        var n = _positiveInt(node.attributes['start'], 999) ?? 1;
        return '\n${node.children.map((li) => '${tag == 'ol' ? '${n++}.' : '•'} ${read(li).trim()}').join('\n')}\n';
      case 'blockquote':
        return '\n${content().trim().split('\n').map((line) => line.isEmpty ? '>' : '> $line').join('\n')}\n';
      case 'p':
      case 'div':
      case 'caption':
      case 'table':
      case 'h1':
      case 'h2':
      case 'h3':
      case 'h4':
      case 'h5':
      case 'h6':
      case 'dl':
        return '\n\n${content().trim()}\n\n';
      case 'li':
      case 'dd':
      case 'dt':
        return '${content().trim()}\n';
      default:
        return content();
    }
  }

  return parseFragment(safeHtml).nodes
      .map(read)
      .join()
      .replaceAllMapped(_linePadding, (_) => '\n')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
}
