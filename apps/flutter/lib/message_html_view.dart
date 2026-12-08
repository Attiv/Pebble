import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';

import 'message_reading_theme.dart';
import 'mailto.dart';
import 'rust_api.dart' show ComposeDraft;

typedef MessageSelectionHandler = void Function(String text);

/// Normalize a selection read from the body view: platform WebViews
/// return either the raw string or its JSON encoding. The result is
/// trimmed and bounded to the assistant's input limit; an empty or
/// non-string result means there is no usable selection.
String? normalizeMessageSelection(Object? raw) {
  if (raw is! String) return null;
  var text = raw;
  if (text.startsWith('"')) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is String) text = decoded;
    } catch (_) {
      // Not a JSON string; treat the value as the raw selection.
    }
  }
  text = text.trim();
  if (text.isEmpty) return null;
  final runes = text.runes;
  if (runes.length > 20000) {
    text = String.fromCharCodes(runes.take(20000));
  }
  return text;
}

Uri? parseMessageWebLink(String value) {
  // Reject characters that URL parsers may normalize or display
  // misleadingly. A plain space is the one exception: real mail (for
  // example SharePoint sharing notices) carries unencoded spaces in
  // paths, so encode them instead of silently dropping the link.
  if (RegExp(r'[\x00-\x1f\x7f\\\u202a-\u202e\u2066-\u2069]').hasMatch(value)) {
    return null;
  }
  if (value.trim() != value) return null;
  final uri = Uri.tryParse(value.replaceAll(' ', '%20'));
  if (uri == null ||
      (uri.scheme != 'https' && uri.scheme != 'http') ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.host.contains(' ') ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri;
}

/// Defense in depth for HTML already sanitized by the Rust privacy boundary.
String buildMessageDocument(
  String sanitizedHtml, {
  required bool dark,
  required double fontSize,
  bool allowRemoteImages = false,
  MessageReadingTheme readingTheme = MessageReadingTheme.card,
}) =>
    '''<!doctype html>
<html><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; img-src data:${allowRemoteImages ? ' https: http:' : ''}; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-src 'none'; object-src 'none'">
<meta name="referrer" content="no-referrer">
<meta http-equiv="x-dns-prefetch-control" content="off">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Pebble message</title>
<style>
:root { color-scheme: ${dark ? 'dark' : 'light'}; }
body { margin: 0; padding: 0; background: ${dark ? readingTheme.darkPage : readingTheme.lightPage}; }
main { box-sizing: border-box; max-width: ${readingTheme.width == null ? 'none' : '${readingTheme.width}px'}; margin: 0 auto;
  padding: ${readingTheme.padding == 0 ? '0' : 'clamp(12px, 4vw, ${readingTheme.padding}px)'}; border-radius: 0;
  color-scheme: light; background: ${dark ? (readingTheme.darkPaper ?? readingTheme.paper) : readingTheme.paper}; color: ${dark ? (readingTheme.darkInk ?? readingTheme.ink) : readingTheme.ink};
  font-family: ${readingTheme.font}; font-size: ${fontSize}px;
  line-height: ${readingTheme.leading}; overflow-wrap: break-word; }
${readingTheme.headingFont == null ? '' : 'h1, h2, h3, h4, h5, h6 { font-family: ${readingTheme.headingFont}; }'}
img { max-width: 100%; height: auto; }
pre { white-space: pre-wrap; }
a { color: ${readingTheme.link}; text-decoration: underline; text-underline-offset: 0.15em; }
</style></head><body><main data-reading-theme="${readingTheme.name}">$sanitizedHtml</main></body></html>''';

class MessageHtmlView extends StatefulWidget {
  const MessageHtmlView({
    super.key,
    required this.sanitizedHtml,
    this.allowRemoteImages = false,
    this.readingTheme = MessageReadingTheme.card,
    this.onOpenMailto,
    this.onTranslateSelection,
    this.expandToContent = false,
  });

  final String sanitizedHtml;
  final bool allowRemoteImages;
  final MessageReadingTheme readingTheme;
  final OpenMailtoDraft? onOpenMailto;
  final MessageSelectionHandler? onTranslateSelection;

  /// 正文按内容高度撑开，让外层页面整体滚动（2026-12-08）。
  ///
  /// 开启后宿主会启用 JavaScript 来测量文档高度；邮件自带脚本仍被文档 CSP
  /// （`script-src 'none'`）拦死，宿主脚本只能读高度与用户自己的选区。
  final bool expandToContent;

  @override
  State<MessageHtmlView> createState() => MessageHtmlViewState();
}

class MessageHtmlViewState extends State<MessageHtmlView> {
  final _selectionFocus = FocusNode();
  Future<WebViewController>? _controller;
  String? _document;
  var _request = 0;
  var _loading = true;
  var _failed = false;
  var _openingLink = false;
  String? _selectedText;

  /// True when the view sits inside an ancestor scroll view (unbounded
  /// height): the body then sizes itself to the document height so the
  /// whole reader page scrolls as one surface instead of the body
  /// scrolling inside a fixed frame.
  bool _inScrollView = false;
  double? _contentHeight;
  Timer? _measureTimer;
  Completer<void>? _measureWait;

  void _setInScrollView(bool value) {
    if (value == _inScrollView || !mounted) return;
    // Only the sizing wrapper changes; the loaded document (and its
    // WebView controller) must survive layout-mode flips untouched.
    setState(() {
      _inScrollView = value;
      _contentHeight = null;
    });
    if (!value) return;
    // The document may already be loaded when the view becomes embedded.
    final future = _controller;
    if (future == null) return;
    final request = _request;
    unawaited(
      future
          .then((controller) async {
            if (!mounted || request != _request || !_inScrollView) return;
            await _installHeightObserver(controller, request);
            await _measureContentHeight(controller, request);
          })
          .catchError((Object _) {}),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateDocument();
  }

  @override
  void didUpdateWidget(MessageHtmlView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updateDocument();
  }

  void _updateDocument() {
    final dark = CupertinoTheme.brightnessOf(context) == Brightness.dark;
    final document = buildMessageDocument(
      widget.sanitizedHtml,
      dark: dark,
      fontSize: MediaQuery.textScalerOf(context)
          .scale(widget.readingTheme.fontSize),
      allowRemoteImages: widget.allowRemoteImages,
      readingTheme: widget.readingTheme,
    );
    if (document == _document) return;
    _document = document;
    _contentHeight = null;
    _selectedText = null;
    if (WebViewPlatform.instance == null) {
      ++_request;
      _loading = false;
      _failed = false;
      return;
    }
    _loading = true;
    _failed = false;
    _clearDocument();
    _controller = _createController(document, ++_request);
  }

  void _clearDocument() {
    // Replacing the old document cancels its resource loads without enabling JavaScript.
    unawaited(
      _controller
          ?.then((controller) => controller.loadHtmlString('<html></html>'))
          .catchError((Object _) {}),
    );
  }

  @override
  void dispose() {
    ++_request;
    _measureTimer?.cancel();
    _measureTimer = null;
    final wait = _measureWait;
    if (wait != null && !wait.isCompleted) wait.complete();
    _measureWait = null;
    _clearDocument();
    _selectionFocus.dispose();
    super.dispose();
  }

  Future<WebViewController> _createController(
    String document,
    int request,
  ) async {
    final controller = WebViewController(
      onPermissionRequest: (permission) => unawaited(permission.deny()),
    );
    // Host-initiated JavaScript is enabled only when a selection
    // handler is attached, and only so the host can read the user's
    // own selection on request. Page scripts stay blocked by the
    // document CSP (`script-src 'none'`) and the sanitized HTML.
    await controller.setJavaScriptMode(
      widget.onTranslateSelection == null && !widget.expandToContent
          ? JavaScriptMode.disabled
          : JavaScriptMode.unrestricted,
    );
    if (widget.expandToContent) {
      try {
        await controller.addJavaScriptChannel(
          'pebbleContentHeight',
          onMessageReceived: (message) =>
              _applyMeasuredHeight(message.message, request),
        );
        // 正文撑高后 WebView 自身没有可滚的内容，鼠标在正文上时滚轮会被它吃掉，
        // 外层页面就滚不动了。把滚轮与翻页键的增量转发给外层滚动视图。
        await controller.addJavaScriptChannel(
          'pebbleScroll',
          onMessageReceived: (message) => _applyWheel(message.message),
        );
      } catch (_) {
        // 平台不支持 JS 通道时退回到一次性测量，正文仍会撑高。
      }
    }
    await controller.setNavigationDelegate(
      NavigationDelegate(
        onNavigationRequest: (navigation) {
          if (navigation.isMainFrame && navigation.url == 'about:blank') {
            return NavigationDecision.navigate;
          }
          final mailto = widget.onOpenMailto == null
              ? null
              : parseMailtoDraft(navigation.url);
          if (mailto != null &&
              mounted &&
              request == _request &&
              !_loading &&
              !_failed) {
            unawaited(_openMailto(mailto, request));
            return NavigationDecision.prevent;
          }
          final uri = parseMessageWebLink(navigation.url);
          if (uri != null &&
              mounted &&
              request == _request &&
              !_loading &&
              !_failed) {
            // WebKit reports target="_blank" as a non-main frame; CSP forbids frames.
            unawaited(_openLink(uri, request));
          }
          return NavigationDecision.prevent;
        },
        onHttpAuthRequest: (auth) => auth.onCancel(),
        onPageFinished: (_) {
          if (mounted && request == _request) {
            setState(() => _loading = false);
            if (_inScrollView) {
              unawaited(_installHeightObserver(controller, request));
              unawaited(_measureContentHeight(controller, request));
            }
          }
        },
        onWebResourceError: (error) {
          if (mounted && request == _request && error.isForMainFrame == true) {
            setState(() => _failed = true);
          }
        },
      ),
    );
    if (controller.platform case final AndroidWebViewController android) {
      await android.setAllowFileAccess(false);
      await android.setAllowContentAccess(false);
      await android.setMixedContentMode(MixedContentMode.neverAllow);
    }
    // Never display a native view until every restriction has been applied.
    if (!mounted || request != _request) return controller;
    await controller.loadHtmlString(document);
    return controller;
  }

  /// Measure the rendered document height so an embedded WebView can
  /// take exactly the space its content needs and let the surrounding
  /// page scroll. Only possible when host JavaScript is enabled (the
  /// selection handler is attached); without it the caller falls back
  /// to a viewport-sized frame. Inline images settle after the first
  /// measurement, so measure again after a short delay.
  Future<void> _measureContentHeight(
    WebViewController controller,
    int request,
  ) async {
    if (!widget.expandToContent && widget.onTranslateSelection == null) {
      return;
    }
    for (final delay in const [Duration.zero, Duration(milliseconds: 450)]) {
      if (delay != Duration.zero) {
        // 可取消的等待：视图销毁时不能留下悬挂的定时器。
        final wait = Completer<void>();
        _measureTimer?.cancel();
        _measureTimer = Timer(delay, () {
          if (!wait.isCompleted) wait.complete();
        });
        _measureWait = wait;
        await wait.future;
        if (identical(_measureWait, wait)) _measureWait = null;
      }
      if (!mounted || request != _request || !_inScrollView) return;
      try {
        final raw = await controller.runJavaScriptReturningResult(
          'Math.max(document.documentElement.scrollHeight, '
          'document.body ? document.body.scrollHeight : 0)',
        );
        if (!mounted || request != _request || !_inScrollView) return;
        final value = raw is num
            ? raw.toDouble()
            : double.tryParse(raw.toString());
        if (value != null && value > 0) {
          final height = value.clamp(120.0, 200000.0);
          if (_contentHeight != height) {
            setState(() => _contentHeight = height);
          }
        }
      } catch (_) {
        return;
      }
    }
  }

  /// 装一个 ResizeObserver，文档高度变化（图片加载完、字体回落、宽度变化）
  /// 时主动上报，避免只在加载完成那一刻量一次。
  Future<void> _installHeightObserver(
    WebViewController controller,
    int request,
  ) async {
    if (!widget.expandToContent) return;
    if (!mounted || request != _request || !_inScrollView) return;
    try {
      await controller.runJavaScript(_heightObserverScript);
      await controller.runJavaScript(_wheelForwardScript);
    } catch (_) {
      // The one-shot measurements below still apply.
    }
  }

  void _applyMeasuredHeight(String raw, int request) {
    if (!mounted || request != _request || !_inScrollView) return;
    final value = double.tryParse(raw.trim());
    if (value == null || value <= 0) return;
    final height = value.clamp(120.0, 200000.0);
    if (_contentHeight != height) setState(() => _contentHeight = height);
  }

  /// 把 WebView 里的滚轮／翻页增量交给外层滚动视图（2026-12-08）。
  void _applyWheel(String raw) {
    if (!mounted || !_inScrollView) return;
    final delta = double.tryParse(raw.trim());
    if (delta == null || delta == 0) return;
    final scrollable = Scrollable.maybeOf(context);
    if (scrollable == null) return;
    final position = scrollable.position;
    if (!position.hasPixels) return;
    try {
      position.pointerScroll(delta);
    } catch (_) {
      // 视图正在销毁或滚动位置已失效时忽略这一帧。
    }
  }

  /// Read the user's current selection from the WebView body and hand
  /// it to the selection handler. Returns false when there is no
  /// usable selection (the fallback renderer offers translation from
  /// its selection toolbar instead), so callers can fall back to the
  /// whole message.
  Future<bool> translateCurrentSelection() async {
    final handler = widget.onTranslateSelection;
    final future = _controller;
    if (handler == null || future == null) return false;
    final request = _request;
    try {
      final controller = await future;
      if (!mounted || request != _request || _loading || _failed) {
        return false;
      }
      final raw = await controller.runJavaScriptReturningResult(
        'window.getSelection() ? window.getSelection().toString() : ""',
      );
      final text = normalizeMessageSelection(raw);
      if (text == null || !mounted || request != _request) return false;
      handler(text);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _openMailto(ComposeDraft draft, int request) async {
    if (_openingLink || widget.onOpenMailto == null) return;
    _openingLink = true;
    final open = widget.onOpenMailto!;
    bool current() =>
        mounted &&
        request == _request &&
        !_failed &&
        open == widget.onOpenMailto;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    try {
      final confirmed = await showCupertinoDialog<bool>(
        context: context,
        barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
        builder: (context) => CupertinoAlertDialog(
          title: Text(zh ? '根据邮件链接写信？' : 'Compose from this mail link?'),
          content: Text(
            [
              '${zh ? '收件人' : 'To'}: ${draft.to.join(', ')}',
              if (draft.cc.isNotEmpty)
                '${zh ? '抄送' : 'Cc'}: ${draft.cc.join(', ')}',
              if (draft.bcc.isNotEmpty)
                '${zh ? '密送' : 'Bcc'}: ${draft.bcc.join(', ')}',
              '${zh ? '主题' : 'Subject'}: ${draft.subject}',
            ].join('\n'),
            textDirection: TextDirection.ltr,
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, true),
              child: Text(zh ? '写邮件' : 'Compose'),
            ),
          ],
        ),
      );
      if (confirmed == true && current()) await open(draft, current);
    } catch (_) {
      // Callers report fixed errors without exposing the original mail link.
    } finally {
      _openingLink = false;
    }
  }

  Future<void> _openLink(Uri uri, int request) async {
    if (_openingLink) return;
    _openingLink = true;
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    try {
      final confirmed = await showCupertinoDialog<bool>(
        context: context,
        // Native WebView text must not show through the destination prompt.
        barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
        builder: (context) => CupertinoAlertDialog(
          title: Text(chinese ? '打开网页链接？' : 'Open web link?'),
          content: Column(
            children: [
              Text(
                chinese ? '将在 Pebble 外打开，并使用该网站自己的隐私规则。' : 'Opens outside Pebble, where the website’s own privacy rules apply.',
              ),
              const SizedBox(height: 12),
              Text(uri.toString(), textDirection: TextDirection.ltr),
            ],
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(chinese ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              onPressed: () {
                unawaited(
                  Clipboard.setData(ClipboardData(text: uri.toString())),
                );
                Navigator.pop(context, false);
              },
              child: Text(chinese ? '复制链接' : 'Copy link'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, true),
              child: Text(chinese ? '打开' : 'Open'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted || request != _request || _failed) {
        return;
      }
      var opened = false;
      try {
        if (await supportsLaunchMode(LaunchMode.externalApplication)) {
          if (!mounted || request != _request || _failed) return;
          opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
        }
      } catch (_) {
        // Native errors may contain private URLs or platform details.
      }
      if (!opened && mounted && request == _request) {
        await showCupertinoDialog<void>(
          context: context,
          barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
          builder: (context) => CupertinoAlertDialog(
            title: Text(chinese ? '无法打开链接' : 'Link unavailable'),
            content: Text(
              chinese ? '无法交给外部应用，请稍后重试。' : 'The link could not be opened in an external application. Try again later.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context),
                child: Text(chinese ? '完成' : 'Done'),
              ),
            ],
          ),
        );
      }
    } finally {
      _openingLink = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final embedded = !constraints.hasBoundedHeight;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _setInScrollView(embedded);
        });
        return _buildBody(context, embedded);
      },
    );
  }

  Widget _buildBody(BuildContext context, bool embedded) {
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    if (WebViewPlatform.instance == null) {
      if (Platform.isWindows || Platform.isLinux) {
        final request = _request;
        final theme = widget.readingTheme;
        final content = SelectableRegion(
          key: ValueKey(request),
          focusNode: _selectionFocus,
          selectionControls: cupertinoTextSelectionControls,
          onSelectionChanged: (content) {
            _selectedText = content?.plainText;
          },
          contextMenuBuilder: (context, state) {
            final items = [...state.contextMenuButtonItems];
            final handler = widget.onTranslateSelection;
            final selected = normalizeMessageSelection(_selectedText);
            if (handler != null && selected != null) {
              items.add(
                ContextMenuButtonItem(
                  label: Localizations.localeOf(context).languageCode == 'zh'
                      ? '翻译选区'
                      : 'Translate selection',
                  onPressed: () {
                    state.hideToolbar();
                    handler(selected);
                  },
                ),
              );
            }
            return CupertinoAdaptiveTextSelectionToolbar.buttonItems(
              anchors: state.contextMenuAnchors,
              buttonItems: items,
            );
          },
          child: HtmlWidget(
            relaxSmallTableWidths(widget.sanitizedHtml),
            key: ValueKey(request),
            factoryBuilder: () =>
                RestrictedMessageWidgetFactory(widget.allowRemoteImages),
            textStyle: TextStyle(
              fontSize: theme.fontSize,
              color: Color(
                int.parse(theme.ink.replaceFirst('#', 'ff'), radix: 16),
              ),
            ),
            onErrorBuilder: (_, _, _) =>
                Text(chinese ? '内容未加载' : 'Content unavailable'),
            customWidgetBuilder: (element) =>
                const {
                  'script',
                  'iframe',
                  'object',
                  'embed',
                  'form',
                  'input',
                  'link',
                  'base',
                  'audio',
                  'video',
                }.contains(element.localName)
                ? const SizedBox.shrink()
                : null,
            onTapUrl: (value) async {
              if (!mounted || request != _request || _openingLink) {
                return true;
              }
              final mailto = widget.onOpenMailto == null
                  ? null
                  : parseMailtoDraft(value);
              if (mailto != null) {
                await _openMailto(mailto, request);
              } else {
                final uri = parseMessageWebLink(value);
                if (uri != null) await _openLink(uri, request);
              }
              return true;
            },
          ),
        );
        return ColoredBox(
          color: Color(
            int.parse(theme.paper.replaceFirst('#', 'ff'), radix: 16),
          ),
          child: embedded
              ? Padding(padding: const EdgeInsets.all(20), child: content)
              : SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: content,
                ),
        );
      }
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            chinese ? '此平台的安全邮件阅读器尚未接入，请使用原客户端阅读正文。' : 'A secure message reader is not available on this platform yet. Read the body in the existing client.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    final view = FutureBuilder<WebViewController>(
      future: _controller,
      builder: (context, snapshot) {
        if (_failed || snapshot.hasError) {
          return Center(
            child: CupertinoButton(
              onPressed: () => setState(() {
                _document = null;
                _updateDocument();
              }),
              child: Text(
                chinese ? '正文加载失败，轻点重试' : 'Body unavailable. Tap to retry',
              ),
            ),
          );
        }
        return Stack(
          fit: StackFit.expand,
          children: [
            if (snapshot.connectionState == ConnectionState.done &&
                snapshot.hasData)
              WebViewWidget(
                key: ValueKey(_request),
                controller: snapshot.requireData,
              ),
            if (_loading)
              Center(
                child: Semantics(
                  label: chinese ? '正在加载正文' : 'Loading message body',
                  child: CupertinoActivityIndicator(
                    animating: ModalRoute.isCurrentOf(context) ?? true,
                  ),
                ),
              ),
          ],
        );
      },
    );
    if (!embedded) return view;
    return SizedBox(
      height: _contentHeight ?? MediaQuery.sizeOf(context).height * 0.75,
      child: view,
    );
  }
}

/// 文档高度观察脚本：立即上报一次，之后随内容尺寸变化持续上报。
const _heightObserverScript = r'''
(function () {
  if (window.__pebbleHeightWatch) return;
  window.__pebbleHeightWatch = true;
  function report() {
    var h = Math.max(
      document.documentElement ? document.documentElement.scrollHeight : 0,
      document.body ? document.body.scrollHeight : 0
    );
    if (h > 0 && window.pebbleContentHeight) {
      window.pebbleContentHeight.postMessage(String(h));
    }
  }
  report();
  try {
    new ResizeObserver(report).observe(document.documentElement);
    if (document.body) new ResizeObserver(report).observe(document.body);
  } catch (e) {}
  window.addEventListener('load', report);
  setTimeout(report, 400);
  setTimeout(report, 1200);
  setTimeout(report, 3000);
})();
''';

/// 滚轮／翻页键转发脚本：正文撑高后 WebView 自己滚不动，
/// 这里拦下增量交给外层页面滚动，避免「必须把鼠标移到正文外才能滚」。
const _wheelForwardScript = r'''
(function () {
  if (window.__pebbleWheelWatch) return;
  window.__pebbleWheelWatch = true;
  function send(delta) {
    if (delta && window.pebbleScroll) window.pebbleScroll.postMessage(String(delta));
  }
  window.addEventListener('wheel', function (e) {
    if (!window.pebbleScroll) return;
    if (e.ctrlKey) return; // 捏合缩放交给系统
    var dy = e.deltaY;
    if (e.deltaMode === 1) dy *= 16;
    else if (e.deltaMode === 2) dy *= window.innerHeight;
    e.preventDefault();
    send(dy);
  }, { passive: false });
  window.addEventListener('keydown', function (e) {
    if (!window.pebbleScroll || e.metaKey || e.ctrlKey || e.altKey) return;
    var page = window.innerHeight * 0.9;
    var dy = 0;
    switch (e.key) {
      case 'ArrowUp': dy = 40; break;
      case 'ArrowDown': dy = -40; break;
      case 'PageUp': dy = page; break;
      case 'PageDown': dy = -page; break;
      case ' ':
      case 'Spacebar': dy = e.shiftKey ? page : -page; break;
      case 'Home': dy = 1e7; break;
      case 'End': dy = -1e7; break;
      default: return;
    }
    e.preventDefault();
    send(dy);
  });
})();
''';

/// fwfh's table layout treats legacy pixel widths as hard
/// constraints, which crushes text cells inside nested email
/// tables (e.g. the Teams store buttons declared 44px wide).
/// Dropping small pixel widths lets cells size to their content,
/// the way browsers lay out these tables.
String relaxSmallTableWidths(String html) {
  final tagPattern = RegExp(r'<(table|td|th)\b[^>]*>', caseSensitive: false);
  return html.replaceAllMapped(tagPattern, (match) {
    var tag = match.group(0)!;
    tag = tag.replaceAllMapped(RegExp(r'\swidth="(\d+)"'), (m) {
      final value = int.tryParse(m.group(1)!) ?? 0;
      return value > 0 && value < 160 ? '' : m.group(0)!;
    });
    tag = tag.replaceAllMapped(RegExp(r'(style="[^"]*?)\bwidth:\s*(\d+)px'), (
      m,
    ) {
      final value = int.tryParse(m.group(2)!) ?? 0;
      return value > 0 && value < 160 ? m.group(1)! : m.group(0)!;
    });
    return tag;
  });
}

class RestrictedMessageWidgetFactory extends WidgetFactory {
  RestrictedMessageWidgetFactory(this.allowRemoteImages);
  final bool allowRemoteImages;

  @override
  ImageProvider? imageProviderFromAsset(String url) => null;

  @override
  ImageProvider? imageProviderFromFileUri(String url) => null;

  @override
  ImageProvider? imageProviderFromNetwork(String url) =>
      allowRemoteImages && parseMessageWebLink(url) != null
      ? super.imageProviderFromNetwork(url)
      : null;

  @override
  ImageProvider? imageProviderFromDataUri(String dataUri) {
    if (dataUri.length > 35 * 1024 * 1024) return null;
    try {
      final data = Uri.parse(dataUri).data;
      if (data == null ||
          !const {
            'image/png',
            'image/jpeg',
            'image/gif',
            'image/webp',
          }.contains(data.mimeType.toLowerCase())) {
        return null;
      }
      return super.imageProviderFromDataUri(dataUri);
    } catch (_) {
      return null;
    }
  }

  @override
  Widget? buildTooltip(BuildTree tree, Widget child, String message) =>
      Semantics(label: message, child: child);
}
