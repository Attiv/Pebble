import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'mail_actions.dart';
import 'rust_api.dart';

class _EmailDraft {
  _EmailDraft({
    this.id,
    String address = '',
    this.label = ContactAddressLabel.other,
  }) : address = TextEditingController(text: address);
  final String? id;
  final TextEditingController address;
  ContactAddressLabel label;
}

class ContactEditor extends StatefulWidget {
  const ContactEditor({
    super.key,
    required this.directory,
    required this.actions,
    required this.current,
    required this.isCurrent,
    this.initial,
  });
  final String directory;
  final ProfileMailActions actions;
  final ValueListenable<bool> current;
  final bool Function() isCurrent;
  final ContactSnapshot? initial;

  @override
  State<ContactEditor> createState() => _ContactEditorState();
}

class _ContactEditorState extends State<ContactEditor> {
  late final _name = TextEditingController(
    text: widget.initial?.displayName ?? '',
  );
  late final _notes = TextEditingController(text: widget.initial?.notes ?? '');
  late final List<_EmailDraft> _emails =
      widget.initial?.emails
          .map(
            (email) => _EmailDraft(
              id: email.id,
              address: email.address,
              label: email.label,
            ),
          )
          .toList() ??
      [_EmailDraft()];
  late var _favorite = widget.initial?.isFavorite ?? false;
  late int _primary =
      widget.initial?.emails.indexWhere((email) => email.isPrimary) ?? 0;
  late List<Object> _initialState;
  var _busy = false;
  var _invalid = false;
  var _confirming = false;
  var _allowPop = false;
  String? _error;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current =>
      mounted &&
      !_invalid &&
      !_allowPop &&
      widget.current.value &&
      widget.isCurrent() &&
      widget.actions.authorized;
  bool get _ready => _current && !_busy && !_confirming;
  List<Object> get _state => [
    _name.text,
    _notes.text,
    _favorite,
    _primary,
    ..._emails.expand(
      (email) => <Object>[email.id ?? '', email.address.text, email.label],
    ),
  ];
  bool get _dirty => !listEquals(_state, _initialState);

  @override
  void initState() {
    super.initState();
    if (_primary < 0) _primary = 0;
    _initialState = _state;
    widget.current.addListener(_invalidate);
    widget.actions.addListener(_invalidate);
  }

  void _invalidate() {
    if (_invalid || _current) return;
    setState(() {
      _invalid = true;
      _name.clear();
      _notes.clear();
      for (final email in _emails) {
        email.address.clear();
      }
      _error = null;
    });
  }

