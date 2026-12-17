import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'pebble_secondary.dart';
import 'shortcut_bindings.dart';
import 'pebble_tokens.dart';

bool get desktopCommandsSupported => switch (defaultTargetPlatform) {
  TargetPlatform.macOS ||
  TargetPlatform.windows ||
  TargetPlatform.linux => true,
  _ => false,
};

enum ShellCommand {
  palette(
    'Commands and shortcuts',
    '命令与快捷键',
    LogicalKeyboardKey.keyK,
    modified: true,
  ),
  inbox(
    'Go to Inbox',
    '前往收件箱',
    LogicalKeyboardKey.keyI,
    modified: true,
    shift: true,
  ),
  board(
    'Go to Board',
    '前往看板',
    LogicalKeyboardKey.keyK,
    modified: true,
    shift: true,
  ),
  search(
    'Search mail',
    '搜索邮件',
    LogicalKeyboardKey.keyF,
    modified: true,
    shift: true,
  ),
  contacts('Go to Contacts', '前往联系人', null),
  settings(
    'Open Settings',
    '打开设置',
    LogicalKeyboardKey.keyB,
    modified: true,
    shift: true,
  ),
  compose('Compose new message', '写新邮件', LogicalKeyboardKey.keyC),
  drafts('Open drafts', '打开草稿', null),
  starred('Show starred mail', '查看星标邮件', null),
  snoozed('Show snoozed mail', '查看稍后处理邮件', null),
  notifications(
    'Toggle notifications',
    '开关通知',
    LogicalKeyboardKey.keyN,
    modified: true,
    shift: true,
  );

  const ShellCommand(
    this.english,
    this.chinese,
    this.key, {
    this.modified = false,
    this.shift = false,
  });

  final String english;
  final String chinese;
  final LogicalKeyboardKey? key;
  final bool modified;
  final bool shift;

  MailShortcut get action => switch (this) {
    palette => MailShortcut.palette,
    inbox => MailShortcut.inbox,
    board => MailShortcut.board,
    search => MailShortcut.search,
    contacts => MailShortcut.contacts,
    settings => MailShortcut.settings,
    compose => MailShortcut.compose,
    drafts => MailShortcut.drafts,
    starred => MailShortcut.starred,
    snoozed => MailShortcut.snoozed,
    notifications => MailShortcut.notifications,
  };

  String label(bool zh) => zh ? chinese : english;

  String get shortcut => key == null
      ? ''
      : [
          if (modified)
            defaultTargetPlatform == TargetPlatform.macOS ? '⌘' : 'Ctrl',
          if (shift) 'Shift',
          key!.keyLabel,
        ].join('+');

  bool accepts(KeyEvent event) =>
      key != null &&
      [
        SingleActivator(
          key!,
          control: modified,
          shift: shift,
          includeRepeats: false,
        ),
        if (modified)
          SingleActivator(
            key!,
            meta: true,
            shift: shift,
            includeRepeats: false,
          ),
      ].any((binding) => binding.accepts(event, HardwareKeyboard.instance));
}

EditableTextState? _focusedEditor() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context is StatefulElement && context.state is EditableTextState) {
    return context.state as EditableTextState;
  }
  return context?.findAncestorStateOfType<EditableTextState>();
}

bool desktopKeyEventAllowed(
  BuildContext context,
  KeyEvent event, {
  bool allowTextInput = false,
}) =>
    event is KeyDownEvent &&
    desktopShortcutContextAllowed(context, allowTextInput: allowTextInput);

bool desktopShortcutContextAllowed(
  BuildContext context, {
  bool allowTextInput = false,
}) {
  if (!desktopCommandsSupported ||
      ModalRoute.of(context)?.isCurrent != true ||
      (WidgetsBinding.instance.lifecycleState != null &&
          WidgetsBinding.instance.lifecycleState !=
              AppLifecycleState.resumed)) {
    return false;
  }
  return desktopEditorAllowsShortcut(allowTextInput: allowTextInput);
}

bool desktopEditorAllowsShortcut({required bool allowTextInput}) {
  final editor = _focusedEditor();
  if (editor == null) return true;
  final composing = editor.widget.controller.value.composing;
  return allowTextInput && (!composing.isValid || composing.isCollapsed);
}

