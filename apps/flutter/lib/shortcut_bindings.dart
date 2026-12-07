import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

const shortcutExportFormat = 'pebble.shortcut-preferences';
const shortcutImportMaximumBytes = 16 * 1024;

enum MailShortcut {
  palette('command-palette', 'Commands', '命令', 'Ctrl+K'),
  close('close-modal', 'Close reader', '关闭阅读器', 'Escape'),
  next('next-message', 'Next message', '下一封邮件', 'J'),
  previous('prev-message', 'Previous message', '上一封邮件', 'K'),
  open('open-message', 'Open selected message', '打开所选邮件', 'Enter'),
  star('toggle-star', 'Toggle star', '切换星标', 'S'),
  archive('archive-message', 'Archive or restore', '归档或恢复', 'E'),
  compose('compose-new', 'Compose', '写邮件', 'C'),
  reply('reply', 'Reply', '回复', 'R'),
  replyAll('reply-all', 'Reply all', '回复全部', 'A'),
  forward('forward', 'Forward', '转发', 'F'),
  focusSearch('focus-search', 'Focus mail search', '聚焦邮件搜索', '/'),
  inbox('toggle-view-inbox', 'Inbox', '收件箱', 'Ctrl+Shift+I'),
  board('toggle-view-kanban', 'Board', '看板', 'Ctrl+Shift+K'),
  search('open-search', 'Search mail', '搜索邮件', 'Ctrl+Shift+F'),
  settings('open-cloud-settings', 'Settings', '设置', 'Ctrl+Shift+B'),
  contacts('open-contacts', 'Contacts', '联系人', ''),
  drafts('open-drafts', 'Drafts', '草稿', ''),
  starred('show-starred', 'Starred mail', '星标邮件', ''),
  snoozed('show-snoozed', 'Snoozed mail', '稍后处理邮件', ''),
  notifications('toggle-notifications', 'Notifications', '通知', 'Ctrl+Shift+N'),
  translateSelection(
    'translate-selection',
    'Translate selection',
    '翻译所选内容',
    'T',
  ),
  bilingual(
    'toggle-bilingual',
    'Toggle bilingual view',
    '切换双语对照',
    'Ctrl+Shift+T',
  ),
  summarize('summarize-message', 'Summarize message', '摘要邮件', 'Ctrl+Shift+S');

  const MailShortcut(this.id, this.english, this.chinese, this.defaults);
  final String id;
  final String english;
  final String chinese;
  final String defaults;
  String label(bool chinese) => chinese ? this.chinese : english;
}

final _namedKeys = <String, LogicalKeyboardKey>{
  'Escape': LogicalKeyboardKey.escape,
  'Enter': LogicalKeyboardKey.enter,
  'Space': LogicalKeyboardKey.space,
  'ArrowUp': LogicalKeyboardKey.arrowUp,
  'ArrowDown': LogicalKeyboardKey.arrowDown,
  'ArrowLeft': LogicalKeyboardKey.arrowLeft,
  'ArrowRight': LogicalKeyboardKey.arrowRight,
  'Home': LogicalKeyboardKey.home,
  'End': LogicalKeyboardKey.end,
  'PageUp': LogicalKeyboardKey.pageUp,
  'PageDown': LogicalKeyboardKey.pageDown,
  for (var i = 1; i <= 12; i++)
    'F$i': LogicalKeyboardKey.findKeyByKeyId(
      LogicalKeyboardKey.f1.keyId + i - 1,
    )!,
};

String normalizeShortcut(String value) {
  if (value.isEmpty) return '';
  if (value.length > 64) throw const FormatException('Invalid shortcut');
  final parts = value.split('+');
  final modifiers = <String>{};
  for (final part in parts.take(parts.length - 1)) {
    if (!{'Ctrl', 'Shift', 'Alt'}.contains(part) || !modifiers.add(part)) {
      throw const FormatException('Invalid shortcut modifier');
    }
  }
  var key = parts.last;
  if (RegExp(r'^[a-zA-Z0-9]$').hasMatch(key)) key = key.toUpperCase();
  if (!_namedKeys.containsKey(key) &&
      !RegExp(r'^[A-Z0-9/.,;\[\]\\\-=`]$').hasMatch(key)) {
    throw const FormatException('Unsupported shortcut key');
  }
  // Escape remains available for leaving a reader and cancelling recording.
  if (key == 'Escape' && modifiers.isNotEmpty) {
    throw const FormatException('Escape is reserved');
  }
  return [
    for (final modifier in ['Ctrl', 'Shift', 'Alt'])
      if (modifiers.contains(modifier)) modifier,
    key,
  ].join('+');
}

