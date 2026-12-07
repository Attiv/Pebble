/// Snippet building, ported from pebble-core/src/snippet.rs.

/// First 200 chars of the whitespace-normalized text, with an ellipsis
/// when truncated.
String makeSnippet(String text) {
  final normalized = text.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).join(' ');
  final runes = normalized.runes.toList();
  if (runes.length > 200) {
    return '${String.fromCharCodes(runes.take(200))}...';
  }
  return normalized;
}

/// Strip HTML tags and style/script blocks to extract readable plain text.
String stripHtmlForSnippet(String html) {
  var cleaned = '';
  for (final tag in ['<style', '<script']) {
    final source = cleaned.isEmpty ? html : cleaned;
    final sourceLower = _asciiLower(source);
    final closeTag = '</${tag.substring(1)}';
    final buffer = StringBuffer();
    var p = 0;
    while (true) {
      final start = sourceLower.indexOf(tag, p);
      if (start < 0) break;
      buffer.write(source.substring(p, start));
      final end = sourceLower.indexOf(closeTag, start);
      if (end >= 0) {
        final closeEnd = sourceLower.indexOf('>', end);
        p = closeEnd >= 0 ? closeEnd + 1 : end + closeTag.length;
      } else {
        p = source.length;
        break;
      }
    }
    buffer.write(source.substring(p));
    cleaned = buffer.toString();
  }

  final result = StringBuffer();
  var inTag = false;
  for (final rune in cleaned.runes) {
    final ch = String.fromCharCode(rune);
    if (ch == '<') {
      inTag = true;
    } else if (ch == '>') {
      inTag = false;
      result.write(' ');
    } else if (!inTag) {
      result.write(ch);
    }
  }

  return result
      .toString()
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&nbsp;', ' ');
}

String _asciiLower(String value) => String.fromCharCodes(
  value.codeUnits.map((c) => (c >= 0x41 && c <= 0x5a) ? c + 32 : c),
);

/// Build a clean snippet from body text and body HTML.
String buildSnippet(String bodyText, String bodyHtml) {
  final clean = stripHtmlForSnippet(bodyText).trim();
  if (clean.isEmpty && bodyHtml.isNotEmpty) {
    return makeSnippet(stripHtmlForSnippet(bodyHtml));
  }
  return makeSnippet(clean);
}
