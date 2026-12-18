/// Privacy rendering pipeline — port of crates/pebble-privacy
/// (tracker.rs, sanitizer.rs, message.rs).
///
/// Deviations from the Rust implementation, all forced by the platform:
/// * ammonia/lol_html are replaced by package:html (an html5lib port) for
///   parsing; serialization is done by a small local serializer, so
///   attribute quoting and entity choices may differ from html5ever's
///   output while the sanitization semantics (tag/attribute allowlists,
///   URL scheme policy, CSS property filter, tracker/image blocking) are
///   ported one-to-one.
/// * Image preprocessing and CID rewriting run on a quote-aware string
///   scanner (the technique the Rust helper functions use) instead of
///   lol_html's streaming rewriter; `<img>` text inside comments and
///   raw-text elements (style/script/textarea/title/xmp) is skipped.
/// * The linkifier walks DOM text nodes (already entity-decoded by the
///   parser) instead of lol_html text chunks; text inside <style> is not
///   linkified.
/// * Attribute values seen by the string scanner are decoded with a small
///   entity decoder (amp/lt/gt/quot/apos/nbsp + numeric references), not
///   the full HTML entity table.
library;

import 'dart:convert';
import 'dart:io';

import 'package:html/dom.dart';
import 'package:html/parser.dart' show parseFragment;

import 'models.dart';
import 'store_write.dart';

/// pebble-core PrivacyMode.
sealed class PrivacyMode {
  const PrivacyMode();
}

/// Remote images and external resources are blocked.
class PrivacyStrict extends PrivacyMode {
  const PrivacyStrict();
}

/// The sender is fully trusted for this message: remote images load and
/// known tracking pixels / tracker domains are no longer stripped.
/// Carries the sender address so a caller cannot reuse the override for
/// a different sender. External stylesheets stay blocked (only
/// [PrivacyOff] allows those).
class PrivacyTrustedSender extends PrivacyMode {
  const PrivacyTrustedSender(this.sender);

  final String sender;
}

/// Remote images load once; trackers are still stripped.
class PrivacyLoadOnce extends PrivacyMode {
  const PrivacyLoadOnce();
}

/// Privacy protections disabled.
class PrivacyOff extends PrivacyMode {
  const PrivacyOff();
}

/// pebble-core TrackerInfo.
class TrackerInfo {
  const TrackerInfo({required this.domain, required this.trackerType});

  final String domain;
  final String trackerType;
}

/// pebble-core RenderedHtml.
class RenderedHtml {
  const RenderedHtml({
    required this.html,
    required this.trackersBlocked,
    required this.imagesBlocked,
  });

  final String html;
  final List<TrackerInfo> trackersBlocked;
  final int imagesBlocked;
}

// ---------------------------------------------------------------------------
// tracker.rs
// ---------------------------------------------------------------------------

const List<String> _knownTrackers = [
  'mailchimp.com',
  'list-manage.com',
  'hubspot.com',
  'sendgrid.net',
  'mailgun.org',
  'constantcontact.com',
  'campaign-archive.com',
  'exacttarget.com',
  'sailthru.com',
  'returnpath.net',
  'litmus.com',
  'bananatag.com',
  'yesware.com',
  'mailtrack.io',
  'getnotify.com',
  'streak.com',
  'cirrusinsight.com',
  'boomeranggmail.com',
  'mixmax.com',
  'superhuman.com',
  'facebook.com',
  'google-analytics.com',
  'doubleclick.net',
  'pixel.wp.com',
  'open.convertkit.com',
  'cmail19.com',
  'cmail20.com',
  'createsend.com',
  'intercom.io',
  'drip.com',
  'mandrillapp.com',
];

bool isKnownTracker(String domain) {
  final lower = domain.toLowerCase();
  return _knownTrackers.any((t) => lower.contains(t));
}

bool isTrackingPixel(String? width, String? height) {
  int parseDim(String v) => int.tryParse(v) ?? 0;
  if (width != null && height != null) {
    // Both dimensions explicitly set to <= 1 — classic tracking pixel.
    return parseDim(width) <= 1 && parseDim(height) <= 1;
  }
  if (width != null) return parseDim(width) <= 1;
  if (height != null) return parseDim(height) <= 1;
  // Both absent — cannot determine from dimensions alone.
  return false;
}

// ---------------------------------------------------------------------------
// message.rs — mode resolution, CID inlining, stored-message rendering
// ---------------------------------------------------------------------------

/// A sender's persisted trust can relax the requested image policy, but
/// never exceed it.
PrivacyMode resolveMessagePrivacyMode(
  PebbleStoreWriter store,
  MailMessage message,
  PrivacyMode requested,
) {
  final persisted = store.trustedSenderType(message.fromAddress);
  PrivacyMode? trustToMode() => switch (persisted) {
        'all' => PrivacyTrustedSender(message.fromAddress),
        'images' => const PrivacyLoadOnce(),
        _ => null,
      };

  if (requested is PrivacyTrustedSender) {
    if (_asciiEqIgnoreCase(requested.sender, message.fromAddress.trim())) {
      return trustToMode() ?? const PrivacyStrict();
    }
    return const PrivacyStrict();
  }
  if (requested is PrivacyStrict || requested is PrivacyLoadOnce) {
    return trustToMode() ?? requested;
  }
  return const PrivacyOff();
}

/// Renders stored mail through the shared privacy pipeline, including
/// safe inline CID images.
RenderedHtml renderStoredMessage(
  PebbleStoreWriter store,
  MailMessage message,
  PrivacyMode requestedMode,
) {
  final mode = resolveMessagePrivacyMode(store, message, requestedMode);
  final attachments = store.listAttachmentsByMessage(message.id);
  final html = inlineCidImages(message.bodyHtmlRaw, attachments);
  return const PrivacyGuard()
      .renderMessageHtml(html, message.bodyText, mode);
}

String inlineCidImages(String html, List<MailAttachmentRecord> attachments) {
  final images = <String, String>{};
  for (final attachment in attachments) {
    final rawId = attachment.contentId;
    if (rawId == null) continue;
    final contentId = _normalizeContentId(rawId);
    if (contentId == null) continue;
    final mimeType = _safeRasterMimeType(attachment.mimeType);
    if (mimeType == null) continue;
    final localPath = attachment.localPath;
    if (localPath == null) continue;
    List<int> bytes;
    try {
      bytes = File(localPath).readAsBytesSync();
    } catch (_) {
      continue;
    }
    images[contentId] = 'data:$mimeType;base64,${base64Encode(bytes)}';
  }

  if (images.isEmpty) return html;

  return _rewriteImgTags(html, (tagText, attrs) {
    final src = _firstAttr(attrs, 'src');
    if (src == null) return null;
    final contentId = _normalizeCidReference(src);
    if (contentId == null) return null;
    final dataUrl = images[contentId];
    if (dataUrl == null) return null;
    return _rebuildTagWithAttr(tagText, attrs, 'src', dataUrl);
  });
}