LogicalKeyboardKey _logicalKey(String name) =>
    _namedKeys[name] ?? LogicalKeyboardKey(name.toLowerCase().codeUnitAt(0));

bool shortcutAccepts(
  String value,
  KeyEvent event, {
  bool includeRepeats = false,
}) {
  if (value.isEmpty) return false;
  final parts = normalizeShortcut(value).split('+');
  final key = _logicalKey(parts.last);
  final control = parts.contains('Ctrl');
  for (final trigger in [
    key,
    if (key == LogicalKeyboardKey.enter) LogicalKeyboardKey.numpadEnter,
  ]) {
    for (final meta in [false, if (control) true]) {
      if (SingleActivator(
        trigger,
        control: control && !meta,
        meta: meta,
        alt: parts.contains('Alt'),
        shift: parts.contains('Shift'),
        includeRepeats: includeRepeats,
      ).accepts(event, HardwareKeyboard.instance)) {
        return true;
      }
    }
  }
  return false;
}

String? shortcutFromEvent(KeyEvent event) {
  if (event is! KeyDownEvent) return null;
  final key = event.logicalKey;
  if ({
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
  }.contains(key)) {
    return null;
  }
  final name =
      _namedKeys.entries
          .where((entry) => entry.value == key)
          .firstOrNull
          ?.key ??
      key.keyLabel;
  final keyboard = HardwareKeyboard.instance;
  return normalizeShortcut(
    [
      if (keyboard.isControlPressed || keyboard.isMetaPressed) 'Ctrl',
      if (keyboard.isShiftPressed) 'Shift',
      if (keyboard.isAltPressed) 'Alt',
      name,
    ].join('+'),
  );
}

MailShortcut? shortcutConflict(Map<MailShortcut, String> overrides) {
  final seen = <String>{};
  for (final action in MailShortcut.values) {
    final binding = normalizeShortcut(overrides[action] ?? action.defaults);
    if (binding == 'Escape' && action != MailShortcut.close) return action;
    if (binding.isNotEmpty && !seen.add(binding)) return action;
  }
  return null;
}

({Map<MailShortcut, String> bindings, List<String> unsupported})
parseShortcutExport(List<int> bytes) {
  if (bytes.length > shortcutImportMaximumBytes) {
    throw const FormatException('Shortcut export too large');
  }
  final value = jsonDecode(utf8.decode(bytes));
  if (value is! Map<String, dynamic> ||
      value.length != 3 ||
      value['format'] != shortcutExportFormat ||
      value['version'] is! int ||
      value['version'] != 1 ||
      value['bindings'] is! Map<String, dynamic>) {
    throw const FormatException('Unsupported shortcut export');
  }
  final raw = value['bindings'] as Map<String, dynamic>;
  if (raw.length > 64) throw const FormatException('Too many shortcuts');
  final bindings = <MailShortcut, String>{};
  final unsupported = <String>[];
  for (final entry in raw.entries) {
    if (entry.key.length > 64 ||
        !RegExp(r'^[a-z][a-z0-9-]*$').hasMatch(entry.key) ||
        entry.value is! String ||
        (entry.value as String).length > 64 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(entry.value as String)) {
      throw const FormatException('Invalid shortcut entry');
    }
    final action = MailShortcut.values
        .where((action) => action.id == entry.key)
        .firstOrNull;
    if (action == null) {
      unsupported.add(entry.key);
    } else {
      bindings[action] = normalizeShortcut(entry.value as String);
    }
  }
  if (shortcutConflict(bindings) != null) {
    throw const FormatException('Conflicting shortcuts');
  }
  return (
    bindings: Map.unmodifiable(bindings),
    unsupported: List.unmodifiable(unsupported),
  );
}

class ShortcutPreferences extends ChangeNotifier {
  ShortcutPreferences({
    required this.namespace,
    SharedPreferencesAsync? storage,
  }) : _storage = storage ?? SharedPreferencesAsync() {
    reload();
  }
  final Future<String> Function() namespace;
  final SharedPreferencesAsync _storage;
  Map<MailShortcut, String> _overrides = {};
  String? _namespace;
  var _generation = 0;
  var _disposed = false;
  var busy = false;
  var failed = false;
  var hasSaved = false;
  int get revision => _generation;