  @override
  void dispose() {
    widget.current.removeListener(_invalidate);
    widget.actions.removeListener(_invalidate);
    _name.dispose();
    _notes.dispose();
    for (final email in _emails) {
      email.address.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    if (!_ready) return;
    if (_emails.isEmpty ||
        _emails.any((email) => email.address.text.trim().isEmpty) ||
        _primary >= _emails.length) {
      setState(() => _error = 'validation');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.actions.saveContact(
        directory: widget.directory,
        request: ContactSaveRequest(
          expected: widget.initial,
          displayName: _name.text,
          notes: _notes.text,
          isFavorite: _favorite,
          emails: List.generate(
            _emails.length,
            (index) => ContactAddress(
              id: _emails[index].id,
              address: _emails[index].address.text,
              label: _emails[index].label,
              isPrimary: index == _primary,
            ),
          ),
        ),
        isCurrent: () => _current,
      );
      if (_current) _finish(true);
    } catch (_) {
      if (_current) setState(() => _error = 'save');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    if (!_ready || widget.initial == null) return;
    setState(() => _confirming = true);
    final choice = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: Text(_zh ? '删除此联系人？' : 'Delete this contact?'),
        content: Text(
          _zh ? '仅删除本地联系人，邮件会保留。也可同时隐藏这些地址的近期联系人建议。' : 'Deletes only the local contact and keeps mail. You can also hide recent suggestions for these addresses.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context),
            child: Text(_zh ? '取消' : 'Cancel'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, false),
            child: Text(_zh ? '删除联系人' : 'Delete contact'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: Text(_zh ? '删除并隐藏建议' : 'Delete and hide suggestions'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    setState(() => _confirming = false);
    if (choice == null || !_ready) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.actions.deleteContact(
        directory: widget.directory,
        expected: widget.initial!,
        suppressAddresses: choice,
        isCurrent: () => _current,
      );
      if (_current) _finish(true);
    } catch (_) {
      if (_current) setState(() => _error = 'delete');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _finish(bool changed) {
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.pop(context, changed);
    });
  }

  Future<void> _close() async {
    if (_busy || _confirming || _allowPop) return;
    if (_dirty && !_invalid) {
      setState(() => _confirming = true);
      final discard = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(
            _zh ? '放弃未保存的联系人更改？' : 'Discard unsaved contact changes?',
          ),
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
    _finish(false);
  }

  String _label(ContactAddressLabel label) => switch (label) {
    ContactAddressLabel.work => _zh ? '工作' : 'Work',
    ContactAddressLabel.personal => _zh ? '个人' : 'Personal',
    ContactAddressLabel.other => _zh ? '其他' : 'Other',
  };

  Future<void> _chooseLabel(_EmailDraft email) async {
    if (!_ready) return;
    setState(() => _confirming = true);
    final chosen = await showCupertinoModalPopup<ContactAddressLabel>(
      context: context,
      builder: (context) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600),
          child: CupertinoActionSheet(
            title: Text(_zh ? '邮箱类型' : 'Email type'),
            actions: [
              for (final label in ContactAddressLabel.values)
                CupertinoActionSheetAction(
                  onPressed: () => Navigator.pop(context, label),
                  child: Text(_label(label)),
                ),
            ],
            cancelButton: CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context),
              child: Text(_zh ? '取消' : 'Cancel'),
            ),
          ),
        ),
      ),
    );
    if (!mounted) return;
    setState(() => _confirming = false);
    if (chosen != null && _ready && _emails.contains(email)) {
      setState(() => email.label = chosen);
    }
  }