String? _safeRasterMimeType(String mimeType) {
  final base = _asciiLower(mimeType.split(';').first.trim());
  return switch (base) {
    'image/png' => 'image/png',
    'image/jpeg' || 'image/jpg' => 'image/jpeg',
    'image/gif' => 'image/gif',
    'image/webp' => 'image/webp',
    _ => null,
  };
}

String? _normalizeCidReference(String value) {
  final trimmed = value.trim();
  if (trimmed.length < 4) return null;
  if (!_asciiEqIgnoreCase(trimmed.substring(0, 4), 'cid:')) return null;
  final decoded = _percentDecode(trimmed.substring(4));
  if (decoded == null) return null;
  return _normalizeContentId(decoded);
}

String? _normalizeContentId(String value) {
  var v = value.trim();
  if (v.startsWith('<') && v.endsWith('>') && v.length >= 2) {
    v = v.substring(1, v.length - 1);
  }
  v = v.trim();
  if (v.isEmpty) return null;
  return _asciiLower(v);
}

String? _percentDecode(String value) {
  final bytes = utf8.encode(value);
  final decoded = <int>[];
  var index = 0;
  while (index < bytes.length) {
    if (bytes[index] == 0x25) {
      // '%'
      if (index + 2 >= bytes.length) return null;
      final high = _hexValue(bytes[index + 1]);
      final low = _hexValue(bytes[index + 2]);
      if (high == null || low == null) return null;
      decoded.add((high << 4) | low);
      index += 3;
    } else {
      decoded.add(bytes[index]);
      index += 1;
    }
  }
  try {
    return utf8.decode(decoded);
  } catch (_) {
    return null;
  }
}

int? _hexValue(int byte) {
  if (byte >= 0x30 && byte <= 0x39) return byte - 0x30;
  if (byte >= 0x61 && byte <= 0x66) return byte - 0x61 + 10;
  if (byte >= 0x41 && byte <= 0x46) return byte - 0x41 + 10;
  return null;
}

// ---------------------------------------------------------------------------
// sanitizer.rs — PrivacyGuard
// ---------------------------------------------------------------------------

class PrivacyGuard {
  const PrivacyGuard();

  RenderedHtml renderMessageHtml(
    String rawHtml,
    String bodyText,
    PrivacyMode mode,
  ) {
    final sourceHtml = (rawHtml.trim().isEmpty && bodyText.isNotEmpty)
        ? '<pre class="pebble-plain-text-email">${_htmlEscape(bodyText)}</pre>'
        : rawHtml;
    final rendered = renderSafeHtml(sourceHtml, mode);
    return RenderedHtml(
      html: _linkifyHtmlTextNodes(rendered.html),
      trackersBlocked: rendered.trackersBlocked,
      imagesBlocked: rendered.imagesBlocked,
    );
  }

  RenderedHtml renderSafeHtml(String rawHtml, PrivacyMode mode) {
    final trackersBlocked = <TrackerInfo>[];
    final imagesBlocked = _IntRef();
    final bodyHtml = _extractRenderableFragment(rawHtml, mode);
    final embeddedStylePreprocessed =
        _preprocessEmbeddedStyles(bodyHtml, mode);

    // Pre-process images before sanitization (string-level pass).
    final preprocessed = _preprocessImages(
      embeddedStylePreprocessed,
      mode,
      trackersBlocked,
      imagesBlocked,
    );

    final fragment = parseFragment(preprocessed);
    final cleanHtml = _serializeSanitizedNodes(fragment.nodes, mode);

    return RenderedHtml(
      html: cleanHtml,
      trackersBlocked: trackersBlocked,
      imagesBlocked: imagesBlocked.value,
    );
  }
}

class _IntRef {
  int value = 0;
}

bool _allowEmbeddedStyles(PrivacyMode mode) =>
    mode is PrivacyLoadOnce ||
    mode is PrivacyOff ||
    mode is PrivacyTrustedSender;

bool _allowExternalStylesheets(PrivacyMode mode) => mode is PrivacyOff;

String _extractRenderableFragment(String rawHtml, PrivacyMode mode) {
  final body = _extractBodyFragment(rawHtml);
  if (!_looksLikeHtmlDocument(rawHtml)) return body;

  final headCss = StringBuffer();
  if (_allowEmbeddedStyles(mode)) {
    headCss.write(_collectHeadStyleTags(rawHtml));
  }
  if (_allowExternalStylesheets(mode)) {
    headCss.write(_collectHeadStylesheetLinks(rawHtml));
  }

  if (headCss.isEmpty) return body;
  return '$headCss$body';
}

String _extractBodyFragment(String rawHtml) {
  if (!_looksLikeHtmlDocument(rawHtml)) return rawHtml;

  final bodyStart = _findAsciiCI(rawHtml, '<body');
  if (bodyStart != null) {
    final openEndRel = _findTagEnd(rawHtml.substring(bodyStart));
    if (openEndRel != null) {
      final contentStart = bodyStart + openEndRel + 1;
      final bodyTag = rawHtml.substring(bodyStart, contentStart);
      final closeRel =
          _findAsciiCI(rawHtml.substring(contentStart), '</body');
      if (closeRel != null) {
        return _wrapBodyFragment(
          bodyTag,
          rawHtml.substring(contentStart, contentStart + closeRel),
        );
      }
      return _wrapBodyFragment(bodyTag, rawHtml.substring(contentStart));
    }
  }

  return _stripDocumentMetadataElements(rawHtml);
}

String? _extractHeadFragment(String rawHtml) {
  final headStart = _findAsciiCI(rawHtml, '<head');
  if (headStart == null) return null;
  final openEndRel = _findTagEnd(rawHtml.substring(headStart));
  if (openEndRel == null) return null;
  final contentStart = headStart + openEndRel + 1;
  final closeRel = _findAsciiCI(rawHtml.substring(contentStart), '</head');
  if (closeRel == null) return null;
  return rawHtml.substring(contentStart, contentStart + closeRel);
}

String _collectHeadStyleTags(String rawHtml) {
  final head = _extractHeadFragment(rawHtml);
  if (head == null) return '';

  final output = StringBuffer();
  var offset = 0;
  while (true) {
    final startRel = _findAsciiCI(head.substring(offset), '<style');
    if (startRel == null) break;
    final start = offset + startRel;
    final openEndRel = _findTagEnd(head.substring(start));
    if (openEndRel == null) break;
    final contentStart = start + openEndRel + 1;
    final closeRel = _findAsciiCI(head.substring(contentStart), '</style');
    if (closeRel == null) break;
    final closeStart = contentStart + closeRel;
    final closeEndRel = _findTagEnd(head.substring(closeStart));
    if (closeEndRel == null) break;
    final end = closeStart + closeEndRel + 1;
    output.write(head.substring(start, end));
    offset = end;
  }
  return output.toString();
}

String _collectHeadStylesheetLinks(String rawHtml) {
  final head = _extractHeadFragment(rawHtml);
  if (head == null) return '';

  final output = StringBuffer();
  var offset = 0;
  while (true) {
    final startRel = _findAsciiCI(head.substring(offset), '<link');
    if (startRel == null) break;
    final start = offset + startRel;
    final endRel = _findTagEnd(head.substring(start));
    if (endRel == null) break;
    final end = start + endRel + 1;
    final tag = head.substring(start, end);
    if (_isStylesheetLinkTag(tag)) output.write(tag);
    offset = end;
  }
  return output.toString();
}