Future<void> revealLoadedMailRow({
  required String id,
  required List<String> ids,
  required Map<String, GlobalKey> rowKeys,
  required GlobalKey listStart,
  required ScrollController scroll,
  required bool Function() isCurrent,
}) async {
  await WidgetsBinding.instance.endOfFrame;
  if (!isCurrent()) return;
  var row = rowKeys[id]?.currentContext;
  var direction = 1;
  if (row == null) {
    final target = ids.indexOf(id);
    if (target < 0) return;
    int? nearest;
    BuildContext? anchor;
    for (var index = 0; index < ids.length; index++) {
      final candidate = rowKeys[ids[index]]?.currentContext;
      if (candidate != null &&
          (nearest == null ||
              (index - target).abs() < (nearest - target).abs())) {
        nearest = index;
        anchor = candidate;
      }
    }
    if (nearest != null && nearest > target) direction = -1;
    anchor ??= listStart.currentContext;
    if (anchor == null || !anchor.mounted) return;
    await Scrollable.ensureVisible(anchor, alignment: direction > 0 ? 1 : 0);
    await WidgetsBinding.instance.endOfFrame;
  }
  // Lazy rows need layout before ensureVisible can address their real height.
  while (isCurrent() && scroll.hasClients) {
    row = rowKeys[id]?.currentContext;
    if (row != null && row.mounted) {
      await Scrollable.ensureVisible(row, alignment: 0.5);
      return;
    }
    final position = scroll.position;
    final next = (position.pixels + direction * position.viewportDimension / 2)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    if (next == position.pixels) return;
    scroll.jumpTo(next);
    await WidgetsBinding.instance.endOfFrame;
  }
}

class ShellKeyboardShortcuts extends StatelessWidget {
  const ShellKeyboardShortcuts({
    super.key,
    required this.onCommand,
    required this.child,
  });

  final ValueChanged<ShellCommand> onCommand;
  final Widget child;

  @override
  Widget build(BuildContext context) => !desktopCommandsSupported
      ? child
      : FocusScope(
          autofocus: true,
          onKeyEvent: (_, event) {
            // A Mac window command, separate from the editable mail shortcuts:
            // Control-period and punctuation in other platforms stay untouched.
            if (!kIsWeb &&
                defaultTargetPlatform == TargetPlatform.macOS &&
                const SingleActivator(
                  LogicalKeyboardKey.period,
                  meta: true,
                  includeRepeats: false,
                ).accepts(event, HardwareKeyboard.instance)) {
              if (!desktopKeyEventAllowed(context, event, allowTextInput: true)) {
                return KeyEventResult.ignored;
              }
              onCommand(ShellCommand.settings);
              return KeyEventResult.handled;
            }
            ShellCommand? command;
            for (final candidate in ShellCommand.values) {
              if (mailShortcutAccepts(context, candidate.action, event)) {
                command = candidate;
                break;
              }
            }
            if (command == null &&
                mailShortcutAccepts(context, MailShortcut.focusSearch, event)) {
              command = ShellCommand.search;
            }
            if (command == null ||
                !desktopKeyEventAllowed(
                  context,
                  event,
                  allowTextInput: command == ShellCommand.palette,
                )) {
              return KeyEventResult.ignored;
            }
            onCommand(command);
            return KeyEventResult.handled;
          },
          child: child,
        );
}

class ShellCommandPalette extends StatefulWidget {
  const ShellCommandPalette({super.key, required this.canCompose});

  final bool canCompose;

  @override
  State<ShellCommandPalette> createState() => _ShellCommandPaletteState();
}

class _ShellCommandPaletteState extends State<ShellCommandPalette> {
  final _query = TextEditingController();
  final _queryFocus = FocusNode(debugLabel: 'Command search');
  final _scroll = ScrollController();
  final _rowKeys = {
    for (final command in ShellCommand.values) command: GlobalKey(),
  };
  var _selected = 0;
  var _closing = false;

  List<ShellCommand> get _results => ShellCommand.values
      .where(
        (command) =>
            command != ShellCommand.palette &&
            (_query.text.trim().isEmpty ||
                '${command.english} ${command.chinese} ${mailShortcutLabel(context, command.action)}'
                    .toLowerCase()
                    .contains(_query.text.trim().toLowerCase())),
      )
      .toList();

  bool _enabled(ShellCommand command) =>
      widget.canCompose ||
      (command != ShellCommand.compose && command != ShellCommand.drafts);

  void _finish([ShellCommand? command]) {
    if (_closing ||
        ModalRoute.of(context)?.isCurrent != true ||
        (command != null && !_enabled(command))) {
      return;
    }
    _closing = true;
    Navigator.pop(context, command);
  }

