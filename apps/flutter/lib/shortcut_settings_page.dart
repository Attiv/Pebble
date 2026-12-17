import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;

import 'pebble_secondary.dart';
import 'deep_settings_layout.dart';
import 'document_files.dart';
import 'pebble_form.dart';
import 'shortcut_bindings.dart';

class ShortcutSettingsPage extends StatefulWidget {
  const ShortcutSettingsPage({super.key, required this.preferences});
  final ShortcutPreferences preferences;
  @override
  State<ShortcutSettingsPage> createState() => _ShortcutSettingsPageState();
}

class _ShortcutSettingsPageState extends State<ShortcutSettingsPage> {
  var _working = false;
  String? _notice;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';

  Future<void> _save(Future<void> Function() action) async {
    if (_working || widget.preferences.busy) return;
    setState(() {
      _working = true;
      _notice = null;
    });
    try {
      await action();
      if (mounted) {
        setState(() => _notice = _zh ? '快捷键已保存。' : 'Shortcuts saved.');
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _notice = _zh ? '快捷键未保存。请检查冲突或重新加载后重试。' : 'Shortcuts were not saved. Check conflicts or reload and retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  String _filter='';
  Future<void> _record(MailShortcut action) async {
    final revision = widget.preferences.revision;
    final value = await showCupertinoDialog<String>(
      context: context,
      builder: (_) =>
          _RecordShortcut(action: action, preferences: widget.preferences),
    );
    if (!mounted || value == null || revision != widget.preferences.revision) {
      return;
    }
    await _save(() => widget.preferences.set(action, value));
  }

  Future<void> _import() async {
    if (_working || widget.preferences.busy || widget.preferences.hasSaved) {
      return;
    }
    final revision = widget.preferences.revision;
    setState(() {
      _working = true;
      _notice = null;
    });
    try {
      final selected = await pickDocument(
        maximumBytes: shortcutImportMaximumBytes,
        types: const [
          XTypeGroup(label: 'JSON', extensions: ['json']),
        ],
      );
      if (!mounted ||
          selected == null ||
          revision != widget.preferences.revision) {
        return;
      }
      final parsed = parseShortcutExport(selected.bytes);
      if (parsed.bindings.isEmpty) {
        throw const FormatException('No supported shortcuts');
      }
      final allow = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(_zh ? '导入旧版快捷键？' : 'Import legacy shortcuts?'),
          content: Text(
            _zh
                ? '将保存 ${parsed.bindings.length} 项快捷键，不覆盖已有 Flutter 设置。未连接的旧版动作会跳过：${parsed.unsupported.isEmpty ? '无' : parsed.unsupported.join(', ')}。'
                : 'Save ${parsed.bindings.length} shortcuts without replacing existing Flutter settings. Unconnected legacy actions are skipped: ${parsed.unsupported.isEmpty ? 'none' : parsed.unsupported.join(', ')}.',
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(_zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, true),
              child: Text(_zh ? '导入' : 'Import'),
            ),
          ],
        ),
      );
      if (!mounted ||
          allow != true ||
          revision != widget.preferences.revision) {
        return;
      }
      await widget.preferences.importBindings(parsed.bindings);
      if (mounted) {
        setState(
          () => _notice = _zh
              ? '已导入支持的快捷键，原文件保留。'
              : 'Supported shortcuts imported. The source file was kept.',
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _notice = _zh ? '导入未完成。请检查文件版本、大小和快捷键冲突，已有设置保留。' : 'Import did not finish. Check the file version, size and key conflicts. Existing settings were kept.',
        );
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.preferences,
    builder: (context, _) {
      final preferences = widget.preferences;
      final busy = _working || preferences.busy;
      final filtered = MailShortcut.values.where((action) =>
          [action.label(_zh),action.english,preferences.binding(action)]
            .any((text) => text.toLowerCase().contains(_filter))).toList();
      return PebbleWorkspacePage(
      area: PebbleArea.device,
        navigationBar: CupertinoNavigationBar(
          middle: Text(_zh ? '自定义快捷键' : 'Custom shortcuts'),
        ),
        child: PebbleFormBody(
          maxWidth: 720,
          children: [
              ToolTitle(_zh?'键盘操作':'Keyboard commands', _zh?'按名称或当前按键查找操作，然后点选录制。':'Find an action by name or key, then select it to record a new binding.',icon:CupertinoIcons.keyboard),
            CupertinoSearchTextField(placeholder:_zh?'搜索操作或按键':'Search commands or keys',onChanged:(v)=>setState(()=>_filter=v.trim().toLowerCase())),
            const SizedBox(height:12),
            if (_filter.isEmpty)
                PebbleFormNote(defaultTargetPlatform == TargetPlatform.macOS
                    ? (_zh ? '⌘. 或 ⌘, 打开设置，Esc 返回上一级。' : '⌘. or ⌘, opens Settings. Esc goes back one level.')
                    : (_zh ? 'Esc 返回上一级或取消录制。' : 'Esc goes back one level or cancels recording.')),
            if (busy)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 14),
                child: Center(child: CupertinoActivityIndicator()),
              ),
            if (preferences.failed || _notice != null)
              PebbleFormStatus(
                _notice ??
                    (_zh
                        ? '无法读取或保存快捷键，当前保留默认值或上次成功值。重新加载后重试。'
                        : 'Shortcuts could not be read or saved. Defaults or the last saved values remain. Reload and retry.'),
                error: preferences.failed && _notice == null,
              ),
            PebbleFormGroup(
              title: _zh ? '快捷键' : 'Shortcuts',
              children: [
                if (filtered.isEmpty)
                PebbleFormNote(_zh ? '没有匹配的操作。试试其他名称或按键。' : 'No matches. Try a different command or key.'),
              for (final action in filtered)
                  PebbleFormActionRow(
                    label: action.label(_zh),
                    trailing: PebbleKeycap(preferences.binding(action).isEmpty
                        ? (_zh ? '未绑定' : 'Unbound')
                        : preferences.binding(action)),
                    onPressed: busy ? null : () => _record(action),
                  ),
              ],
            ),
            const SizedBox(height: 20),
            PebbleFormNote(
              _zh
                  ? '仅用于桌面键盘。设置按此设备的资料库保存；Ctrl 在 Mac 上也接受 Command。输入框与输入法组合输入保留原有行为，系统占用的快捷键可能无法送达。Escape 始终可以关闭阅读器或取消录制。'
                  : 'Desktop keyboards only. Settings are saved for this profile on this device. Ctrl also accepts Command on Mac. Text inputs and IME composition keep their normal behavior; system shortcuts may not reach the app. Escape always closes a reader or cancels recording.',
            ),
            PebbleFormButton(
              label: _zh ? '重新加载' : 'Reload',
              onPressed: busy ? null : preferences.reload,
            ),
            const SizedBox(height: 10),
            PebbleFormButton(
              label: _zh ? '导入旧版快捷键' : 'Import legacy shortcuts',
              onPressed: busy || preferences.hasSaved ? null : _import,
            ),
            if (preferences.hasSaved)
              PebbleFormNote(
                _zh
                    ? '此资料库已有保存值，导入不会覆盖它们。'
                    : 'This profile already has saved values; import preserves them.',
              ),
            const SizedBox(height: 10),
            PebbleFormButton(
              label: _zh ? '恢复默认快捷键' : 'Reset shortcuts',
              destructive: true,
              onPressed: busy
                  ? null
                  : () async {
                      final revision = preferences.revision;
                      final allow = await showCupertinoDialog<bool>(
                        context: context,
                        builder: (context) => CupertinoAlertDialog(
                          title: Text(
                            _zh ? '恢复默认快捷键？' : 'Reset shortcuts?',
                          ),
                          content: Text(
                            _zh
                                ? '将替换此资料库的自定义快捷键，旧版导入仍保持关闭。'
                                : 'Replace this profile’s custom shortcuts. Legacy import remains disabled.',
                          ),
                          actions: [
                            CupertinoDialogAction(
                              onPressed: () => Navigator.pop(context, false),
                              child: Text(_zh ? '取消' : 'Cancel'),
                            ),
                            CupertinoDialogAction(
                              isDestructiveAction: true,
                              onPressed: () => Navigator.pop(context, true),
                              child: Text(_zh ? '恢复默认' : 'Reset'),
                            ),
                          ],
                        ),
                      );
                      if (mounted &&
                          allow == true &&
                          revision == preferences.revision) {
                        await _save(preferences.reset);
                      }
                    },
            ),
          ],
        ),
      );
    },
  );
}