bool _isStylesheetLinkTag(String tag) {
  final rel = _asciiLower(_htmlAttrValue(tag, 'rel') ?? '');
  final href = _htmlAttrValue(tag, 'href') ?? '';
  return _isStylesheetLinkAttrs(rel, href);
}

bool _isStylesheetLinkAttrs(String rel, String href) {
  final hasStylesheet = rel
      .split(RegExp(r'[ \t\n\f\r]+'))
      .any((token) => token == 'stylesheet');
  return hasStylesheet &&
      (href.startsWith('https://') || href.startsWith('http://'));
}

/// Scans a raw tag string for one attribute (first occurrence wins).
String? _htmlAttrValue(String tag, String name) {
  // Raw-value lookup matching the Rust scanner: valueless attributes
  // are skipped, values are not entity-decoded.
  for (final attr in _parseTagAttributes(tag)) {
    if (attr.value != null && _asciiEqIgnoreCase(attr.name, name)) {
      return attr.value;
    }
  }
  return null;
}

bool _looksLikeHtmlDocument(String html) {
  return _findAsciiCI(html, '<html') != null ||
      _findAsciiCI(html, '<head') != null ||
      _findAsciiCI(html, '<body') != null ||
      _findAsciiCI(html, '<title') != null ||
      _findAsciiCI(html, '<!doctype') != null;
}

String _wrapBodyFragment(String bodyTag, String bodyHtml) {
  final classValue = _htmlAttrValue(bodyTag, 'class')?.trim();
  final bodyClass = (classValue == null || classValue.isEmpty)
      ? null
      : classValue;
  final bodyStyle = _bodyStyleFromAttrs(bodyTag);
  if (bodyClass == null && bodyStyle == null) return bodyHtml;

  final classAttr =
      bodyClass != null ? 'pebble-email-body $bodyClass' : 'pebble-email-body';
  final styleAttr =
      bodyStyle != null ? ' style="${_htmlEscape(bodyStyle)}"' : '';

  return '<div class="${_htmlEscape(classAttr)}"$styleAttr>$bodyHtml</div>';
}

String? _bodyStyleFromAttrs(String bodyTag) {
  var style = _htmlAttrValue(bodyTag, 'style')?.trim() ?? '';
  while (style.endsWith(';')) {
    style = style.substring(0, style.length - 1);
  }
  if (style.isEmpty) style = '';

  final bgcolor = _htmlAttrValue(bodyTag, 'bgcolor')?.trim();
  if (bgcolor != null && bgcolor.isNotEmpty) {
    if (!_asciiLower(style).contains('background')) {
      if (style.isNotEmpty) style = '$style; ';
      style = '${style}background-color:$bgcolor';
    }
  }

  return style.isEmpty ? null : style;
}

String _stripDocumentMetadataElements(String html) {
  final withoutHead = _stripElementPair(html, 'head');
  return _stripElementPair(withoutHead, 'title');
}

String _stripElementPair(String html, String tag) {
  final openPattern = '<$tag';
  final closePattern = '</$tag';
  final stripped = StringBuffer();
  var offset = 0;

  while (true) {
    final startRel = _findAsciiCI(html.substring(offset), openPattern);
    if (startRel == null) break;
    final start = offset + startRel;
    stripped.write(html.substring(offset, start));

    final closeRel = _findAsciiCI(html.substring(start), closePattern);
    if (closeRel == null) {
      final openEndRel = _findTagEnd(html.substring(start));
      if (openEndRel != null) {
        offset = start + openEndRel + 1;
        continue;
      }
      offset = html.length;
      break;
    }
    final closeStart = start + closeRel;
    final closeEndRel = _findTagEnd(html.substring(closeStart));
    if (closeEndRel == null) {
      offset = html.length;
      break;
    }
    offset = closeStart + closeEndRel + 1;
  }

  stripped.write(html.substring(offset));
  return stripped.toString();
}

/// Finds [needle] (which must be lowercase ASCII) in [haystack], folding
/// only ASCII letters so indices stay aligned with the original string.
int? _findAsciiCI(String haystack, String needle) {
  final n = needle.length;
  if (n == 0) return 0;
  for (var i = 0; i + n <= haystack.length; i++) {
    var ok = true;
    for (var j = 0; j < n; j++) {
      var c = haystack.codeUnitAt(i + j);
      if (c >= 0x41 && c <= 0x5A) c += 0x20;
      if (c != needle.codeUnitAt(j)) {
        ok = false;
        break;
      }
    }
    if (ok) return i;
  }
  return null;
}

bool _asciiEqIgnoreCase(String a, String b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    var ca = a.codeUnitAt(i);
    var cb = b.codeUnitAt(i);
    if (ca >= 0x41 && ca <= 0x5A) ca += 0x20;
    if (cb >= 0x41 && cb <= 0x5A) cb += 0x20;
    if (ca != cb) return false;
  }
  return true;
}

String _asciiLower(String s) {
  final units = s.codeUnits;
  final out = List<int>.filled(units.length, 0);
  var changed = false;
  for (var i = 0; i < units.length; i++) {
    var c = units[i];
    if (c >= 0x41 && c <= 0x5A) {
      c += 0x20;
      changed = true;
    }
    out[i] = c;
  }
  return changed ? String.fromCharCodes(out) : s;
}

