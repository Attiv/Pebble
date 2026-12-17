import 'dart:convert';
import 'dart:typed_data';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:file_selector/file_selector.dart' show XTypeGroup;
import 'package:flutter/foundation.dart' show ValueListenable;

import 'pebble_secondary.dart';
import 'document_files.dart';
import 'pebble_form.dart';
import 'mail_actions.dart';

class ContactFilesPage extends StatefulWidget {
  const ContactFilesPage({
    super.key,
    required this.directory,
    required this.actions,
    required this.current,
    required this.isCurrent,
  });
  final String directory;
  final ProfileMailActions actions;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  @override
  State<ContactFilesPage> createState() => _ContactFilesPageState();
}

class _ContactFilesPageState extends State<ContactFilesPage> {
  String? _data;
  String? _filename;
  String? _status;
  var _busy = false;
  var _invalid = false;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current =>
      mounted &&
      !_invalid &&
      widget.current.value &&
      widget.isCurrent() &&
      widget.actions.authorized;
  bool get _ready => _current && !_busy;

  @override
  void initState() {
    super.initState();
    widget.current.addListener(_invalidate);
    widget.actions.addListener(_invalidate);
  }

  void _invalidate() {
    if (!mounted || _invalid || _current) return;
    setState(() {
      _invalid = true;
      _data = null;
      _filename = null;
      _status = null;
    });
  }

  @override
  void dispose() {
    widget.current.removeListener(_invalidate);
    widget.actions.removeListener(_invalidate);
    _data = null;
    super.dispose();
  }

  Future<void> _choose() async {
    if (!_ready) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final selected = await pickDocument(
        maximumBytes: 5 * 1024 * 1024,
        types: const [
          XTypeGroup(
            label: 'vCard',
            extensions: ['vcf'],
            mimeTypes: ['text/vcard', 'text/x-vcard'],
            uniformTypeIdentifiers: ['public.vcard'],
          ),
        ],
      );
      if (!_current || selected == null) return;
      final decoded = utf8.decode(selected.bytes);
      if (_current) {
        setState(() {
          _data = decoded;
          _filename = selected.name;
        });
      }
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh
              ? '无法读取文件，请选择最大 5 MiB 的 UTF-8 vCard 3.0 文件。'
              : 'Choose a readable UTF-8 vCard 3.0 file up to 5 MiB.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final data = _data;
    if (!_ready || data == null) return;
    setState(() => _busy = true);
    try {
      final allow = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(_zh ? '导入这些联系人？' : 'Import these contacts?'),
          content: Text(
            _zh ? '相同邮箱会合并，不覆盖现有姓名、备注或收藏状态；无效联系人会跳过并报告。' : 'Matching addresses merge without replacing existing names, notes or favorites. Invalid cards are skipped and reported.',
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
      if (allow != true || !_current) return;
      final result = await widget.actions.importContactsVcard(
        directory: widget.directory,
        data: data,
        isCurrent: () => _current,
      );
      if (!_current) return;
      setState(
        () => _status =
            '${_zh ? '导入完成：新建' : 'Imported: created'} ${result.created}, ${_zh ? '合并' : 'merged'} ${result.merged}, ${_zh ? '跳过' : 'skipped'} ${result.skipped}, ${_zh ? '无效' : 'invalid'} ${result.invalid}.\n${result.errors.join('\n')}',
      );
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh
              ? '导入失败，所选文件已保留，可重试。'
              : 'Import failed. The selected file is retained for retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _export() async {
    if (!_ready) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final allow = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(_zh ? '导出全部联系人及备注？' : 'Export all contacts and notes?'),
          content: Text(
            _zh ? '将生成未加密的 vCard 3.0 文件，由你选择保存位置。' : 'Creates an unencrypted vCard 3.0 file at a location you choose.',
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(_zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(_zh ? '选择保存位置' : 'Choose destination'),
            ),
          ],
        ),
      );
      if (allow != true || !_current) return;
      final data = await widget.actions.exportContactsVcard(
        directory: widget.directory,
        isCurrent: () => _current,
      );
      if (!_current) return;
      final saved = await saveDocument(
        name: 'Pebble-contacts.vcf',
        bytes: Uint8List.fromList(utf8.encode(data)),
        directory: widget.directory,
        actions: widget.actions,
        isCurrent: () => _current,
      );
      if (_current && saved) {
        setState(() => _status = _zh ? '联系人已导出。' : 'Contacts exported.');
      }
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh
              ? '无法导出联系人，请重试。'
              : 'Contacts could not be exported. Retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: PebbleWorkspacePage(
      area: PebbleArea.contacts,
      navigationBar: CupertinoNavigationBar(
        middle: Text(_zh ? '导入与导出联系人' : 'Import and export contacts'),
      ),
      child: PebbleFormBody(
        children: [
              const PebbleRouteIntro('在通讯录与本机文件之间导入或导出。', 'Move contact information between your address book and local files.', inset: false),
          if (_invalid)
            PebbleFormStatus(
              _zh
                  ? '资料库或编辑权限已变更，请返回。'
                  : 'The profile or editing access changed. Go back.',
              error: true,
            ),
          PebbleFormGroup(
            title: _zh ? '导入 vCard 3.0' : 'Import vCard 3.0',
            footnote: _zh
                ? '支持多个邮箱、主要邮箱、姓名与备注。不会删除已有联系人。'
                : 'Includes multiple addresses, primary address, name and notes. Existing contacts are retained.',
            children: [
              PebbleFormActionRow(
                actionKey: const ValueKey('choose-vcard'),
                label: _zh ? '选择 vCard 文件' : 'Choose vCard file',
                value: _filename,
                icon: CupertinoIcons.folder,
                onPressed: _ready ? _choose : null,
              ),
            ],
          ),
          const SizedBox(height: 12),
          PebbleFormButton(
            buttonKey: const ValueKey('import-vcard'),
            label: _zh ? '确认导入' : 'Import selected file',
            primary: true,
            onPressed: _ready && _data != null ? _import : null,
          ),
          const SizedBox(height: 20),
          PebbleFormGroup(
            title: _zh ? '导出' : 'Export',
            children: [
              PebbleFormActionRow(
                actionKey: const ValueKey('export-vcard'),
                label: _zh ? '导出全部联系人' : 'Export all contacts',
                icon: CupertinoIcons.arrow_up_doc,
                onPressed: _ready ? _export : null,
              ),
            ],
          ),
          if (_busy)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 20),
              child: Center(child: CupertinoActivityIndicator()),
            ),
          if (_status != null) PebbleFormStatus(_status!),
        ],
      ),
    ),
  );
}