  void _removeEmail(int index) {
    if (!_ready || _emails.length <= 1) return;
    final removed = _emails.removeAt(index);
    if (_primary == index) {
      _primary = 0;
    } else if (_primary > index) {
      _primary--;
    }
    setState(() => _error = null);
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => removed.address.dispose(),
    );
  }

  @override
  Widget build(BuildContext context) {
    Widget field(
      String label,
      TextEditingController controller,
      String key, {
      bool multiline = false,
    }) => Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label),
          const SizedBox(height: 8),
          Semantics(
            label: label,
            child: CupertinoTextField(
              key: ValueKey(key),
              controller: controller,
              enabled: _ready,
              padding: const EdgeInsets.all(12),
              minLines: multiline ? 3 : 1,
              maxLines: multiline ? null : 1,
              keyboardType: multiline
                  ? TextInputType.multiline
                  : TextInputType.text,
              onChanged: (_) => setState(() => _error = null),
            ),
          ),
        ],
      ),
    );
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_close());
      },
      child: CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          automaticallyImplyLeading: false,
          leading: CupertinoButton(
            foregroundColor: CupertinoColors.label.resolveFrom(context),
            padding: EdgeInsets.zero,
            onPressed: _busy || _confirming ? null : _close,
            child: Text(_zh ? '关闭' : 'Close'),
          ),
          middle: Text(
            widget.initial == null
                ? (_zh ? '新建联系人' : 'New contact')
                : (_zh ? '编辑联系人' : 'Edit contact'),
          ),
          trailing: CupertinoButton(
            foregroundColor: CupertinoTheme.of(context).primaryColor,
            key: const ValueKey('save-contact'),
            padding: EdgeInsets.zero,
            onPressed: _ready ? _save : null,
            child: Text(
              _zh ? '保存' : 'Save',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
        ),
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_invalid)
                      Text(
                        _zh ? '资料库或编辑权限已变更，请关闭后重新打开。' : 'The profile or editing access changed. Close and reopen this editor.',
                      ),
                    field(
                      _zh ? '姓名（最多 512 字符）' : 'Name (up to 512 characters)',
                      _name,
                      'contact-name',
                    ),
                    Text(
                      _zh ? '邮箱地址：至少一个，选择一个主要邮箱。' : 'Email addresses: keep at least one and choose one primary address.',
                    ),
                    for (var index = 0; index < _emails.length; index++)
                      Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Semantics(
                              label:
                                  '${_zh ? '邮箱地址' : 'Email address'} ${index + 1}',
                              child: CupertinoTextField(
                                key: ValueKey('contact-email-$index'),
                                controller: _emails[index].address,
                                enabled: _ready,
                                keyboardType: TextInputType.emailAddress,
                                autocorrect: false,
                                enableSuggestions: false,
                                padding: const EdgeInsets.all(12),
                                onChanged: (_) => setState(() => _error = null),
                              ),
                            ),
                            Wrap(
                              alignment: WrapAlignment.spaceBetween,
                              children: [
                                CupertinoButton(
                                  key: ValueKey('contact-primary-$index'),
                                  onPressed: _ready
                                      ? () => setState(() => _primary = index)
                                      : null,
                                  child: Text(
                                    index == _primary
                                        ? (_zh ? '主要邮箱' : 'Primary email')
                                        : (_zh ? '设为主要' : 'Make primary'),
                                  ),
                                ),
                                CupertinoButton(
                                  onPressed: _ready
                                      ? () => _chooseLabel(_emails[index])
                                      : null,
                                  child: Text(_label(_emails[index].label)),
                                ),
                                CupertinoButton(
                                  onPressed: _ready && _emails.length > 1
                                      ? () => _removeEmail(index)
                                      : null,
                                  child: Text(_zh ? '移除' : 'Remove'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    CupertinoButton(
                      key: const ValueKey('add-contact-email'),
                      onPressed: _ready && _emails.length < 100
                          ? () => setState(() => _emails.add(_EmailDraft()))
                          : null,
                      child: Text(_zh ? '添加邮箱地址' : 'Add email address'),
                    ),
                    const SizedBox(height: 20),
                    field(
                      _zh ? '备注（最多 2000 字符）' : 'Notes (up to 2000 characters)',
                      _notes,
                      'contact-notes',
                      multiline: true,
                    ),
                    Row(
                      children: [
                        Expanded(child: Text(_zh ? '收藏' : 'Favorite')),
                        CupertinoSwitch(
                          key: const ValueKey('contact-is-favorite'),
                          value: _favorite,
                          onChanged: _ready
                              ? (value) => setState(() => _favorite = value)
                              : null,
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),
                    if (_busy)
                      const Center(child: CupertinoActivityIndicator()),
                    if (_error != null)
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          _error == 'delete'
                              ? (_zh
                                    ? '无法删除，联系人可能已变更。请关闭并刷新重试。'
                                    : 'Could not delete. The contact may have changed; close and refresh.')
                              : (_zh
                                    ? '无法保存。请检查邮箱格式、重复地址和长度；联系人已变更时请关闭并刷新。输入已保留。'
                                    : 'Could not save. Check address format, duplicates and lengths. Close and refresh if the contact changed. Input is retained.'),
                        ),
                      ),
                    if (widget.initial != null)
                      CupertinoButton(
                        key: const ValueKey('delete-contact'),
                        onPressed: _ready ? _delete : null,
                        child: Text(
                          _zh ? '删除联系人' : 'Delete contact',
                          style: TextStyle(
                            color: CupertinoColors.destructiveRed.resolveFrom(
                              context,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
