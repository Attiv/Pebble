import 'dart:async';
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';

import 'mail_actions.dart';
import 'rust_api.dart';

class _Condition {
  _Condition({this.field = 'from', this.op = 'contains', String value = ''})
    : value = TextEditingController(text: value);
  String field;
  String op;
  final TextEditingController value;
}

class _Action {
  _Action({this.type = 'MarkRead', String value = ''})
    : value = TextEditingController(text: value);
  String type;
  final TextEditingController value;
}

class RuleEditorPage extends StatefulWidget {
  const RuleEditorPage({
    super.key,
    required this.directory,
    required this.actions,
    required this.isCurrent,
    this.initial,
  });
  final String directory;
  final ProfileMailActions actions;
  final bool Function() isCurrent;
  final MailRule? initial;
  @override
  State<RuleEditorPage> createState() => _RuleEditorPageState();
}

class _RuleEditorPageState extends State<RuleEditorPage> {
  late final _name = TextEditingController(text: widget.initial?.name ?? '');
  late final _priority = TextEditingController(
    text: '${widget.initial?.priority ?? 0}',
  );
  final _conditions = <_Condition>[];
  final _actions = <_Action>[];
  final _folderNames = <String, String>{};
  var _operator = 'and';
  late var _enabled = widget.initial?.isEnabled ?? true;
  var _busy = false;
  var _invalid = false;
  var _parseError = false;
  var _allowPop = false;
  String? _error;
  late String _initialState;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current =>
      mounted &&
      !_invalid &&
      !_allowPop &&
      widget.isCurrent() &&
      widget.actions.authorized;
  bool get _ready => _current && !_busy && !_parseError;
  String get _conditionJson => jsonEncode({
    'operator': _operator,
    'conditions': [
      for (final c in _conditions)
        {'field': c.field, 'op': c.op, 'value': c.value.text},
    ],
  });
  String get _actionJson => jsonEncode([
    for (final a in _actions)
      {
        'type': a.type,
        if (const {
          'AddLabel',
          'MoveToFolder',
          'SetKanbanColumn',
        }.contains(a.type))
          'value': a.value.text,
      },
  ]);
  String get _state => jsonEncode([
    _name.text,
    _priority.text,
    _enabled,
    _parseError,
    _conditionJson,
    _actionJson,
  ]);
  bool get _dirty => _state != _initialState;