class _RecordShortcut extends StatefulWidget {
  const _RecordShortcut({required this.action, required this.preferences});
  final MailShortcut action;
  final ShortcutPreferences preferences;
  @override
  State<_RecordShortcut> createState() => _RecordShortcutState();
}

class _RecordShortcutState extends State<_RecordShortcut> {
  String? _error;
  bool _closing = false;
  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    void finish(String? binding) {
      if (_closing || ModalRoute.of(context)?.isCurrent != true) return;
      _closing = true;
      Navigator.pop(context, binding);
    }

    return Focus(
      autofocus: true,
      onKeyEvent: (_, event) {
        if (_closing || event is KeyUpEvent) return KeyEventResult.ignored;
        if (event.logicalKey == LogicalKeyboardKey.escape) {
          finish(null);
          return KeyEventResult.handled;
        }
        if (event is KeyRepeatEvent) return KeyEventResult.handled;
        try {
          final binding = shortcutFromEvent(event);
          if (binding == null) return KeyEventResult.handled;
          final overrides = {
            for (final action in MailShortcut.values)
              action: widget.preferences.binding(action),
            widget.action: binding,
          };
          final conflict = shortcutConflict(overrides);
          if (conflict != null) {
            final other = MailShortcut.values
                .where(
                  (action) =>
                      action != widget.action &&
                      widget.preferences.binding(action) == binding,
                )
                .firstOrNull;
            setState(
              () => _error = zh
                  ? '与 ${other?.label(true) ?? '保留按键'} 冲突，请重试。'
                  : 'Conflicts with ${other?.label(false) ?? 'a reserved key'}. Try another key.',
            );
          } else {
            finish(binding);
          }
        } catch (_) {
          setState(
            () => _error = zh ? '不支持此按键，请使用字母、数字、方向键或功能键。' : 'Unsupported key. Use a letter, number, arrow or function key.',
          );
        }
        return KeyEventResult.handled;
      },
      child: CupertinoAlertDialog(
        title: Text(widget.action.label(zh)),
        content: Semantics(
          liveRegion: true,
          child: Text(
            _error ??
                (zh
                    ? '按下新的快捷键；Escape 取消。'
                    : 'Press a new shortcut. Escape cancels.'),
          ),
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => finish(null),
            child: Text(zh ? '取消' : 'Cancel'),
          ),
          CupertinoDialogAction(
            onPressed: () => finish(''),
            child: Text(zh ? '取消绑定' : 'Unbind'),
          ),
        ],
      ),
    );
  }
}