  String binding(MailShortcut action) => _overrides[action] ?? action.defaults;
  String _key(String namespace) => 'pebble-shortcuts:$namespace';

  Future<void> reload() async {
    if (_disposed || busy) return;
    final generation = ++_generation;
    busy = true;
    failed = false;
    _overrides = {};
    _namespace = null;
    hasSaved = false;
    notifyListeners();
    try {
      final scope = await namespace();
      final stored = await _storage.getString(_key(scope));
      if (_disposed || generation != _generation) return;
      if (scope.isEmpty || await namespace() != scope) {
        throw StateError('Profile changed');
      }
      _namespace = scope;
      hasSaved = stored != null;
      final parsed = stored == null
          ? null
          : parseShortcutExport(utf8.encode(stored));
      if (parsed != null && parsed.unsupported.isNotEmpty) {
        throw const FormatException('Unsupported saved shortcuts');
      }
      if (_disposed || generation != _generation) return;
      _overrides = parsed?.bindings ?? {};
    } catch (_) {
      if (!_disposed && generation == _generation) failed = true;
    } finally {
      if (!_disposed && generation == _generation) {
        busy = false;
        notifyListeners();
      }
    }
  }

  Future<void> _save(
    Map<MailShortcut, String> values, {
    bool importing = false,
  }) async {
    if (_disposed || busy || _namespace == null || (importing && hasSaved)) {
      throw StateError('Shortcut settings unavailable');
    }
    if (shortcutConflict(values) != null) {
      throw const FormatException('Conflicting shortcuts');
    }
    final scope = _namespace!;
    final generation = _generation;
    var changedScope = false;
    busy = true;
    failed = false;
    notifyListeners();
    try {
      Future<void> requireCurrent() async {
        if (_disposed || generation != _generation) {
          throw StateError('Settings closed');
        }
        if (await namespace() != scope) {
          changedScope = true;
          throw StateError('Profile changed');
        }
        if (_disposed || generation != _generation) {
          throw StateError('Settings closed');
        }
      }

      await requireCurrent();
      if (importing && await _storage.getString(_key(scope)) != null) {
        throw StateError('Saved shortcuts already exist');
      }
      await requireCurrent();
      final document = jsonEncode({
        'format': shortcutExportFormat,
        'version': 1,
        'bindings': {
          for (final entry in values.entries)
            entry.key.id: normalizeShortcut(entry.value),
        },
      });
      if (utf8.encode(document).length > shortcutImportMaximumBytes) {
        throw const FormatException('Too many shortcuts');
      }
      await _storage.setString(_key(scope), document);
      await requireCurrent();
      _overrides = Map.unmodifiable(values);
      hasSaved = true;
    } catch (_) {
      if (changedScope) {
        _overrides = {};
        _namespace = null;
        hasSaved = false;
      }
      if (!_disposed && generation == _generation) failed = true;
      rethrow;
    } finally {
      if (!_disposed && generation == _generation) {
        busy = false;
        notifyListeners();
      }
    }
  }

  Future<void> set(MailShortcut action, String binding) =>
      _save({..._overrides, action: normalizeShortcut(binding)});
  Future<void> reset() => _save({});
  Future<void> importBindings(Map<MailShortcut, String> bindings) =>
      _save(bindings, importing: true);

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    super.dispose();
  }
}

class ShortcutScope extends InheritedNotifier<ShortcutPreferences> {
  const ShortcutScope({
    super.key,
    required ShortcutPreferences? preferences,
    required super.child,
  }) : super(notifier: preferences);
  static ShortcutPreferences? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ShortcutScope>()?.notifier;
  static ShortcutPreferences? read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ShortcutScope>()?.notifier;
}

String mailShortcutLabel(BuildContext context, MailShortcut action) =>
    ShortcutScope.of(context)?.binding(action) ?? action.defaults;

bool mailShortcutAccepts(
  BuildContext context,
  MailShortcut action,
  KeyEvent event, {
  bool includeRepeats = false,
}) => shortcutAccepts(
  ShortcutScope.read(context)?.binding(action) ?? action.defaults,
  event,
  includeRepeats: includeRepeats,
);
