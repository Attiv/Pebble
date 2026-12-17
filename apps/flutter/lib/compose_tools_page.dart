import 'dart:async';
import 'dart:typed_data';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'pebble_tokens.dart';
import 'package:file_selector/file_selector.dart';

import 'pebble_secondary.dart';
import 'compose_body_editor.dart';
import 'document_files.dart';
import 'legacy_compose_preferences.dart';
import 'mail_actions.dart';
import 'pebble_form.dart';
import 'rust_api.dart';

typedef ComposeToolSelection = ({
  SavedEmailTemplate? template,
  SavedEmailSignature? signature,
});

class ComposeToolsPage extends StatefulWidget {
  const ComposeToolsPage({
    super.key,
    required this.directory,
    required this.account,
    required this.actions,
    required this.subject,
    required this.bodyText,
    this.bodyHtml,
    this.pickLegacyPreferences = pickDocument,
  });
  final String directory;
  final AccountSummary account;
  final ProfileMailActions actions;
  final String subject;
  final String bodyText;
  final String? bodyHtml;
  final Future<({String name, Uint8List bytes})?> Function({
    required int maximumBytes,
    List<XTypeGroup> types,
  })
  pickLegacyPreferences;

  @override
  State<ComposeToolsPage> createState() => _ComposeToolsPageState();
}

class _ComposeToolsPageState extends State<ComposeToolsPage> {
  final _signature = ComposeBodyController();
  final _name = TextEditingController();
  List<SavedEmailTemplate> _templates = [];
  SavedEmailSignature? _initialSignature;
  String? _status;
  var _loading = false;
  var _busy = false;
  var _invalid = false;
  var _closed = false;
  var _allowPop = false;
  var _confirming = false;
  var _request = 0;
  bool get _current =>
      mounted && !_invalid && !_closed && widget.actions.authorized;
  bool get _signatureDirty =>
      _initialSignature != null &&
      (_signature.text != _initialSignature!.bodyText ||
          _signature.bodyHtml != _initialSignature!.bodyHtml);
  bool get _dirty => _signatureDirty || _name.text.isNotEmpty;
  bool get _ready =>
      _current &&
      !_loading &&
      !_busy &&
      !_confirming &&
      _initialSignature != null;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';

  @override
  void initState() {
    super.initState();
    widget.actions.addListener(_sessionChanged);
    _signature.addListener(_signatureChanged);
    _load();
  }

  void _signatureChanged() {
    if (_current && !_loading && !_busy) setState(() => _status = null);
  }

  void _sessionChanged() {
    if (!_invalid && !widget.actions.authorized) {
      setState(() {
        _invalid = true;
        _request++;
        _initialSignature = null;
        _signature.replaceContent('', null);
        _name.clear();
        _templates = [];
        _status = null;
      });
    }
  }

