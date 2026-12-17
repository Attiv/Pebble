import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_tokens.dart';

import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_quill_delta_from_html/flutter_quill_delta_from_html.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';
import 'package:vsc_quill_delta_to_html/vsc_quill_delta_to_html.dart';

String composeTextHtml(String text) =>
    '<p>${const HtmlEscape().convert(text).replaceAll('\n', '<br>')}</p>';

class ComposeBodyController extends TextEditingController {
  ComposeBodyController({String text = '', this._html}) : super(text: text);

  String? _html;
  quill.QuillController? _editor;
  String? _delta;
  quill.QuillController? get editor => _editor;
  String? get bodyHtml => _html;
  bool get hasImportedHtml => _html != null && _editor == null;

  void replaceContent(String text, String? html) {
    _disposeEditor();
    _html = html;
    super.value = TextEditingValue(text: text);
    notifyListeners();
  }

  @override
  set text(String text) {
    final wasRich = _editor != null;
    replaceContent(text, null);
    if (wasRich) enableRichText();
  }

  void appendContent(String text, String? html, {bool prepend = false}) {
    if (_html == null && html == null) {
      this.text = prepend ? '$text${this.text}' : '${this.text}$text';
      return;
    }
    final original = _html ?? composeTextHtml(this.text);
    final addition = html ?? composeTextHtml(text);
    final wasRich = _editor != null;
    replaceContent(
      prepend ? '$text${this.text}' : '${this.text}$text',
      prepend ? '$addition$original' : '$original$addition',
    );
    if (wasRich) enableRichText();
  }

  void enableRichText() {
    if (_editor != null) return;
    final document = _html == null
        ? quill.Document.fromJson([
            {'insert': '$text\n'},
          ])
        : quill.Document.fromJson(
            HtmlToDelta()
                .convert(_html!)
                .toJson()
                .where((op) => op['insert'] is String)
                .toList(),
          );
    _editor = quill.QuillController(
      document: document,
      selection: const TextSelection.collapsed(offset: 0),
      config: const quill.QuillControllerConfig(
        // Quill's experimental option keeps pasted HTML outside the trusted editor input.
        // ignore: experimental_member_use
        clipboardConfig: quill.QuillClipboardConfig(
          // ignore: experimental_member_use
          enableExternalRichPaste: false,
        ),
      ),
    );
    _delta = jsonEncode(document.toDelta().toJson());
    _html ??= QuillDeltaToHtmlConverter(
      document.toDelta().toJson(),
      ConverterOptions.forEmail(),
    ).convert();
    _editor!.addListener(_editorChanged);
    notifyListeners();
  }

  void _editorChanged() {
    final editor = _editor!;
    final delta = editor.document.toDelta().toJson();
    final encoded = jsonEncode(delta);
    if (_delta == encoded) return;
    _delta = encoded;
    _html = QuillDeltaToHtmlConverter(
      delta,
      ConverterOptions.forEmail(),
    ).convert();
    final plain = editor.document.toPlainText();
    final next = TextEditingValue(
      text: plain.endsWith('\n') ? plain.substring(0, plain.length - 1) : plain,
      selection: editor.selection,
    );
    if (value == next) {
      notifyListeners();
    } else {
      super.value = next;
    }
  }

  void usePlainText() => replaceContent(text, null);

  void _disposeEditor() {
    _editor?.removeListener(_editorChanged);
    _editor?.dispose();
    _editor = null;
    _delta = null;
  }

  @override
  void dispose() {
    _disposeEditor();
    super.dispose();
  }
}

class ComposeBodyEditor extends StatefulWidget {
  const ComposeBodyEditor({
    super.key,
    required this.controller,
    required this.enabled,
    required this.fieldKey,
    required this.label,
    this.minLines = 10,
    this.ink,
    this.muted,
    this.touch = false,
  });
  final ComposeBodyController controller;
  final bool enabled;
  final String fieldKey;
  final String label;
  final int minLines;
  final Color? ink, muted;
  final bool touch;

  @override
  State<ComposeBodyEditor> createState() => _ComposeBodyEditorState();
}

class _ComposeBodyEditorState extends State<ComposeBodyEditor> {
  final _focus = FocusNode(debugLabel: 'Formatted message');
  final _scroll = ScrollController();
  bool _choosing = false;
  String? _error;