/// Index of the '>' closing the tag that starts at the beginning of
/// [html], respecting quoted attribute values.
int? _findTagEnd(String html) {
  int? quote;
  for (var idx = 0; idx < html.length; idx++) {
    final ch = html.codeUnitAt(idx);
    if (quote != null) {
      if (ch == quote) quote = null;
    } else if (ch == 0x22 || ch == 0x27) {
      quote = ch;
    } else if (ch == 0x3E) {
      return idx;
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// sanitizer.rs — CSS filtering
// ---------------------------------------------------------------------------

const List<String> _safeCssProperties = [
  'color',
  'background',
  'background-color',
  'font-family',
  'font-size',
  'font-style',
  'font-weight',
  'font-variant',
  'text-align',
  'text-decoration',
  'text-indent',
  'text-transform',
  'line-height',
  'letter-spacing',
  'word-spacing',
  'white-space',
  'vertical-align',
  'direction',
  'margin',
  'margin-top',
  'margin-right',
  'margin-bottom',
  'margin-left',
  'padding',
  'padding-top',
  'padding-right',
  'padding-bottom',
  'padding-left',
  'border',
  'border-top',
  'border-right',
  'border-bottom',
  'border-left',
  'border-color',
  'border-radius',
  'border-style',
  'border-top-left-radius',
  'border-top-right-radius',
  'border-bottom-right-radius',
  'border-bottom-left-radius',
  'border-width',
  'border-collapse',
  'border-spacing',
  'width',
  'max-width',
  'min-width',
  'height',
  'max-height',
  'min-height',
  'display',
  'opacity',
  'overflow',
  'overflow-x',
  'overflow-y',
  'visibility',
  'float',
  'clear',
  'list-style',
  'list-style-type',
  'table-layout',
];

bool _cssValueIsDangerous(String lowerValue) {
  return lowerValue.contains('url(') ||
      lowerValue.contains('image-set(') ||
      lowerValue.contains('-webkit-image-set(') ||
      lowerValue.contains('cross-fade(') ||
      lowerValue.contains('element(') ||
      lowerValue.contains('paint(') ||
      lowerValue.contains('expression(') ||
      lowerValue.contains('javascript:') ||
      lowerValue.contains('vbscript:') ||
      lowerValue.contains('data:') ||
      lowerValue.contains('@import') ||
      lowerValue.contains('\\');
}

/// Parses a CSS style string and keeps only properties from the safe
/// allowlist.
String _filterCssProperties(String style) {
  final kept = <String>[];
  for (final rawDecl in style.split(';')) {
    final decl = rawDecl.trim();
    if (decl.isEmpty) continue;
    final colon = decl.indexOf(':');
    if (colon < 0) continue;
    final prop = decl.substring(0, colon).trim().toLowerCase();
    final value = decl.substring(colon + 1).trim().toLowerCase();
    if (!_safeCssProperties.contains(prop)) continue;
    if (prop == 'background' && !_isSafeBackgroundShorthandValue(value)) {
      continue;
    }
    // Reject URL/script-bearing values and CSS escapes that hide them.
    if (_cssValueIsDangerous(value)) continue;
    kept.add(decl);
  }
  return kept.join('; ');
}

bool _isSafeBackgroundShorthandValue(String value) {
  var v = value.trim();
  if (v.endsWith('!important')) {
    v = v.substring(0, v.length - '!important'.length).trim();
  }
  v = v.toLowerCase();
  if (v.isEmpty || _cssValueIsDangerous(v)) return false;
  return v == 'none' ||
      v == 'transparent' ||
      v == 'currentcolor' ||
      _isHexColor(v) ||
      _isCssColorFunction(v) ||
      v.codeUnits.every((c) =>
          (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A));
}

bool _isRemoteLoadingCss(String value) {
  final lower = _asciiLower(value);
  return lower.contains('@import') ||
      lower.contains('url(') ||
      lower.contains('image-set(') ||
      lower.contains('-webkit-image-set(') ||
      lower.contains('cross-fade(') ||
      lower.contains('element(') ||
      lower.contains('paint(') ||
      lower.contains('expression(') ||
      lower.contains('javascript:') ||
      lower.contains('vbscript:') ||
      lower.contains('data:') ||
      lower.contains('\\');
}

String _sanitizeEmbeddedCss(String css) {
  final withoutImports = _removeCssImports(css);
  return _removeRemoteLoadingRules(withoutImports);
}

String _removeCssImports(String css) {
  final output = StringBuffer();
  var remaining = css;
  while (true) {
    final importStart = _findAsciiCI(remaining, '@import');
    if (importStart == null) break;
    output.write(remaining.substring(0, importStart));
    final afterImport = remaining.substring(importStart);
    final statementEnd = afterImport.indexOf(';');
    if (statementEnd >= 0) {
      remaining = afterImport.substring(statementEnd + 1);
    } else {
      remaining = '';
      break;
    }
  }
  output.write(remaining);
  return output.toString();
}

String _removeRemoteLoadingRules(String css) {
  final output = StringBuffer();
  var offset = 0;
  while (true) {
    final openRel = css.substring(offset).indexOf('{');
    if (openRel < 0) break;
    final open = offset + openRel;
    output.write(css.substring(offset, open));
    final closeRel = css.substring(open + 1).indexOf('}');
    if (closeRel >= 0) {
      final close = open + 1 + closeRel;
      final body = css.substring(open + 1, close);
      if (!_isRemoteLoadingCss(body)) {
        output.write('{');
        output.write(body);
        output.write('}');
      }
      offset = close + 1;
    } else {
      output.write(css.substring(open));
      offset = css.length;
      break;
    }
  }
  output.write(css.substring(offset));
  return output.toString();
}

bool _isHexColor(String value) {
  if (!value.startsWith('#')) return false;
  final hex = value.substring(1);
  if (!const [3, 4, 6, 8].contains(hex.length)) return false;
  return hex.codeUnits.every((c) =>
      (c >= 0x30 && c <= 0x39) ||
      (c >= 0x41 && c <= 0x46) ||
      (c >= 0x61 && c <= 0x66));
}

bool _isCssColorFunction(String value) {
  final openParen = value.indexOf('(');
  if (openParen < 0) return false;
  if (!value.endsWith(')')) return false;
  final function = value.substring(0, openParen);
  if (!const ['rgb', 'rgba', 'hsl', 'hsla'].contains(function)) return false;
  final inner = value.substring(openParen + 1, value.length - 1);
  return inner.codeUnits.every((c) =>
      (c >= 0x30 && c <= 0x39) ||
      c == 0x20 ||
      c == 0x09 ||
      c == 0x2E ||
      c == 0x2C ||
      c == 0x25 ||
      c == 0x2F ||
      c == 0x2B ||
      c == 0x2D);
}

// ---------------------------------------------------------------------------
// sanitizer.rs — embedded style / stylesheet preprocessing
// ---------------------------------------------------------------------------

String _preprocessEmbeddedStyles(String html, PrivacyMode mode) {
  if (!_allowEmbeddedStyles(mode) || _allowExternalStylesheets(mode)) {
    return html;
  }
  return _rewriteStyleTagContents(html, _sanitizeEmbeddedCss);
}

String _rewriteStyleTagContents(
  String html,
  String Function(String) rewrite,
) {
  final output = StringBuffer();
  var offset = 0;
  while (true) {
    final startRel = _findAsciiCI(html.substring(offset), '<style');
    if (startRel == null) break;
    final start = offset + startRel;
    output.write(html.substring(offset, start));
    final openEndRel = _findTagEnd(html.substring(start));
    if (openEndRel == null) {
      output.write(html.substring(start));
      return output.toString();
    }
    final contentStart = start + openEndRel + 1;
    output.write(html.substring(start, contentStart));
    final closeRel = _findAsciiCI(html.substring(contentStart), '</style');
    if (closeRel == null) {
      output.write(rewrite(html.substring(contentStart)));
      return output.toString();
    }
    final closeStart = contentStart + closeRel;
    output.write(rewrite(html.substring(contentStart, closeStart)));
    final closeEndRel = _findTagEnd(html.substring(closeStart));
    if (closeEndRel == null) {
      output.write(html.substring(closeStart));
      return output.toString();
    }
    final closeEnd = closeStart + closeEndRel + 1;
    output.write(html.substring(closeStart, closeEnd));
    offset = closeEnd;
  }
  output.write(html.substring(offset));
  return output.toString();
}

bool _isRasterDataImage(String value) {
  final trimmed = value.trim();
  final comma = trimmed.indexOf(',');
  if (comma < 0) return false;
  final header = trimmed.substring(0, comma);
  final payload = trimmed.substring(comma + 1);
  const allowed = [
    'data:image/png;base64',
    'data:image/jpeg;base64',
    'data:image/gif;base64',
    'data:image/webp;base64',
  ];
  final headerOk = allowed.any((a) => _asciiEqIgnoreCase(header, a));
  if (!headerOk) return false;
  if (payload.trim().isEmpty) return false;
  return payload.codeUnits.every((b) =>
      (b >= 0x30 && b <= 0x39) ||
      (b >= 0x41 && b <= 0x5A) ||
      (b >= 0x61 && b <= 0x7A) ||
      b == 43 ||
      b == 47 ||
      b == 61 ||
      b == 0x20 ||
      b == 0x09 ||
      b == 0x0A ||
      b == 0x0C ||
      b == 0x0D);
}

// ---------------------------------------------------------------------------
// sanitizer.rs — image preprocessing (tracker pixels, tracker domains,
// per-mode external image policy)
// ---------------------------------------------------------------------------

enum _ImgAction { remove, blockedPlaceholder, keep }

String _preprocessImages(
  String html,
  PrivacyMode mode,
  List<TrackerInfo> trackersBlocked,
  _IntRef imagesBlocked,
) {
  return _rewriteImgTags(html, (tagText, attrs) {
    final original = _firstAttr(attrs, 'src');
    // Mail documents have no website base URL. Resolve only network-path
    // references (to HTTPS), never paths against the sender or a <base> tag.
    final candidate = original == null || original.trim().isEmpty
        ? _firstSrcsetCandidate(_firstAttr(attrs, 'srcset'))
        : original;
    final web = _webImageSource(candidate);
    // A malformed HTTP(S) candidate must not be reinterpreted by WebKit
    // after our policy has classified it as non-network.
    if (web == null &&
        candidate != null &&
        _webImagePrefix.hasMatch(candidate.trim())) {
      return '';
    }
    final src = web?.url ?? original;
    final width = _firstAttr(attrs, 'width');
    final height = _firstAttr(attrs, 'height');
    final action = _processImgTag(
      web?.host,
      width,
      height,
      mode,
      trackersBlocked,
      imagesBlocked,
    );
    switch (action) {
      case _ImgAction.remove:
        return '';
      case _ImgAction.blockedPlaceholder:
        final srcVal = src ?? '';
        final altVal = _firstAttr(attrs, 'alt') ?? '';
        final label = altVal.trim().isEmpty
            ? 'Image blocked for privacy'
            : altVal;
        return '<div class="blocked-image" data-src="${_htmlEscape(srcVal)}">'
            '${_htmlEscape(label)}</div>';
      case _ImgAction.keep:
        return src == null || src == original
            ? null
            : _rebuildTagWithAttr(tagText, attrs, 'src', src);
    }
  });
}

_ImgAction _processImgTag(
  String? remoteHost,
  String? width,
  String? height,
  PrivacyMode mode,
  List<TrackerInfo> trackersBlocked,
  _IntRef imagesBlocked,
) {
  // Disabling privacy bypasses image/tracker blocking, and so does a
  // fully trusted sender. External stylesheets are still dropped.
  if (mode is PrivacyOff || mode is PrivacyTrustedSender) {
    return _ImgAction.keep;
  }

  // Tracking pixels are always blocked.
  if (isTrackingPixel(width, height)) {
    trackersBlocked.add(
      TrackerInfo(domain: remoteHost ?? '', trackerType: 'pixel'),
    );
    return _ImgAction.remove;
  }

  // Known tracker domains are always blocked.
  if (remoteHost != null) {
    if (isKnownTracker(remoteHost)) {
      trackersBlocked.add(
        TrackerInfo(domain: remoteHost, trackerType: 'domain'),
      );
      return _ImgAction.remove;
    }
    if (mode is PrivacyStrict) {
      imagesBlocked.value += 1;
      return _ImgAction.blockedPlaceholder;
    }
  }

  return _ImgAction.keep;
}

final _webImagePrefix = RegExp(r'^(?:https?:|//)', caseSensitive: false);
final _invalidWebImageChars = RegExp(r'[\x00-\x1f\x7f\\]');
final _srcsetFirstToken = RegExp(
  r'^[\t\n\f\r ]*([^\t\n\f\r ]+)(?:[\t\n\f\r ]+([^,]*))?',
);
final _srcsetDescriptor = RegExp(
  r'^(?:[1-9][0-9]*w|(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)x)$',
);

({String url, String host})? _webImageSource(String? raw) {
  if (raw == null) return null;
  final value = raw.trim();
  if (!_webImagePrefix.hasMatch(value) || _invalidWebImageChars.hasMatch(value)) {
    return null;
  }
  final absolute = value.startsWith('//') ? 'https:$value' : value;
  final uri = Uri.tryParse(absolute);
  if (uri == null ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.host.contains(' ') ||
      uri.userInfo.isNotEmpty ||
      (uri.scheme != 'https' && uri.scheme != 'http')) {
    return null;
  }
  // Keep the original path/query bytes; signed CDN URLs are sensitive to
  // re-encoding. Only the protocol needs canonicalizing.
  return (
    url: uri.scheme + absolute.substring(absolute.indexOf(':')),
    host: uri.host,
  );
}

/// Use one fallback when src is absent. Never pass srcset to the renderer:
/// all selected URLs must pass precisely the same checks as regular src.
String? _firstSrcsetCandidate(String? srcset) {
  if (srcset == null) return null;
  final match = _srcsetFirstToken.firstMatch(srcset);
  if (match == null) return null;
  final url = match[1]!;
  if (url.endsWith(',')) return url.replaceFirst(RegExp(r',+$'), '');
  final descriptor = (match[2] ?? '').trim();
  return descriptor.isEmpty || _srcsetDescriptor.hasMatch(descriptor)
      ? url
      : null;
}

// ---------------------------------------------------------------------------
// Tag scanning helpers (shared by the string-level passes)
// ---------------------------------------------------------------------------

/// One parsed attribute: [value] is null for a valueless attribute.
typedef _TagAttr = ({String name, String? value});

/// Parses the attributes of a raw tag string (`<img ...>`), skipping the
/// tag name itself. Values are returned raw (entity-encoded), in source
/// order; the first occurrence of a name wins for lookups.
List<_TagAttr> _parseTagAttributes(String tag) {
  final result = <_TagAttr>[];
  final len = tag.length;
  var index = 0;
  // Skip '<' and the tag name.
  if (index < len && tag.codeUnitAt(index) == 0x3C) index++;
  while (index < len && _isTagNameChar(tag.codeUnitAt(index))) {
    index++;
  }
  while (index < len) {
    while (index < len && _isAsciiWhitespace(tag.codeUnitAt(index))) {
      index++;
    }
    final nameStart = index;
    while (index < len && _isTagNameChar(tag.codeUnitAt(index))) {
      index++;
    }
    if (nameStart == index) {
      index++;
      continue;
    }
    final attrName = tag.substring(nameStart, index);
    while (index < len && _isAsciiWhitespace(tag.codeUnitAt(index))) {
      index++;
    }
    if (index >= len || tag.codeUnitAt(index) != 0x3D) {
      result.add((name: attrName, value: null));
      continue;
    }
    index++; // '='
    while (index < len && _isAsciiWhitespace(tag.codeUnitAt(index))) {
      index++;
    }
    if (index >= len) {
      result.add((name: attrName, value: ''));
      break;
    }
    final first = tag.codeUnitAt(index);
    String value;
    if (first == 0x22 || first == 0x27) {
      final quote = first;
      index++;
      final valueStart = index;
      while (index < len && tag.codeUnitAt(index) != quote) {
        index++;
      }
      value = tag.substring(valueStart, index);
      if (index < len) index++; // closing quote
    } else {
      final valueStart = index;
      while (index < len &&
          !_isAsciiWhitespace(tag.codeUnitAt(index)) &&
          tag.codeUnitAt(index) != 0x3E) {
        index++;
      }
      value = tag.substring(valueStart, index);
    }
    result.add((name: attrName, value: value));
  }
  return result;
}

bool _isTagNameChar(int c) =>
    (c >= 0x30 && c <= 0x39) ||
    (c >= 0x41 && c <= 0x5A) ||
    (c >= 0x61 && c <= 0x7A) ||
    c == 0x2D ||
    c == 0x3A ||
    c == 0x5F;

bool _isAsciiWhitespace(int c) =>
    c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0C || c == 0x0D;

/// lol_html-style attribute lookup: first occurrence, entity-decoded,
/// a valueless attribute reads as ''.
String? _firstAttr(List<_TagAttr> attrs, String name) {
  for (final attr in attrs) {
    if (_asciiEqIgnoreCase(attr.name, name)) {
      return _decodeAttrEntities(attr.value ?? '');
    }
  }
  return null;
}

/// Minimal entity decoding for attribute values read by the string
/// scanner: the common named references plus numeric references.
String _decodeAttrEntities(String value) {
  if (!value.contains('&')) return value;
  final out = StringBuffer();
  var i = 0;
  while (i < value.length) {
    if (value.codeUnitAt(i) == 0x26) {
      final semi = value.indexOf(';', i);
      if (semi > i && semi - i <= 10) {
        final ent = value.substring(i + 1, semi);
        String? rep;
        switch (ent) {
          case 'amp':
            rep = '&';
          case 'lt':
            rep = '<';
          case 'gt':
            rep = '>';
          case 'quot':
            rep = '"';
          case 'apos':
            rep = "'";
          case 'nbsp':
            rep = '\u00A0';
          default:
            if (ent.startsWith('#x') || ent.startsWith('#X')) {
              final code = int.tryParse(ent.substring(2), radix: 16);
              if (code != null) rep = String.fromCharCode(code);
            } else if (ent.startsWith('#')) {
              final code = int.tryParse(ent.substring(1));
              if (code != null) rep = String.fromCharCode(code);
            }
        }
        if (rep != null) {
          out.write(rep);
          i = semi + 1;
          continue;
        }
      }
    }
    out.write(value[i]);
    i++;
  }
  return out.toString();
}

/// Rebuilds a tag with one attribute replaced (used for CID src
/// rewriting). Attribute values are entity-decoded and re-escaped, the
/// tag name and attribute order are preserved.
String _rebuildTagWithAttr(
  String tagText,
  List<_TagAttr> attrs,
  String attrName,
  String newValue,
) {
  final selfClosing = tagText.endsWith('/>');
  var nameEnd = 1;
  while (nameEnd < tagText.length &&
      _isTagNameChar(tagText.codeUnitAt(nameEnd))) {
    nameEnd++;
  }
  final tagName = tagText.substring(1, nameEnd);
  final out = StringBuffer('<$tagName');
  var replaced = false;
  for (final attr in attrs) {
    if (!replaced && _asciiEqIgnoreCase(attr.name, attrName)) {
      out.write(' ${attr.name}="${_htmlEscape(newValue)}"');
      replaced = true;
    } else if (attr.value == null) {
      out.write(' ${attr.name}');
    } else {
      out.write(
          ' ${attr.name}="${_htmlEscape(_decodeAttrEntities(attr.value!))}"');
    }
  }
  if (!replaced) {
    out.write(' $attrName="${_htmlEscape(newValue)}"');
  }
  out.write(selfClosing ? '/>' : '>');
  return out.toString();
}

const List<String> _rawTextTags = [
  'style',
  'script',
  'textarea',
  'title',
  'xmp',
];

/// Walks [html] and rewrites every `<img>` tag through [rewrite]
/// (return null to keep the tag unchanged, '' to remove it). Comments,
/// raw-text elements and other tags are passed through untouched, so an
/// `<img` sequence inside them is not mistaken for an element.
String _rewriteImgTags(
  String html,
  String? Function(String tagText, List<_TagAttr> attrs) rewrite,
) {
  final out = StringBuffer();
  var copied = 0;
  var scan = 0;
  final len = html.length;

  while (scan < len) {
    final lt = html.indexOf('<', scan);
    if (lt < 0) break;
    if (html.startsWith('<!--', lt)) {
      final end = html.indexOf('-->', lt + 4);
      scan = end < 0 ? len : end + 3;
      continue;
    }
    if (lt + 1 >= len) break;
    final next = html.codeUnitAt(lt + 1);
    final isLetter = (next >= 0x41 && next <= 0x5A) ||
        (next >= 0x61 && next <= 0x7A);
    if (!isLetter && next != 0x2F) {
      scan = lt + 1;
      continue;
    }
    var nameEnd = lt + 1;
    if (next == 0x2F) nameEnd++;
    final nameStart = nameEnd;
    while (nameEnd < len && _isTagNameChar(html.codeUnitAt(nameEnd))) {
      nameEnd++;
    }
    final tagName = _asciiLower(html.substring(nameStart, nameEnd));
    final openEndRel = _findTagEnd(html.substring(lt));
    if (openEndRel == null) break;
    final tagEnd = lt + openEndRel + 1;

    if (next != 0x2F && tagName == 'img') {
      final tagText = html.substring(lt, tagEnd);
      final replacement = rewrite(tagText, _parseTagAttributes(tagText));
      if (replacement != null) {
        out.write(html.substring(copied, lt));
        out.write(replacement);
        copied = tagEnd;
      }
      scan = tagEnd;
      continue;
    }
    if (next != 0x2F && _rawTextTags.contains(tagName)) {
      final closeRel =
          _findAsciiCI(html.substring(tagEnd), '</$tagName');
      if (closeRel == null) {
        scan = len;
      } else {
        final closeStart = tagEnd + closeRel;
        final closeEndRel = _findTagEnd(html.substring(closeStart));
        scan = closeEndRel == null ? len : closeStart + closeEndRel + 1;
      }
      continue;
    }
    scan = tagEnd;
  }

  out.write(html.substring(copied));
  return out.toString();
}

// ---------------------------------------------------------------------------
// sanitizer.rs — DOM sanitization (ammonia equivalent over package:html)
// ---------------------------------------------------------------------------

const Set<String> _allowedTags = {
  'a',
  'abbr',
  'b',
  'blockquote',
  'br',
  'code',
  'dd',
  'div',
  'dl',
  'dt',
  'em',
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'hr',
  'i',
  'img',
  'li',
  'ol',
  'p',
  'pre',
  's',
  'span',
  'strong',
  'sub',
  'sup',
  'table',
  'tbody',
  'td',
  'th',
  'thead',
  'tr',
  'u',
  'ul',
  'center',
  'font',
};

/// ammonia's default clean-content tags: removed together with their
/// contents instead of being unwrapped.
const Set<String> _contentDropTags = {
  'script',
  'textarea',
  'title',
  'xmp',
  'iframe',
  'noembed',
  'noframes',
  'noscript',
};

const Map<String, Set<String>> _tagAttributes = {
  'a': {'href', 'title', 'target'},
  'img': {'src', 'alt', 'width', 'height', 'class'},
  'td': {'colspan', 'rowspan', 'align', 'valign'},
  'th': {'colspan', 'rowspan', 'align', 'valign'},
  'table': {'border', 'cellpadding', 'cellspacing', 'width', 'align'},
  'font': {'color', 'size', 'face'},
  'div': {'class', 'data-src'},
  'blockquote': {'cite'},
  'link': {'rel', 'href', 'type', 'media'},
};

const Set<String> _genericAttributes = {'style', 'class', 'dir', 'id'};

const Set<String> _voidElements = {
  'area',
  'base',
  'br',
  'col',
  'embed',
  'hr',
  'img',
  'input',
  'link',
  'meta',
  'param',
  'source',
  'track',
  'wbr',
};

String _serializeSanitizedNodes(List<Node> nodes, PrivacyMode mode) {
  return nodes.map((n) => _serializeSanitizedNode(n, mode)).join();
}

String _serializeSanitizedNode(Node node, PrivacyMode mode) {
  if (node is Text) return _escapeText(node.text);
  if (node is! Element) return ''; // comments and other nodes are dropped
  final tag = node.localName ?? '';

  if (tag == 'style') {
    if (!_allowEmbeddedStyles(mode)) return '';
    return _serializeSanitizedElement(node, mode, rawText: true);
  }
  if (tag == 'link') {
    if (!_allowExternalStylesheets(mode)) return '';
    final rel = _asciiLower(node.attributes['rel'] ?? '');
    final href = node.attributes['href'] ?? '';
    if (!_isStylesheetLinkAttrs(rel, href)) return '';
    return _serializeSanitizedElement(node, mode, rawText: false);
  }
  if (_contentDropTags.contains(tag)) return '';
  if (!_allowedTags.contains(tag)) {
    // Unwrap: keep the (sanitized) children, drop the tag itself.
    return _serializeSanitizedNodes(node.nodes, mode);
  }
  return _serializeSanitizedElement(node, mode, rawText: false);
}

String _serializeSanitizedElement(
  Element element,
  PrivacyMode mode, {
  required bool rawText,
}) {
  final tag = element.localName ?? '';
  _filterAttributesInPlace(element, tag);
  if (tag == 'a') {
    element.attributes['rel'] = 'noopener noreferrer';
  }
  final out = StringBuffer('<$tag');
  element.attributes.forEach((name, value) {
    out.write(' $name="${_escapeAttrValue(value)}"');
  });
  out.write('>');
  if (_voidElements.contains(tag)) return out.toString();
  if (rawText) {
    out.write(element.text);
  } else {
    out.write(_serializeSanitizedNodes(element.nodes, mode));
  }
  out.write('</$tag>');
  return out.toString();
}

void _filterAttributesInPlace(Element element, String tag) {
  final allowed = <String>{
    ...?_tagAttributes[tag],
    ..._genericAttributes,
  };
  // package:html types attribute keys as Object; snapshot them as the
  // strings they are at runtime and write the result back at the end.
  final attrs = <String, String>{
    for (final e in element.attributes.entries) e.key.toString(): e.value,
  };
  for (final name in attrs.keys.toList()) {
    final value = attrs[name]!;
    if (!allowed.contains(name)) {
      attrs.remove(name);
      continue;
    }
    // The Rust attribute filter runs before everything else: a data:
    // value survives only as a raster image source.
    final scheme = _valueScheme(value);
    if (scheme != null && _asciiEqIgnoreCase(scheme, 'data')) {
      if (tag == 'img' && name == 'src' && _isRasterDataImage(value)) {
        attrs[name] = value.trim();
      } else {
        attrs.remove(name);
      }
      continue;
    }
    if (name == 'style') {
      final filtered = _filterCssProperties(value);
      if (filtered.isEmpty) {
        attrs.remove(name);
      } else {
        attrs[name] = filtered;
      }
      continue;
    }
    if (_isUrlAttribute(tag, name) && !_urlSchemeAllowed(value)) {
      attrs.remove(name);
    }
  }
  element.attributes
    ..clear()
    ..addAll(attrs);
}

bool _isUrlAttribute(String tag, String name) {
  return (tag == 'a' && name == 'href') ||
      (tag == 'img' && name == 'src') ||
      (tag == 'blockquote' && name == 'cite') ||
      (tag == 'link' && name == 'href');
}

/// The scheme of an attribute value as the Rust filter computes it: the
/// part before the first ':', with ASCII whitespace/control removed.
String? _valueScheme(String value) {
  final colon = value.indexOf(':');
  if (colon < 0) return null;
  final part = value.substring(0, colon);
  final out = StringBuffer();
  for (final c in part.codeUnits) {
    if (_isAsciiWhitespace(c) || c < 0x20 || c == 0x7F) continue;
    out.writeCharCode(c);
  }
  return out.toString();
}

bool _urlSchemeAllowed(String value) {
  var i = 0;
  while (i < value.length && value.codeUnitAt(i) <= 0x20) {
    i++;
  }
  for (var j = i; j < value.length; j++) {
    final c = value.codeUnitAt(j);
    if (c == 0x3A) {
      // ':'
      final scheme = value.substring(i, j);
      if (!_isSchemeText(scheme)) return true; // not a scheme after all
      const allowed = {'http', 'https', 'mailto', 'data'};
      return allowed.contains(scheme.toLowerCase());
    }
    if (c == 0x2F || c == 0x3F || c == 0x23) return true; // '/', '?', '#'
  }
  return true; // relative URL
}

bool _isSchemeText(String scheme) {
  if (scheme.isEmpty) return false;
  final first = scheme.codeUnitAt(0);
  final firstOk = (first >= 0x41 && first <= 0x5A) ||
      (first >= 0x61 && first <= 0x7A);
  if (!firstOk) return false;
  return scheme.codeUnits.every((c) =>
      (c >= 0x30 && c <= 0x39) ||
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A) ||
      c == 0x2B ||
      c == 0x2D ||
      c == 0x2E);
}

// ---------------------------------------------------------------------------
// sanitizer.rs — linkification of text nodes
// ---------------------------------------------------------------------------

String _linkifyHtmlTextNodes(String html) {
  final fragment = parseFragment(html);
  return fragment.nodes
      .map((n) => _serializeLinkifiedNode(n, inAnchor: false))
      .join();
}

String _serializeLinkifiedNode(Node node, {required bool inAnchor}) {
  if (node is Text) {
    if (inAnchor) return _escapeText(node.text);
    return _linkifyTextToHtml(node.text) ?? _escapeText(node.text);
  }
  if (node is! Element) return '';
  final tag = node.localName ?? '';
  final out = StringBuffer('<$tag');
  node.attributes.forEach((name, value) {
    out.write(' $name="${_escapeAttrValue(value)}"');
  });
  out.write('>');
  if (_voidElements.contains(tag)) return out.toString();
  if (tag == 'style') {
    out.write(node.text);
    out.write('</$tag>');
    return out.toString();
  }
  final childInAnchor = inAnchor || tag == 'a';
  for (final child in node.nodes) {
    out.write(_serializeLinkifiedNode(child, inAnchor: childInAnchor));
  }
  out.write('</$tag>');
  return out.toString();
}

/// Returns the linkified HTML for [text], or null when nothing changed.
/// Operates on runes; [text] is the decoded text-node content.
String? _linkifyTextToHtml(String text) {
  final t = text.runes.toList();
  final output = StringBuffer();
  var lastCopied = 0;
  var index = 0;
  var changed = false;

  String slice(int from, int to) => String.fromCharCodes(t.sublist(from, to));

  while (index < t.length) {
    if (_startsWithHttpUrl(t, index)) {
      final rawEnd = _scanUrlEnd(t, index);
      final linkEnd = _trimUrlEnd(t, rawEnd);
      if (linkEnd > index) {
        output.write(_htmlEscape(slice(lastCopied, index)));
        final url = slice(index, linkEnd);
        _appendAnchor(output, url, url);
        lastCopied = linkEnd;
        index = linkEnd;
        changed = true;
        continue;
      }
    }

    final emailEnd = _scanEmailEnd(t, index);
    if (emailEnd != null) {
      final email = slice(index, emailEnd);
      output.write(_htmlEscape(slice(lastCopied, index)));
      _appendAnchor(output, 'mailto:$email', email);
      lastCopied = emailEnd;
      index = emailEnd;
      changed = true;
      continue;
    }

    index++;
  }

  if (!changed) return null;
  output.write(_htmlEscape(slice(lastCopied, t.length)));
  return output.toString();
}

void _appendAnchor(StringBuffer output, String href, String label) {
  output.write('<a href="');
  output.write(_htmlEscape(href));
  output.write('" target="_blank" rel="noopener noreferrer">');
  output.write(_htmlEscape(label));
  output.write('</a>');
}

bool _startsWithHttpUrl(List<int> text, int index) {
  bool matches(String s) {
    if (index + s.length > text.length) return false;
    for (var i = 0; i < s.length; i++) {
      if (text[index + i] != s.codeUnitAt(i)) return false;
    }
    return true;
  }

  return matches('http://') || matches('https://');
}

int _scanUrlEnd(List<int> text, int start) {
  var end = start;
  for (var i = start; i < text.length; i++) {
    final ch = text[i];
    if (_isWhitespaceRune(ch) ||
        ch == 0x3C ||
        ch == 0x3E ||
        ch == 0x22 ||
        ch == 0x27) {
      break;
    }
    end = i + 1;
  }
  return end;
}

int _trimUrlEnd(List<int> text, int end) {
  var e = end;
  while (e > 0) {
    final ch = text[e - 1];
    if (ch == 0x2E ||
        ch == 0x2C ||
        ch == 0x21 ||
        ch == 0x3F ||
        ch == 0x3A ||
        ch == 0x3B ||
        ch == 0x29 ||
        ch == 0x5D ||
        ch == 0x7D) {
      e--;
    } else {
      break;
    }
  }
  return e;
}

int? _scanEmailEnd(List<int> text, int start) {
  if (start > 0) {
    final previous = text[start - 1];
    if (_isEmailLocalChar(previous) || previous == 0x40) return null;
  }

  var index = start;
  var localLen = 0;
  while (index < text.length && _isEmailLocalChar(text[index])) {
    localLen++;
    index++;
  }
  if (localLen == 0 || index >= text.length || text[index] != 0x40) {
    return null;
  }
  index++; // '@'

  final domainStart = index;
  var hasDot = false;
  while (index < text.length && _isEmailDomainChar(text[index])) {
    if (text[index] == 0x2E) hasDot = true;
    index++;
  }
  while (index > domainStart &&
      (text[index - 1] == 0x2E || text[index - 1] == 0x2D)) {
    index--;
  }

  final domain = String.fromCharCodes(text.sublist(domainStart, index));
  if (!hasDot || !_domainHasValidLabels(domain)) return null;
  return index;
}

bool _domainHasValidLabels(String domain) {
  final labels = domain.split('.');
  if (labels.first.isEmpty) return false;
  var sawTld = false;
  for (final label in labels.skip(1)) {
    if (label.isEmpty) return false;
    sawTld = true;
    if (label.length >= 2 &&
        label.codeUnits.every((c) =>
            (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A))) {
      return true;
    }
  }
  return sawTld;
}

bool _isEmailLocalChar(int ch) =>
    (ch >= 0x30 && ch <= 0x39) ||
    (ch >= 0x41 && ch <= 0x5A) ||
    (ch >= 0x61 && ch <= 0x7A) ||
    ch == 0x2E ||
    ch == 0x5F ||
    ch == 0x25 ||
    ch == 0x2B ||
    ch == 0x2D;

bool _isEmailDomainChar(int ch) =>
    (ch >= 0x30 && ch <= 0x39) ||
    (ch >= 0x41 && ch <= 0x5A) ||
    (ch >= 0x61 && ch <= 0x7A) ||
    ch == 0x2E ||
    ch == 0x2D;

bool _isWhitespaceRune(int ch) =>
    ch == 0x20 ||
    ch == 0x09 ||
    ch == 0x0A ||
    ch == 0x0B ||
    ch == 0x0C ||
    ch == 0x0D ||
    ch == 0x85 ||
    ch == 0xA0 ||
    ch == 0x1680 ||
    (ch >= 0x2000 && ch <= 0x200A) ||
    ch == 0x2028 ||
    ch == 0x2029 ||
    ch == 0x202F ||
    ch == 0x205F ||
    ch == 0x3000;

// ---------------------------------------------------------------------------
// Escaping helpers
// ---------------------------------------------------------------------------

/// The Rust html_escape: &, <, > and double quote.
String _htmlEscape(String s) {
  return s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');
}

/// Text-node serialization escaping (html5 serializer rules).
String _escapeText(String s) {
  return s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('\u00A0', '&nbsp;');
}

/// Attribute-value serialization escaping (html5 serializer rules).
String _escapeAttrValue(String s) {
  return s
      .replaceAll('&', '&amp;')
      .replaceAll('"', '&quot;')
      .replaceAll('\u00A0', '&nbsp;');
}