  @override
  void dispose() {
    _closed = true;
    widget.actions.removeListener(_sessionChanged);
    _signature.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!_current || _loading || _busy || _dirty) return;
    final request = ++_request;
    setState(() {
      _loading = true;
      _status = null;
    });
    try {
      final result = await (
        widget.actions.listEmailTemplates(
          directory: widget.directory,
          accountId: widget.account.id,
          isCurrent: () => _current && request == _request,
        ),
        widget.actions.getEmailSignature(
          directory: widget.directory,
          accountId: widget.account.id,
          isCurrent: () => _current && request == _request,
        ),
      ).wait;
      if (!_current || request != _request) return;
      setState(() {
        _templates = List.of(result.$1);
        _initialSignature = result.$2;
        _signature.replaceContent(result.$2.bodyText, result.$2.bodyHtml);
      });
    } catch (_) {
      if (_current && request == _request) setState(() => _status = 'error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _saveSignature() async {
    if (!_ready) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    final value = _signature.text;
    final html = _signature.bodyHtml;
    try {
      await widget.actions.setEmailSignature(
        directory: widget.directory,
        accountId: widget.account.id,
        signature: value,
        signatureHtml: html,
        isCurrent: () => _current,
      );
      if (_current) {
        setState(() {
          _initialSignature = SavedEmailSignature(
            bodyText: value.trim().isEmpty ? '' : value,
            bodyHtml: value.trim().isEmpty ? null : html,
          );
          _signature.replaceContent(
            _initialSignature!.bodyText,
            _initialSignature!.bodyHtml,
          );
          _status = 'signature';
        });
      }
    } catch (_) {
      if (_current) setState(() => _status = 'error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveTemplate() async {
    if (!_ready) return;
    if (_name.text.trim().isEmpty) {
      setState(() => _status = 'name');
      return;
    }
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final template = await widget.actions.saveEmailTemplate(
        directory: widget.directory,
        accountId: widget.account.id,
        name: _name.text,
        subject: widget.subject,
        bodyText: widget.bodyText,
        bodyHtml: widget.bodyHtml,
        isCurrent: () => _current,
      );
      if (_current) {
        setState(() {
          _templates.add(template);
          _name.clear();
          _status = 'template';
        });
      }
    } catch (_) {
      if (_current) setState(() => _status = 'error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(SavedEmailTemplate template) async {
    if (!_ready) return;
    setState(() => _confirming = true);
    final allow = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: Text(_zh ? '删除此模板？' : 'Delete this template?'),
        content: Text(template.name),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: Text(_zh ? '取消' : 'Cancel'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: Text(_zh ? '删除' : 'Delete'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    setState(() => _confirming = false);
    if (allow != true || !_ready) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      await widget.actions.deleteEmailTemplate(
        directory: widget.directory,
        accountId: widget.account.id,
        templateId: template.id,
        isCurrent: () => _current,
      );
      if (_current) {
        setState(() => _templates.removeWhere((t) => t.id == template.id));
      }
    } catch (_) {
      if (_current) setState(() => _status = 'error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit(SavedEmailTemplate template) async {
    if (!_ready) return;
    final updated = await Navigator.of(context, rootNavigator: true)
        .push<SavedEmailTemplate>(
          CupertinoPageRoute(
            builder: (_) => _EmailTemplateEditorPage(
              directory: widget.directory,
              accountId: widget.account.id,
              actions: widget.actions,
              template: template,
            ),
          ),
        );
    if (!_current || updated == null) return;
    setState(() {
      final index = _templates.indexWhere((item) => item.id == updated.id);
      if (index >= 0) _templates[index] = updated;
      _status = 'template';
    });
  }

  Future<void> _importLegacy() async {
    if (!_ready || _dirty) return;
    final generation = widget.actions.authorizationGeneration;
    bool current() =>
        _current && generation == widget.actions.authorizationGeneration;
    setState(() {
      _busy = true;
      _status = null;
    });
    var attempted = false;
    try {
      final file = await widget.pickLegacyPreferences(
        maximumBytes: legacyComposeMaximumBytes,
        types: const [
          XTypeGroup(
            label: 'Pebble compose preferences',
            extensions: ['json'],
            mimeTypes: ['application/json'],
            uniformTypeIdentifiers: ['public.json'],
          ),
        ],
      );
      if (!mounted || !current() || file == null) return;
      final imported = parseLegacyComposePreferences(file.bytes);
      final signature = imported.signatures[widget.account.id];
      final allow = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(
            _zh ? '导入旧版模板与签名？' : 'Import legacy templates and signature?',
          ),
          content: Text(
            _zh
                ? '导入 ${imported.templates.length} 个共用模板${signature == null ? '；文件没有此账户的签名' : '及此账户签名'}。现有模板不覆盖，相同内容去重；已保存或已清空的签名保持不变。原文件不修改。'
                : 'Import ${imported.templates.length} shared templates${signature == null ? '; no signature matches this account' : ' and this account’s signature'}. Existing templates are kept; matching content is deduplicated. Saved or explicitly cleared signatures are preserved. The file is unchanged.',
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(_zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(_zh ? '导入' : 'Import'),
            ),
          ],
        ),
      );
      if (!current() || allow != true) return;
      attempted = true;
      for (final template in imported.templates) {
        if (!current()) return;
        await widget.actions.importEmailTemplate(
          directory: widget.directory,
          accountId: widget.account.id,
          name: template.name,
          subject: template.subject,
          bodyHtml: template.bodyHtml,
          isCurrent: current,
        );
      }
      if (!current()) return;
      if (signature != null) {
        await widget.actions.migrateEmailSignatureIfAbsent(
          directory: widget.directory,
          accountId: widget.account.id,
          signature: signature,
          isCurrent: current,
        );
      }
      if (current()) setState(() => _status = 'imported');
    } catch (_) {
      if (current()) setState(() => _status = 'importError');
    } finally {
      if (mounted) setState(() => _busy = false);
      if (attempted && current()) {
        final status = _status;
        await _load();
        if (current() && _status == null) setState(() => _status = status);
      }
    }
  }

  Future<void> _close([ComposeToolSelection? selection]) async {
    if (_busy || _confirming || _closed) return;
    if (selection != null && !_current) return;
    if (_dirty && !_invalid) {
      setState(() => _confirming = true);
      final discard = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(_zh ? '放弃未保存的更改？' : 'Discard unsaved changes?'),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(_zh ? '继续编辑' : 'Keep editing'),
            ),
            CupertinoDialogAction(
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(context, true),
              child: Text(_zh ? '放弃更改' : 'Discard changes'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      setState(() => _confirming = false);
      if (discard != true) return;
    }
    if (selection != null && !_current) return;
    setState(() {
      _allowPop = true;
      _closed = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.pop(context, selection);
    });
  }

  @override
  Widget build(BuildContext context) {
    Widget label(String value) => Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
      child: Text(value),
    );
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_close());
      },
      child: PebbleWorkspacePage(
      area: PebbleArea.writing,
        navigationBar: CupertinoNavigationBar(
          automaticallyImplyLeading: false,
          leading: CupertinoButton(
            foregroundColor: CupertinoColors.label.resolveFrom(context),
            padding: EdgeInsets.zero,
            onPressed: _busy || _confirming ? null : () => _close(),
            child: Text(_zh ? '关闭' : 'Close'),
          ),
          middle: Text(_zh ? '模板与签名' : 'Templates & signature'),
        ),
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.only(bottom: 24),
                children: [
              const PebbleRouteIntro('把常用文案整理为模板与签名。', 'Keep reusable text and signatures together.', inset: true),
                  label(widget.account.email),
                  if (_invalid)
                    label(
                      _zh
                          ? '编辑权限已失效，请关闭后重新打开。'
                          : 'Editing access ended. Close and reopen this page.',
                    ),
                  if (_loading || _busy)
                    Center(
                      child: CupertinoActivityIndicator(
                        animating: ModalRoute.isCurrentOf(context) ?? true,
                      ),
                    ),
                  if (!_invalid && _initialSignature == null && !_loading)
                    CupertinoButton(
                      onPressed: _busy ? null : _load,
                      child: Text(_zh ? '重新加载' : 'Reload'),
                    ),
                  if (_status != null)
                    Semantics(
                      liveRegion: true,
                      child: label(switch (_status!) {
                        'signature' => _zh ? '签名已保存。' : 'Signature saved.',
                        'template' => _zh ? '模板已保存。' : 'Template saved.',
                        'name' => _zh ? '请输入模板名称。' : 'Enter a template name.',
                        'imported' => _zh ? '旧版内容已导入，现有值已保留。' : 'Legacy content imported; existing values were kept.',
                        'importError' =>
                          _zh ? '导入未完成。已导入的内容保留，可选同一文件重试；原文件未修改。' : 'Import did not finish. Completed imports are kept; retry the same file. The source file is unchanged.',
                        _ => _zh ? '操作失败，输入已保留。请检查资料库权限和内容长度后重试。' : 'The action failed. Input is retained. Check profile access and content length, then retry.',
                      }),
                    ),
                  CupertinoButton(
                    key: const ValueKey('import-legacy-compose-preferences'),
                    onPressed: _ready && !_dirty ? _importLegacy : null,
                    child: Text(
                      _zh
                          ? '导入旧版模板与签名'
                          : 'Import legacy templates and signature',
                    ),
                  ),
                  label(_zh ? '此账户签名' : 'Signature for this account'),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: ComposeBodyEditor(
                      controller: _signature,
                      enabled: _ready,
                      fieldKey: 'email-signature',
                      label: _zh ? '签名' : 'Signature',
                      minLines: 3,
                    ),
                  ),
                  label(
                    _zh
                        ? '支持文字格式，文字和 HTML 各限 64 KiB。清空并保存可停用。旧客户端仍读取纯文本；保存不会修改当前邮件。'
                        : 'Text and formatting, up to 64 KiB each. Clear and save to disable. Legacy clients keep the plain text; saving leaves the current message unchanged.',
                  ),
                  Wrap(
                    alignment: WrapAlignment.center,
                    children: [
                      CupertinoButton(
                        key: const ValueKey('save-email-signature'),
                        onPressed: _ready && _signatureDirty
                            ? _saveSignature
                            : null,
                        child: Text(_zh ? '保存签名' : 'Save signature'),
                      ),
                      CupertinoButton(
                        key: const ValueKey('insert-email-signature'),
                        onPressed:
                            _ready &&
                                !_signatureDirty &&
                                _initialSignature!.bodyText.isNotEmpty
                            ? () => _close((
                                template: null,
                                signature: _initialSignature,
                              ))
                            : null,
                        child: Text(_zh ? '插入已保存签名' : 'Insert saved signature'),
                      ),
                    ],
                  ),
                  label(_zh ? '将当前邮件保存为模板' : 'Save this message as a template'),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: PebbleFormField(
  fieldKey: const ValueKey('email-template-name'),
  controller: _name,
  label: _zh ? '模板名称' : 'Template name',
  enabled: _ready,
  maxLength: 256,
  onChanged: (_) => setState(() => _status = null),
),
                  ),
                  label(
                    _invalid
                        ? ''
                        : widget.subject.isEmpty
                        ? (_zh ? '无主题' : 'No subject')
                        : widget.subject,
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: Text(
                      _invalid ? '' : widget.bodyText,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  label(
                    _zh ? '模板在此资料库的账户间共用，保存主题、正文和文字格式。收件人和附件不会保存。' : 'Templates are shared by accounts in this profile and preserve subject, body and text formatting. Recipients and attachments are excluded.',
                  ),
                  CupertinoButton(
                    key: const ValueKey('save-email-template'),
                    onPressed: _ready ? _saveTemplate : null,
                    child: Text(_zh ? '保存为模板' : 'Save as template'),
                  ),
                  CupertinoListSection.insetGrouped(
                  backgroundColor: CupertinoColors.transparent,
                  decoration:BoxDecoration(color:PebbleColors.card.resolveFrom(context),borderRadius:BorderRadius.circular(PebbleRadius.card)),
                    header: Text(_zh ? '已保存模板' : 'Saved templates'),
                    children: [
                      if (_templates.isEmpty)
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text(_zh ? '暂无模板。' : 'No templates.'),
                        ),
                      for (final template in _templates)
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            CupertinoListTile(
                              title: Text(
                                template.name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                template.subject,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                              ),
                              child: Text(
                                template.bodyText,
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            Wrap(
                              alignment: WrapAlignment.end,
                              children: [
                                CupertinoButton(
                                  key: ValueKey(
                                    'edit-email-template-${template.id}',
                                  ),
                                  onPressed: _ready
                                      ? () => _edit(template)
                                      : null,
                                  child: Text(_zh ? '编辑' : 'Edit'),
                                ),
                                CupertinoButton(
                                  onPressed: _ready
                                      ? () => _close((
                                          template: template,
                                          signature: null,
                                        ))
                                      : null,
                                  child: Text(_zh ? '应用模板' : 'Use template'),
                                ),
                                CupertinoButton(
                                  onPressed: _ready
                                      ? () => _delete(template)
                                      : null,
                                  child: Text(
                                    _zh ? '删除' : 'Delete',
                                    style: TextStyle(
                                      color: CupertinoColors.destructiveRed
                                          .resolveFrom(context),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EmailTemplateEditorPage extends StatefulWidget {
  const _EmailTemplateEditorPage({
    required this.directory,
    required this.accountId,
    required this.actions,
    required this.template,
  });

  final String directory;
  final String accountId;
  final ProfileMailActions actions;
  final SavedEmailTemplate template;

  @override
  State<_EmailTemplateEditorPage> createState() =>
      _EmailTemplateEditorPageState();
}

class _EmailTemplateEditorPageState extends State<_EmailTemplateEditorPage> {
  late final _name = TextEditingController(text: widget.template.name);
  late final _subject = TextEditingController(text: widget.template.subject);
  late final _body = ComposeBodyController(
    text: widget.template.bodyText,
    html: widget.template.bodyHtml,
  );
  var _busy = false;
  var _confirming = false;
  var _invalid = false;
  var _allowPop = false;
  String? _status;

  bool get _current => mounted && !_invalid && widget.actions.authorized;
  bool get _ready => _current && !_busy && !_confirming;
  bool get _dirty =>
      _name.text != widget.template.name ||
      _subject.text != widget.template.subject ||
      _body.text != widget.template.bodyText ||
      _body.bodyHtml != widget.template.bodyHtml;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';

  @override
  void initState() {
    super.initState();
    widget.actions.addListener(_sessionChanged);
  }

  void _sessionChanged() {
    if (_invalid || widget.actions.authorized) return;
    setState(() {
      _invalid = true;
      _name.clear();
      _subject.clear();
      _body.replaceContent('', null);
      _status = null;
    });
  }

  @override
  void dispose() {
    widget.actions.removeListener(_sessionChanged);
    _name.dispose();
    _subject.dispose();
    _body.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_ready) return;
    if (_name.text.trim().isEmpty) {
      setState(() => _status = 'name');
      return;
    }
    final generation = widget.actions.authorizationGeneration;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final updated = await widget.actions.updateEmailTemplate(
        directory: widget.directory,
        accountId: widget.accountId,
        templateId: widget.template.id,
        name: _name.text,
        subject: _subject.text,
        bodyText: _body.text,
        bodyHtml: _body.bodyHtml,
        isCurrent: () =>
            _current && generation == widget.actions.authorizationGeneration,
      );
      if (mounted &&
          _current &&
          generation == widget.actions.authorizationGeneration) {
        setState(() => _allowPop = true);
        Navigator.pop(context, updated);
      }
    } catch (_) {
      if (mounted &&
          _current &&
          generation == widget.actions.authorizationGeneration) {
        setState(() => _status = 'error');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _close() async {
    if (_busy || _confirming || _allowPop) return;
    if (_dirty && !_invalid) {
      setState(() => _confirming = true);
      final discard = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(_zh ? '放弃未保存的更改？' : 'Discard unsaved changes?'),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(_zh ? '继续编辑' : 'Keep editing'),
            ),
            CupertinoDialogAction(
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(_zh ? '放弃更改' : 'Discard changes'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      setState(() => _confirming = false);
      if (discard != true) return;
    }
    setState(() => _allowPop = true);
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    Widget field(String label, String key, TextEditingController controller) =>
        Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(label),
              const SizedBox(height: 8),
              CupertinoTextField(
                key: ValueKey(key),
                controller: controller,
                enabled: _ready,
                maxLines: 1,
                padding: const EdgeInsets.all(12),
                onChanged: (_) => setState(() => _status = null),
              ),
            ],
          ),
        );

    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_close());
      },
      child: PebbleWorkspacePage(
      area: PebbleArea.writing,
        navigationBar: CupertinoNavigationBar(
          leading: CupertinoButton(
            foregroundColor: CupertinoColors.label.resolveFrom(context),
            key: const ValueKey('cancel-email-template-edit'),
            padding: EdgeInsets.zero,
            onPressed: _ready ? _close : null,
            child: Text(_zh ? '取消' : 'Cancel'),
          ),
          middle: Text(_zh ? '编辑模板' : 'Edit template'),
          trailing: CupertinoButton(
            foregroundColor: CupertinoTheme.of(context).primaryColor,
            key: const ValueKey('update-email-template'),
            padding: EdgeInsets.zero,
            onPressed: _ready ? _save : null,
            child: Text(
              _zh ? '保存' : 'Save',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
        ),
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.all(20),
                children: [
                 const PebbleRouteIntro('编写可重复使用的主题和正文。','Write a reusable subject and message body.'),
                  if (_invalid)
                    Text(
                      _zh
                          ? '编辑权限已失效，请关闭后重新打开。'
                          : 'Editing access ended. Close and reopen this page.',
                    ),
                  if (_busy)
                    CupertinoActivityIndicator(
                      animating: ModalRoute.isCurrentOf(context) ?? true,
                    ),
                  if (_status != null)
                    Semantics(
                      liveRegion: true,
                      child: Text(switch (_status!) {
                        'name' => _zh ? '请输入模板名称。' : 'Enter a template name.',
                        _ => _zh ? '模板无法保存，输入已保留。请检查资料库权限和内容长度后重试。' : 'The template could not be saved. Your input is retained; check profile access and content length, then retry.',
                      }),
                    ),
                  field(
                    _zh ? '模板名称' : 'Template name',
                    'edit-template-name',
                    _name,
                  ),
                  field(
                    _zh ? '主题' : 'Subject',
                    'edit-template-subject',
                    _subject,
                  ),
                  ComposeBodyEditor(
                    controller: _body,
                    enabled: _ready,
                    fieldKey: 'edit-template-body',
                    label: _zh ? '正文' : 'Message body',
                  ),
                  Text(
                    _zh ? '模板在此资料库的账户间共用。主题、正文和文字格式会更新；收件人和附件不会保存。' : 'Templates are shared by accounts in this profile. Subject, body and formatting are updated; recipients and attachments are not saved.',
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