  void _move(int delta) {
    final results = _results;
    if (results.isEmpty) return;
    setState(
      () => _selected = (_selected + delta).clamp(0, results.length - 1),
    );
    final command = results[_selected];
    _queryFocus.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final row = _rowKeys[command]?.currentContext;
      if (mounted && !_closing && row != null) {
        Scrollable.ensureVisible(row, alignment: 0.5);
      }
    });
  }

  @override
  void dispose() {
    _query.dispose();
    _queryFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final results = _results;
    final active = results.isEmpty
        ? null
        : results[_selected.clamp(0, results.length - 1)];
    return Focus(
      onKeyEvent: (_, event) {
        if (ModalRoute.of(context)?.isCurrent != true || event is KeyUpEvent) {
          return KeyEventResult.ignored;
        }
        final composing = _query.value.composing;
        if (composing.isValid && !composing.isCollapsed) {
          return KeyEventResult.ignored;
        }
        if (event.logicalKey == LogicalKeyboardKey.escape) {
          _finish();
        } else if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
          _move(1);
        } else if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
          _move(-1);
        } else if (_queryFocus.hasFocus &&
            event is KeyDownEvent &&
            (event.logicalKey == LogicalKeyboardKey.enter ||
                event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
          if (active != null) _finish(active);
        } else {
          return KeyEventResult.ignored;
        }
        return KeyEventResult.handled;
      },
      child: PebbleWorkspacePage(
      area: PebbleArea.device,
        navigationBar: CupertinoNavigationBar(
          middle: Text(zh ? '命令' : 'Commands'),
          trailing: CupertinoButton(
            foregroundColor: CupertinoColors.label.resolveFrom(context),
            key: const ValueKey('close-command-palette'),
            padding: EdgeInsets.zero,
            onPressed: () => _finish(),
            child: Text(zh ? '关闭' : 'Close'),
          ),
        ),
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
                    child: CupertinoSearchTextField(
                      key: const ValueKey('command-query'),
                      controller: _query,
                      focusNode: _queryFocus,
                      autofocus: true,
                      placeholder: zh ? '搜索命令' : 'Find a command',
                      backgroundColor: PebbleColors.sunken.resolveFrom(context),
                      borderRadius: BorderRadius.circular(
                        PebbleRadius.control,
                      ),
                      itemColor: PebbleColors.textSecondary.resolveFrom(
                        context,
                      ),
                      placeholderStyle: TextStyle(
                        fontSize: 15,
                        color: PebbleColors.textTertiary.resolveFrom(context),
                      ),
                      style: TextStyle(
                        fontSize: 15,
                        color: PebbleColors.text.resolveFrom(context),
                      ),
                      onChanged: (_) {
                        setState(() => _selected = 0);
                        if (_scroll.hasClients) _scroll.jumpTo(0);
                      },
                      onSubmitted: (_) {
                        if (active != null &&
                            _query.value.composing.isCollapsed) {
                          _finish(active);
                        }
                      },
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        results.isEmpty
                            ? (zh ? '没有匹配命令' : 'No matching commands')
                            : '${zh ? '已选择：' : 'Selected: '}${active!.label(zh)}',
                        style: TextStyle(
                          fontSize: 13,
                          color: PebbleColors.textSecondary.resolveFrom(
                            context,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      controller: _scroll,
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final command in results)
                            Semantics(
                              key: _rowKeys[command],
                              selected: command == active,
                              child: Padding(
                                padding: const EdgeInsets.only(bottom: 4),
                                child: CupertinoButton(
                                  key: ValueKey('command-${command.name}'),
                                  padding: EdgeInsets.zero,
                                  borderRadius: BorderRadius.circular(
                                    PebbleRadius.control,
                                  ),
                                  onPressed: _enabled(command)
                                      ? () => _finish(command)
                                      : null,
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: command == active
                                          ? PebbleColors.sidebarActive.resolveFrom(context)
                                          : null,
                                      borderRadius: BorderRadius.circular(
                                        PebbleRadius.control,
                                      ),
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 10,
                                    ),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                command.label(zh),
                                                maxLines: 2,
                                                style: TextStyle(
                                                  fontSize: 15,
                                                  color: _enabled(command)
                                                      ? command == active
                                                            ? PebbleColors.accent
                                                            : PebbleColors.text
                                                                  .resolveFrom(
                                                                    context,
                                                                  )
                                                      : PebbleColors
                                                            .textTertiary
                                                            .resolveFrom(
                                                              context,
                                                            ),
                                                ),
                                              ),
                                              if (!_enabled(command) ||
                                                  mailShortcutLabel(
                                                    context,
                                                    command.action,
                                                  ).isNotEmpty) ...[
                                                const SizedBox(height: 2),
                                                Text(
                                                  [
                                                    if (mailShortcutLabel(
                                                      context,
                                                      command.action,
                                                    ).isNotEmpty)
                                                      mailShortcutLabel(
                                                        context,
                                                        command.action,
                                                      ),
                                                    if (!_enabled(command))
                                                      zh
                                                          ? '需要可用的资料库账户'
                                                          : 'Requires an available profile account',
                                                  ].join(' · '),
                                                  maxLines: 3,
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    color: PebbleColors
                                                        .textSecondary
                                                        .resolveFrom(context),
                                                  ),
                                                ),
                                              ],
                                            ],
                                          ),
                                        ),
                                        if (mailShortcutLabel(
                                          context,
                                          command.action,
                                        ).isNotEmpty)
                                          Padding(
                                            padding: const EdgeInsets.only(
                                              left: 10,
                                            ),
                                            child: Text(
                                              mailShortcutLabel(
                                                context,
                                                command.action,
                                              ),
                                              style: TextStyle(
                                                fontSize: 13,
                                                color: PebbleColors
                                                    .textTertiary
                                                    .resolveFrom(context),
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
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