  static const _fields = [
    'from',
    'to',
    'subject',
    'body',
    'has_attachment',
    'domain',
  ];
  static const _ops = [
    'contains',
    'not_contains',
    'equals',
    'starts_with',
    'ends_with',
  ];
  static const _types = [
    'AddLabel',
    'MoveToFolder',
    'MarkRead',
    'Archive',
    'SetKanbanColumn',
  ];

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    if (initial == null) {
      _conditions.add(_Condition());
      _actions.add(_Action());
    } else {
      try {
        final decoded = jsonDecode(initial.conditions);
        final set = decoded is List
            ? <String, dynamic>{'operator': 'and', 'conditions': decoded}
            : decoded as Map<String, dynamic>;
        _operator = set['operator'] as String;
        if (!const ['and', 'or'].contains(_operator)) {
          throw const FormatException();
        }
        for (final raw in set['conditions'] as List) {
          final value = raw as Map;
          if (!_fields.contains(value['field']) ||
              !_ops.contains(value['op'])) {
            throw const FormatException();
          }
          _conditions.add(
            _Condition(
              field: value['field'] as String,
              op: value['op'] as String,
              value: value['value'] as String,
            ),
          );
        }
        for (final raw in jsonDecode(initial.actions) as List) {
          final value = raw is String
              ? <String, dynamic>{'type': raw}
              : raw is Map && raw['type'] is String
              ? raw
              : raw is Map && raw.length == 1
              ? <String, dynamic>{
                  'type': raw.keys.first,
                  'value': raw.values.first,
                }
              : throw const FormatException();
          if (!_types.contains(value['type'])) throw const FormatException();
          _actions.add(
            _Action(
              type: value['type'] as String,
              value: value['value'] as String? ?? '',
            ),
          );
        }
        if (_conditions.isEmpty ||
            _conditions.length > 100 ||
            _actions.isEmpty ||
            _actions.length > 100) {
          throw const FormatException();
        }
      } catch (_) {
        _parseError = true;
      }
    }
    _initialState = _state;
    widget.actions.addListener(_invalidate);
  }

  void _invalidate() {
    if (!mounted || _invalid || _current) return;
    setState(() {
      _invalid = true;
      _name.clear();
      _priority.clear();
      _error = null;
      for (final c in _conditions) {
        c.value.clear();
      }
      for (final a in _actions) {
        a.value.clear();
      }
      _folderNames.clear();
    });
  }

  @override
  void dispose() {
    widget.actions.removeListener(_invalidate);
    _name.dispose();
    _priority.dispose();
    for (final c in _conditions) {
      c.value.dispose();
    }
    for (final a in _actions) {
      a.value.dispose();
    }
    super.dispose();
  }

  String _fieldName(String field) => switch (field) {
    'from' => _zh ? '发件人' : 'From',
    'to' => _zh ? '收件人' : 'To',
    'subject' => _zh ? '主题' : 'Subject',
    'body' => _zh ? '正文' : 'Body',
    'has_attachment' => _zh ? '包含附件' : 'Has attachment',
    _ => _zh ? '发件人域名' : 'Sender domain',
  };
  String _opName(String op) => switch (op) {
    'contains' => _zh ? '包含' : 'Contains',
    'not_contains' => _zh ? '不包含' : 'Does not contain',
    'equals' => _zh ? '等于' : 'Equals',
    'starts_with' => _zh ? '开头为' : 'Starts with',
    _ => _zh ? '结尾为' : 'Ends with',
  };
  String _actionName(String type) => switch (type) {
    'AddLabel' => _zh ? '添加标签' : 'Add label',
    'MoveToFolder' => _zh ? '移动到文件夹' : 'Move to folder',
    'MarkRead' => _zh ? '标为已读' : 'Mark read',
    'Archive' => _zh ? '归档' : 'Archive',
    _ => _zh ? '加入看板' : 'Place on board',
  };

  Future<String?> _choose(
    String title,
    List<String> values,
    String Function(String) label,
  ) async {
    if (!_ready) return null;
    setState(() => _busy = true);
    try {
      return await showCupertinoModalPopup<String>(
        context: context,
        builder: (sheet) => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: CupertinoActionSheet(
              title: Text(title),
              actions: [
                for (final value in values)
                  CupertinoActionSheetAction(
                    onPressed: () => Navigator.pop(sheet, value),
                    child: Text(label(value)),
                  ),
              ],
              cancelButton: CupertinoActionSheetAction(
                onPressed: () => Navigator.pop(sheet),
                child: Text(_zh ? '取消' : 'Cancel'),
              ),
            ),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _chooseFolder(_Action action) async {
    if (!_ready) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final accounts = await listAccountsFromProfile(
        profileDir: widget.directory,
      );
      final choices = <({String id, String title})>[];
      for (final account in accounts) {
        if (!mounted || !_current) return;
        final folders = await listFoldersFromProfile(
          profileDir: widget.directory,
          accountId: account.id,
        );
        for (final folder in folders) {
          choices.add((
            id: folder.id,
            title: '${account.email} · ${folder.name}',
          ));
        }
      }
      if (!mounted || !_current) return;
      final chosen = await showCupertinoModalPopup<String>(
        context: context,
        builder: (sheet) => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: CupertinoActionSheet(
              title: Text(_zh ? '目标文件夹' : 'Destination folder'),
              actions: [
                for (final choice in choices)
                  CupertinoActionSheetAction(
                    onPressed: () => Navigator.pop(sheet, choice.id),
                    child: Text(choice.title),
                  ),
              ],
              cancelButton: CupertinoActionSheetAction(
                onPressed: () => Navigator.pop(sheet),
                child: Text(_zh ? '取消' : 'Cancel'),
              ),
            ),
          ),
        ),
      );
      if (_current && chosen != null && _actions.contains(action)) {
        setState(() {
          action.value.text = chosen;
          _folderNames.addAll({
            for (final choice in choices) choice.id: choice.title,
          });
        });
      }
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh
              ? '无法读取文件夹，请重试。'
              : 'Folders could not be loaded. Retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    if (!_ready) return;
    final priority = int.tryParse(_priority.text.trim());
    if (_name.text.trim().isEmpty ||
        priority == null ||
        priority < -2147483648 ||
        priority > 2147483647) {
      setState(
        () => _error = _zh
            ? '请输入规则名称和有效的整数优先级。'
            : 'Enter a rule name and a valid integer priority.',
      );
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.actions.saveMailRule(
        directory: widget.directory,
        expected: widget.initial,
        name: _name.text,
        priority: priority,
        conditions: _conditionJson,
        actions: _actionJson,
        isEnabled: _enabled,
        isCurrent: () => _current,
      );
      if (_current) _finish();
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh ? '无法保存规则。请检查条件、动作和目标文件夹；已变更的规则需关闭后重新打开。输入已保留。' : 'The rule could not be saved. Check conditions, actions and folders; reopen a changed rule. Your input is retained.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _finish() {
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.pop(context);
    });
  }

  Future<void> _close() async {
    if (_busy || _allowPop) return;
    if (_dirty && !_invalid) {
      setState(() => _busy = true);
      final discard = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(_zh ? '放弃未保存的规则更改？' : 'Discard unsaved rule changes?'),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(_zh ? '继续编辑' : 'Keep editing'),
            ),
            CupertinoDialogAction(
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(_zh ? '放弃' : 'Discard'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      setState(() => _busy = false);
      if (discard != true) return;
    }
    _finish();
  }

  @override
  Widget build(BuildContext context) => PopScope(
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
          onPressed: _busy ? null : _close,
          child: Text(_zh ? '关闭' : 'Close'),
        ),
        middle: Text(_zh ? '邮件规则' : 'Mail rule'),
        trailing: CupertinoButton(
          foregroundColor: CupertinoTheme.of(context).primaryColor,
          key: const ValueKey('save-mail-rule'),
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
                if (_invalid)
                  Text(
                    _zh ? '编辑权限或资料库已变更，请关闭此编辑器。' : 'Editing access or the profile changed. Close this editor.',
                  ),
                if (_parseError)
                  Text(
                    _zh ? '原规则的条件或动作格式不受支持，已保留原记录。可关闭后在原客户端修复，或删除此规则后重新创建。' : 'This rule has unsupported conditions or actions. Its original record is retained. Repair it in the existing client, or delete and recreate it.',
                  ),
                Text(_zh ? '规则名称' : 'Rule name'),
                const SizedBox(height: 8),
                CupertinoTextField(
                  key: const ValueKey('mail-rule-name'),
                  controller: _name,
                  enabled: _ready,
                  maxLength: 512,
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 16),
                Text(
                  _zh ? '优先级（较小数字先执行）' : 'Priority (lower numbers run first)',
                ),
                const SizedBox(height: 8),
                CupertinoTextField(
                  controller: _priority,
                  enabled: _ready,
                  keyboardType: const TextInputType.numberWithOptions(
                    signed: true,
                  ),
                  onChanged: (_) => setState(() {}),
                ),
                Row(
                  children: [
                    Expanded(child: Text(_zh ? '启用规则' : 'Enable rule')),
                    CupertinoSwitch(
                      value: _enabled,
                      onChanged: _ready
                          ? (value) => setState(() => _enabled = value)
                          : null,
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                Text(
                  _zh ? '匹配条件' : 'Conditions',
                  style: CupertinoTheme.of(context).textTheme.navTitleTextStyle,
                ),
                CupertinoButton(
                  onPressed: _ready
                      ? () async {
                          final chosen = await _choose(
                            _zh ? '条件关系' : 'Match conditions',
                            ['and', 'or'],
                            (value) => value == 'and'
                                ? (_zh ? '满足全部条件' : 'Match all')
                                : (_zh ? '满足任一条件' : 'Match any'),
                          );
                          if (chosen != null && _current) {
                            setState(() => _operator = chosen);
                          }
                        }
                      : null,
                  child: Text(
                    _operator == 'and'
                        ? (_zh ? '满足全部条件' : 'Match all conditions')
                        : (_zh ? '满足任一条件' : 'Match any condition'),
                  ),
                ),
                for (final condition in _conditions)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Wrap(
                          children: [
                            CupertinoButton(
                              onPressed: _ready
                                  ? () async {
                                      final chosen = await _choose(
                                        _zh ? '条件字段' : 'Condition field',
                                        _fields,
                                        _fieldName,
                                      );
                                      if (chosen != null && _current) {
                                        setState(() {
                                          condition.field = chosen;
                                          if (chosen == 'has_attachment') {
                                            condition.value.text = 'true';
                                          }
                                        });
                                      }
                                    }
                                  : null,
                              child: Text(_fieldName(condition.field)),
                            ),
                            CupertinoButton(
                              onPressed: _ready
                                  ? () async {
                                      final chosen = await _choose(
                                        _zh ? '匹配方式' : 'Match',
                                        _ops,
                                        _opName,
                                      );
                                      if (chosen != null && _current) {
                                        setState(() => condition.op = chosen);
                                      }
                                    }
                                  : null,
                              child: Text(_opName(condition.op)),
                            ),
                          ],
                        ),
                        CupertinoTextField(
                          controller: condition.value,
                          enabled: _ready,
                          placeholder: condition.field == 'has_attachment'
                              ? 'true / false'
                              : (_zh ? '匹配内容' : 'Match value'),
                          onChanged: (_) => setState(() {}),
                        ),
                        if (_conditions.length > 1)
                          CupertinoButton(
                            onPressed: _ready
                                ? () {
                                    setState(
                                      () => _conditions.remove(condition),
                                    );
                                    WidgetsBinding.instance
                                        .addPostFrameCallback(
                                          (_) => condition.value.dispose(),
                                        );
                                  }
                                : null,
                            child: Text(_zh ? '移除此条件' : 'Remove condition'),
                          ),
                      ],
                    ),
                  ),
                CupertinoButton(
                  onPressed: _ready && _conditions.length < 100
                      ? () => setState(() => _conditions.add(_Condition()))
                      : null,
                  child: Text(_zh ? '添加条件' : 'Add condition'),
                ),
                const SizedBox(height: 20),
                Text(
                  _zh ? '执行动作' : 'Actions',
                  style: CupertinoTheme.of(context).textTheme.navTitleTextStyle,
                ),
                for (final action in _actions)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        CupertinoButton(
                          onPressed: _ready
                              ? () async {
                                  final chosen = await _choose(
                                    _zh ? '执行动作' : 'Action',
                                    _types,
                                    _actionName,
                                  );
                                  if (chosen != null && _current) {
                                    setState(() {
                                      action.type = chosen;
                                      action.value.text =
                                          chosen == 'SetKanbanColumn'
                                          ? 'todo'
                                          : '';
                                    });
                                  }
                                }
                              : null,
                          child: Text(_actionName(action.type)),
                        ),
                        if (action.type == 'AddLabel')
                          CupertinoTextField(
                            controller: action.value,
                            enabled: _ready,
                            placeholder: _zh ? '标签名称' : 'Label name',
                            maxLength: 128,
                            onChanged: (_) => setState(() {}),
                          ),
                        if (action.type == 'MoveToFolder')
                          CupertinoButton(
                            onPressed: _ready
                                ? () => _chooseFolder(action)
                                : null,
                            child: Text(
                              _folderNames[action.value.text] ??
                                  (_zh
                                      ? '选择目标文件夹'
                                      : 'Choose destination folder'),
                            ),
                          ),
                        if (action.type == 'SetKanbanColumn')
                          CupertinoButton(
                            onPressed: _ready
                                ? () async {
                                    final chosen = await _choose(
                                      _zh ? '看板列' : 'Board column',
                                      ['todo', 'waiting', 'done'],
                                      (value) => switch (value) {
                                        'todo' => _zh ? '待办' : 'To do',
                                        'waiting' => _zh ? '等待' : 'waiting',
                                        _ => _zh ? '完成' : 'done',
                                      },
                                    );
                                    if (chosen != null && _current) {
                                      setState(
                                        () => action.value.text = chosen,
                                      );
                                    }
                                  }
                                : null,
                            child: Text(switch (action.value.text) {
                              'todo' => _zh ? '待办' : 'To do',
                              'waiting' => _zh ? '等待' : 'waiting',
                              _ => _zh ? '完成' : 'done',
                            }),
                          ),
                        if (_actions.length > 1)
                          CupertinoButton(
                            onPressed: _ready
                                ? () {
                                    setState(() => _actions.remove(action));
                                    WidgetsBinding.instance
                                        .addPostFrameCallback(
                                          (_) => action.value.dispose(),
                                        );
                                  }
                                : null,
                            child: Text(_zh ? '移除此动作' : 'Remove action'),
                          ),
                      ],
                    ),
                  ),
                CupertinoButton(
                  onPressed: _ready && _actions.length < 100
                      ? () => setState(() => _actions.add(_Action()))
                      : null,
                  child: Text(_zh ? '添加动作' : 'Add action'),
                ),
                if (_busy) const Center(child: CupertinoActivityIndicator()),
                if (_error != null)
                  Semantics(liveRegion: true, child: Text(_error!)),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