  @override
  void dispose() {
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    if (!widget.enabled || _choosing) return;
    final body = widget.controller;
    final rich = body.bodyHtml != null;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    _choosing = true;
    try {
      if (rich) {
        final confirmed = await showCupertinoDialog<bool>(
          context: context,
          builder: (dialog) => CupertinoAlertDialog(
            title: Text(
              body.hasImportedHtml
                  ? (zh ? '编辑格式化正文？' : 'Edit formatted message?')
                  : (zh ? '转换为纯文本？' : 'Convert to plain text?'),
            ),
            content: Text(
              body.hasImportedHtml
                  ? (zh
                        ? '开始编辑会将原始排版转换为编辑器支持的文字格式。表格和内嵌媒体的排版可能丢失；附件不受影响。取消会保留原文。'
                        : 'Editing converts the original layout to supported text formatting. Table and embedded-media layout may be lost; attachments are kept. Cancel preserves the original.')
                  : (zh
                        ? '正文文字会保留，字体、列表和链接格式会移除。'
                        : 'Message text is kept. Text, list and link formatting is removed.'),
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(dialog, false),
                child: Text(zh ? '取消' : 'Cancel'),
              ),
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(dialog, true),
                child: Text(
                  body.hasImportedHtml
                      ? (zh ? '编辑' : 'Edit')
                      : (zh ? '转换' : 'Convert'),
                ),
              ),
            ],
          ),
        );
        if (confirmed != true) return;
      }
      if (!mounted || !widget.enabled || widget.controller != body) return;
      if (body.editor != null) {
        body.usePlainText();
      } else {
        body.enableRichText();
        _focus.requestFocus();
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = zh
              ? '无法转换格式，原文已保留。'
              : 'Format conversion failed. The original is kept.',
        );
      }
    } finally {
      _choosing = false;
    }
  }

  void _format(quill.Attribute attribute) {
    final editor = widget.controller.editor;
    if (!widget.enabled || editor == null) return;
    final active =
        editor.getSelectionStyle().attributes[attribute.key]?.value ==
        attribute.value;
    editor.formatSelection(
      active ? quill.Attribute.clone(attribute, null) : attribute,
    );
    _focus.requestFocus();
  }

  Future<void> _link() async {
    final editor = widget.controller.editor;
    if (!widget.enabled || editor == null || _choosing) return;
    final selection = editor.selection;
    if (selection.isCollapsed) return;
    final text = TextEditingController(
      text:
          editor.getSelectionStyle().attributes[quill.Attribute.link.key]?.value
              as String? ??
          '',
    );
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    _choosing = true;
    try {
      final url = await showCupertinoDialog<String>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(zh ? '文字链接' : 'Text link'),
          content: CupertinoTextField(
            controller: text,
            autofocus: true,
            placeholder: 'https://',
            keyboardType: TextInputType.url,
            autocorrect: false,
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog),
              child: Text(zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, ''),
              child: Text(zh ? '移除' : 'Remove'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, text.text.trim()),
              child: Text(zh ? '应用' : 'Apply'),
            ),
          ],
        ),
      );
      if (!mounted ||
          !widget.enabled ||
          widget.controller.editor != editor ||
          url == null) {
        return;
      }
      final uri = Uri.tryParse(url);
      if (url.isNotEmpty &&
          (url.runes.any((c) => c <= 32 || c == 127) ||
              uri == null ||
              !{'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
              uri.host.isEmpty ||
              uri.userInfo.isNotEmpty)) {
        setState(
          () => _error = zh
              ? '请输入有效的 HTTP 或 HTTPS 链接。'
              : 'Enter a valid HTTP or HTTPS link.',
        );
        return;
      }
      editor.formatText(
        selection.start,
        selection.end - selection.start,
        quill.LinkAttribute(url.isEmpty ? null : url),
      );
      _focus.requestFocus();
    } finally {
      _choosing = false;
      WidgetsBinding.instance.addPostFrameCallback((_) => text.dispose());
    }
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.controller,
    builder: (context, _) {
      final zh = Localizations.localeOf(context).languageCode == 'zh';
      final body = widget.controller;
      final editor = body.editor;
      if (editor != null) editor.readOnly = !widget.enabled;
      Widget button(
        String id,
        String label,
        VoidCallback? action, {
        bool active = false,
        IconData? icon,
      }) => Semantics(
        toggled: active,
        label: icon == null ? null : label,
        child: CupertinoButton(
          key: ValueKey('${widget.fieldKey}-$id'),
          padding: icon == null
              ? const EdgeInsets.symmetric(horizontal: 12)
              : EdgeInsets.zero,
          minimumSize: widget.touch ? const Size(48, 48) : const Size(32, 32),
          color: active ? PebbleColors.sidebarActive.resolveFrom(context) : null,
          borderRadius: BorderRadius.circular(PebbleRadius.control),
          foregroundColor: widget.muted,
          onPressed: widget.enabled ? action : null,
          child: icon == null
              ? Text(label, style: const TextStyle(fontSize: 13))
              : Icon(
                  icon,
                  size: 15,
                  color: active ? PebbleColors.accent : null,
                ),
        ),
      );
      final textStyle = CupertinoTheme.of(context).textTheme.textStyle;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Padding(
                padding: const EdgeInsets.only(right: 5, top: 5, bottom: 5),
                child: Text(
                  widget.label,
                  style: TextStyle(
                    color: widget.muted,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              button(
                'format',
                body.hasImportedHtml
                    ? (zh ? '编辑格式' : 'Edit formatting')
                    : body.bodyHtml == null
                    ? (zh ? '启用格式' : 'Format message')
                    : (zh ? '转为纯文本' : 'Plain text'),
                _toggle,
              ),
              if (editor != null)
                for (final entry
                    in <(String, String, quill.Attribute, IconData)>[
                      (
                        'bold',
                        zh ? '粗体' : 'Bold',
                        quill.Attribute.bold,
                        CupertinoIcons.bold,
                      ),
                      (
                        'italic',
                        zh ? '斜体' : 'Italic',
                        quill.Attribute.italic,
                        CupertinoIcons.italic,
                      ),
                      (
                        'underline',
                        zh ? '下划线' : 'Underline',
                        quill.Attribute.underline,
                        CupertinoIcons.underline,
                      ),
                      (
                        'bullet',
                        zh ? '项目列表' : 'Bullets',
                        quill.Attribute.ul,
                        CupertinoIcons.list_bullet,
                      ),
                      (
                        'number',
                        zh ? '编号列表' : 'Numbers',
                        quill.Attribute.ol,
                        CupertinoIcons.list_number,
                      ),
                      (
                        'quote',
                        zh ? '引用' : 'Quote',
                        quill.Attribute.blockQuote,
                        CupertinoIcons.quote_bubble,
                      ),
                    ])
                  button(
                    entry.$1,
                    entry.$2,
                    () => _format(entry.$3),
                    icon: entry.$4,
                    active:
                        editor
                            .getSelectionStyle()
                            .attributes[entry.$3.key]
                            ?.value ==
                        entry.$3.value,
                  ),
              if (editor != null) ...[
                button(
                  'link',
                  zh ? '链接' : 'Link',
                  editor.selection.isCollapsed ? null : _link,
                  icon: CupertinoIcons.link,
                ),
                button(
                  'undo',
                  zh ? '撤销' : 'Undo',
                  editor.hasUndo ? editor.undo : null,
                  icon: CupertinoIcons.arrow_uturn_left,
                ),
                button(
                  'redo',
                  zh ? '重做' : 'Redo',
                  editor.hasRedo ? editor.redo : null,
                  icon: CupertinoIcons.arrow_uturn_right,
                ),
              ],
            ],
          ),
          if (_error != null) Semantics(liveRegion: true, child: Text(_error!)),
          if (body.hasImportedHtml)
            HtmlWidget(body.bodyHtml!, onTapUrl: (_) async => true)
          else if (editor == null)
            CupertinoTextField(
              key: ValueKey(widget.fieldKey),
              controller: body,
              enabled: widget.enabled,
              keyboardType: TextInputType.multiline,
              minLines: widget.minLines,
              maxLines: null,
              style: TextStyle(
                fontSize: widget.touch ? 17 : 16,
                height: 1.56,
                color: widget.ink,
              ),
              decoration: const BoxDecoration(),
              placeholder: zh ? '开始写邮件…' : 'Write your message…',
              placeholderStyle: TextStyle(
                color: widget.muted,
                fontSize: widget.touch ? 16 : 15,
              ),
              padding: const EdgeInsets.symmetric(vertical: 10),
            )
          else
            Localizations(
              locale: Localizations.localeOf(context),
              delegates: quill.FlutterQuillLocalizations.localizationsDelegates,
              child: Semantics(
                label: widget.label,
                child: quill.QuillEditor(
                  key: ValueKey('${widget.fieldKey}-rich'),
                  controller: editor,
                  focusNode: _focus,
                  scrollController: _scroll,
                  config: quill.QuillEditorConfig(
                    scrollable: false,
                    minHeight: widget.minLines * 24,
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    textSelectionControls: cupertinoTextSelectionControls,
                    contextMenuBuilder: (context, state) =>
                        CupertinoAdaptiveTextSelectionToolbar.buttonItems(
                          anchors: state.contextMenuAnchors,
                          buttonItems: state.contextMenuButtonItems,
                        ),
                    onLaunchUrl: (_) {},
                    customStyles: quill.DefaultStyles(
                      paragraph: quill.DefaultTextBlockStyle(
                        textStyle.copyWith(
                          fontSize: widget.touch ? 16 : 15,
                          height: 1.65,
                          color: widget.ink,
                        ),
                        const quill.HorizontalSpacing(0, 0),
                        const quill.VerticalSpacing(0, 0),
                        const quill.VerticalSpacing(0, 0),
                        null,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          const SizedBox(height: 16),
        ],
      );
    },
  );
}
