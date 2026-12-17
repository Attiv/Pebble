import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
// SelectableText has no Cupertino export in the pinned SDK.
// ignore: deprecated_member_use
import 'package:flutter/material.dart' show SelectableText;
import 'package:webview_flutter/webview_flutter.dart';

import 'pebble_secondary.dart';
import 'pebble_touch.dart';
import 'attachment_export.dart';
import 'board_note_editor.dart';
import 'mail_actions.dart';
import 'mailto.dart';
import 'message_flag_actions.dart';
import 'message_attachments.dart';
import 'message_contact_sheet.dart';
import 'message_header.dart';
import 'message_html_view.dart';
import 'message_reading_theme.dart';
import 'pebble_tokens.dart';
import 'message_move_sheet.dart';
import 'message_tools_page.dart';
import 'meeting_invitation_page.dart';
import 'meeting_invitation_card.dart';
import 'profile_accounts.dart';
import 'reader_language_preferences.dart';
import 'reading_theme_preferences.dart';
import 'remote_image_preferences.dart';
import 'rust_api.dart';
import 'shell_commands.dart';
import 'shortcut_bindings.dart';

typedef LoadMessageDetail = Future<MessageDetail?> Function({
  required String accountId,
  String? folderId,
  required String messageId,
  required MessagePrivacyMode privacyMode,
});

typedef UpdateBoardCardFromReader = Future<void> Function({
  required BoardColumn column,
});

String _boardTitle(BoardColumn column, bool chinese) => switch (column) {
  BoardColumn.todo => chinese ? '待办' : 'To do',
  BoardColumn.waiting => chinese ? '等待' : 'Waiting',
  BoardColumn.done => chinese ? '完成' : 'Done',
};

class MessageDetailPage extends StatefulWidget {
  const MessageDetailPage({
    super.key,
    required this.accountId,
    required this.folderId,
    required this.messageId,
    required this.loadMessageDetail,
    this.saveAttachment = exportProfileAttachment,
    this.loadAttachmentBytes = loadProfileAttachmentBytes,
    this.shareAttachment = shareProfileAttachment,
    this.openAttachment = openProfileAttachment,
    this.readingThemePreferences,
    this.remoteImagePreferences,
    this.loadMessageContact = loadProfileMessageContact,
    this.updateMessageFlags = updateProfileMessageFlags,
    this.archiveMessage = archiveOrRestoreProfileMessage,
    this.deleteMessage = deleteProfileMessage,
    this.restoreMessage = restoreProfileMessage,
    this.moveMessage = moveProfileMessage,
    this.loadMoveFolders = loadProfileFolders,
    this.authorizeEditing = authorizeProfileEditing,
    this.editingAuthorized = isProfileEditingAuthorized,
    this.boardProfileDirectory,
    this.boardActions,
    this.updateBoardCard,
    this.authorizeBoardEditing,
    this.boardEditingAuthorized,
    this.onCompose,
    this.onMailto,
    this.profileDirectory,
    this.actions,
    this.onNavigateMessage,
    this.embedded = false,
    this.onClose,
    this.loadCachedInvitation = getCachedMeetingInvitationFromProfile,
  });

  final Future<void> Function(ReplyIntent, bool Function())? onCompose;
  final OpenMailtoDraft? onMailto;
  final String? profileDirectory;
  final ProfileMailActions? actions;
  final ValueChanged<int>? onNavigateMessage;
  final bool embedded;
  final VoidCallback? onClose;
  final LoadCachedInvitation loadCachedInvitation;
  final String accountId;
  final String? folderId;
  final String messageId;
  final LoadMessageDetail loadMessageDetail;
  final ExportAttachment saveAttachment;
  final ExportAttachment shareAttachment;
  final ExportAttachment openAttachment;
  final LoadAttachmentBytes loadAttachmentBytes;
  final ReadingThemePreferences? readingThemePreferences;
  final RemoteImagePreferences? remoteImagePreferences;
  final LoadMessageContact loadMessageContact;
  final UpdateMessageFlags updateMessageFlags;
  final Future<MailArchiveUpdate> Function({
    required String accountId,
    String? folderId,
    required String messageId,
  })
  archiveMessage;
  final Future<MailLifecycleUpdate> Function({
    required String accountId,
    String? folderId,
    required String messageId,
  })
  deleteMessage;
  final Future<MailLifecycleUpdate> Function({
    required String accountId,
    String? folderId,
    required String messageId,
  })
  restoreMessage;
  final MoveMessage moveMessage;
  final Future<List<FolderSummary>> Function(String) loadMoveFolders;
  final Future<bool> Function() authorizeEditing;
  final bool Function() editingAuthorized;
  final String? boardProfileDirectory;
  final ProfileMailActions? boardActions;
  final UpdateBoardCardFromReader? updateBoardCard;
  final Future<bool> Function()? authorizeBoardEditing;
  final bool Function()? boardEditingAuthorized;

  @override
  State<MessageDetailPage> createState() => _MessageDetailPageState();
}

class _MessageDetailPageState extends State<MessageDetailPage> {
  bool _composing = false;
  var _composeGeneration = 0;
  late Future<MessageDetail?> _detail;
  var _allowRemoteImages = false;
  var _blockRemoteImages = false;
  var _organizing = false;
  var _showingInvitation = false;
  ValueNotifier<bool>? _invitationCurrent;
  var _showingPrivacy = false;
  var _readingTheme = MessageReadingTheme.card;
  var _showingReadingTheme = false;
  var _recipientsExpanded = false;
  var _showingAddresses = false;
  bool? _addressCopied;
  ValueNotifier<bool>? _contactCurrent;
  var _flagBusy = false;
  var _archiveBusy = false;
  var _archiveGeneration = 0;
  var _archiveError = false;
  var _archiveQueued = false;
  bool _autoMarkReadAttempted = false;
  final _readerFocusNode = FocusNode();
  var _deleteBusy = false;
  var _deleteError = false;
  var _deleteQueued = false;
  var _moveBusy = false;
  var _moveError = false;
  var _moveQueued = false;
  ValueNotifier<bool>? _moveCurrent;
  var _boardBusy = false;
  var _boardError = false;
  var _boardSaved = false;
  var _boardGeneration = 0;
  ValueNotifier<bool>? _boardCurrent;
  var _flagError = false;
  var _flagTouched = false;
  var _waitingForFlags = false;
  bool? _desiredRead;
  bool? _desiredStar;
  MailFlagUpdate? _flagState;
  // 内联的 AI 摘要／翻译面板（2026-12-08）：不再跳转到独立页面。
  _ReaderAssistantRequest? _assistant;
  var _assistantGeneration = 0;

  // Keep native document and in-flight attachment export alive across layouts.
  final _bodyKey = GlobalKey<MessageHtmlViewState>();
  final _controlsKey = GlobalKey();

  bool get _mailBusy =>
      _composing ||
      _organizing ||
      _showingInvitation ||
      _flagBusy ||
      _archiveBusy ||
      _deleteBusy ||
      _moveBusy ||
      _boardBusy;

  Future<void> _compose(ReplyIntent intent) async {
    final compose = widget.onCompose;
    if (_mailBusy || compose == null) return;
    final source = _detail;
    final generation = ++_composeGeneration;
    bool current() =>
        mounted &&
        generation == _composeGeneration &&
        identical(source, _detail) &&
        ModalRoute.of(context)?.isCurrent == true &&
        (WidgetsBinding.instance.lifecycleState == null ||
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed);
    setState(() => _composing = true);
    try {
      await compose(intent, current);
    } finally {
      if (mounted && generation == _composeGeneration) {
        setState(() => _composing = false);
      }
    }
  }

  KeyEventResult _readerKey(
    KeyEvent event,
    AsyncSnapshot<MessageDetail?> snapshot,
    Future<MessageDetail?> source,
  ) {
    if (!desktopKeyEventAllowed(context, event)) return KeyEventResult.ignored;
    bool matches(MailShortcut action) =>
        mailShortcutAccepts(context, action, event);
    if (shortcutAccepts('Escape', event) || matches(MailShortcut.close)) {
      if (widget.embedded) {
        widget.onClose?.call();
        return KeyEventResult.handled;
      }
      final focusContext = FocusManager.instance.primaryFocus?.context;
      if (focusContext != null) {
        Actions.maybeInvoke(focusContext, const DismissIntent());
      }
      return KeyEventResult.handled;
    }
    if (!identical(source, _detail) || _mailBusy) return KeyEventResult.ignored;
    if (widget.onNavigateMessage != null &&
        (matches(MailShortcut.next) || matches(MailShortcut.previous))) {
      widget.onNavigateMessage!(matches(MailShortcut.next) ? 1 : -1);
      return KeyEventResult.handled;
    }
    final detail = snapshot.data;
    if (snapshot.hasError ||
        snapshot.connectionState != ConnectionState.done ||
        detail == null) {
      return KeyEventResult.ignored;
    }
    final intent = matches(MailShortcut.reply)
        ? ReplyIntent.reply
        : matches(MailShortcut.replyAll)
        ? ReplyIntent.replyAll
        : matches(MailShortcut.forward)
        ? ReplyIntent.forward
        : null;
    if (intent != null && widget.onCompose != null) {
      unawaited(_compose(intent));
    } else if (matches(MailShortcut.star)) {
      unawaited(
        _changeFlags(
          detail,
          isStarred: !(_flagState?.isStarred ?? detail.isStarred),
        ),
      );
    } else if (matches(MailShortcut.archive) && !_archiveQueued) {
      unawaited(_archiveOrRestore());
    } else if (matches(MailShortcut.summarize) &&
        widget.actions != null &&
        widget.profileDirectory != null) {
      _openAssistant(summarize: true);
    } else if (matches(MailShortcut.translateSelection) &&
        widget.actions != null &&
        widget.profileDirectory != null) {
      unawaited(_translateSelectionOrMessage());
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// Last successfully loaded detail, kept on screen while a
  /// background refresh is in flight or has failed.
  MessageDetail? _lastDetail;

  /// Whether the current detail future came from a background
  /// mail-change refresh (retain content) rather than an explicit
  /// reload (show loading / error states).
  bool _retainOnRefresh = false;

  @override
  void initState() {
    super.initState();
    if (widget.embedded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _readerFocusNode.requestFocus();
      });
    }
    _allowRemoteImages = widget.remoteImagePreferences?.alwaysLoad ?? false;
    _detail = _load();
    _readingTheme =
        widget.readingThemePreferences?.theme ?? MessageReadingTheme.card;
    widget.readingThemePreferences?.addListener(_preferencesChanged);
    widget.remoteImagePreferences?.addListener(_remoteImagesChanged);
    profileMailActions.addListener(_mailChanged);
  }

  void _mailChanged() {
    // Local board edits do not require replacing the native message body.
    if (!mounted ||
        _flagBusy ||
        _boardBusy ||
        _organizing ||
        _showingInvitation) {
      return;
    }
    setState(() {
      _flagState = null;
      _retainOnRefresh = true;
      _detail = _load();
    });
  }

  Future<void> _changeFlags(
    MessageDetail detail, {
    bool? isRead,
    bool? isStarred,
  }) async {
    if (_mailBusy) return;
    final source = _detail;
    bool current() => mounted && identical(source, _detail);
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    setState(() {
      _flagBusy = true;
      _flagError = false;
    });
    try {
      if (!widget.editingAuthorized()) {
        final allow = await showCupertinoDialog<bool>(
          context: context,
          barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
          builder: (context) => CupertinoAlertDialog(
            title: Text(chinese ? '允许编辑邮件？' : 'Allow mail changes?'),
            content: Text(
              chinese ? '关闭使用此资料库的旧客户端后继续。此操作会更新邮箱中的已读、星标或归档状态；连接失败时会持久保存并重试。' : 'Close the other Pebble client using this profile. Read, star, or archive changes update your mailbox; connection failures are saved for retry.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context, false),
                child: Text(chinese ? '取消' : 'Cancel'),
              ),
              CupertinoDialogAction(
                isDefaultAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(chinese ? '允许编辑' : 'Allow changes'),
              ),
            ],
          ),
        );
        if (allow != true || !current()) return;
        if (!await widget.authorizeEditing() || !current()) return;
      }
      if (!current()) return;
      final result = await widget.updateMessageFlags(
        accountId: widget.accountId,
        folderId: widget.folderId,
        messageId: widget.messageId,
        isRead: isRead,
        isStarred: isStarred,
      );
      if (!current()) return;
      setState(() {
        _flagState = result;
        _flagTouched = true;
        _waitingForFlags = result.queued;
        _desiredRead = isRead;
        _desiredStar = isStarred;
      });
    } catch (_) {
      if (current()) setState(() => _flagError = true);
    } finally {
      if (current()) setState(() => _flagBusy = false);
    }
  }

  Future<void> _archiveOrRestore() async {
    if (_mailBusy || _archiveQueued) return;
    final generation = ++_archiveGeneration;
    final accountId = widget.accountId;
    final folderId = widget.folderId;
    final messageId = widget.messageId;
    bool current() => mounted && generation == _archiveGeneration;
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    setState(() {
      _archiveBusy = true;
      _archiveError = false;
    });
    try {
      if (!widget.editingAuthorized()) {
        final allow = await showCupertinoDialog<bool>(
          context: context,
          barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
          builder: (context) => CupertinoAlertDialog(
            title: Text(chinese ? '允许编辑邮件？' : 'Allow mail changes?'),
            content: Text(
              chinese ? '关闭使用此资料库的旧客户端后继续。此操作会更新邮箱中的已读、星标或归档状态；连接失败时会持久保存并重试。' : 'Close the other Pebble client using this profile. Read, star, or archive changes update your mailbox; connection failures are saved for retry.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context, false),
                child: Text(chinese ? '取消' : 'Cancel'),
              ),
              CupertinoDialogAction(
                isDefaultAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(chinese ? '允许编辑' : 'Allow changes'),
              ),
            ],
          ),
        );
        if (allow != true || !current()) return;
        if (!await widget.authorizeEditing() || !current()) return;
      }
      if (!current()) return;
      final result = await widget.archiveMessage(
        accountId: accountId,
        folderId: folderId,
        messageId: messageId,
      );
      if (!mounted || generation != _archiveGeneration) return;
      if (result.queued) {
        setState(() => _archiveQueued = true);
      } else if (widget.embedded) {
        widget.onClose?.call();
      } else if (ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).maybePop();
      } else {
        setState(() => _detail = _load());
      }
    } catch (_) {
      if (current()) setState(() => _archiveError = true);
    } finally {
      if (current()) setState(() => _archiveBusy = false);
    }
  }

  Future<void> _deleteOrRestore(
    MessageDetail detail, {
    bool permanently = false,
  }) async {
    if (_mailBusy || _deleteQueued) return;
    if (permanently && !detail.isTrashed) return;
    final generation = ++_archiveGeneration;
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    bool current() => mounted && generation == _archiveGeneration;
    setState(() {
      _deleteBusy = true;
      _deleteError = false;
    });
    try {
      if (permanently) {
        final confirmed = await showCupertinoDialog<bool>(
          context: context,
          barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
          builder: (context) => CupertinoAlertDialog(
            title: Text(chinese ? '永久删除邮件？' : 'Delete permanently?'),
            content: Text(
              chinese ? '此邮件将从邮箱中永久删除，无法恢复。' : 'This message will be permanently deleted and cannot be restored.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context, false),
                child: Text(chinese ? '取消' : 'Cancel'),
              ),
              CupertinoDialogAction(
                isDestructiveAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(chinese ? '永久删除' : 'Delete permanently'),
              ),
            ],
          ),
        );
        if (confirmed != true || !mounted || generation != _archiveGeneration) {
          return;
        }
      }
      if (!widget.editingAuthorized()) {
        final allow = await showCupertinoDialog<bool>(
          context: context,
          barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
          builder: (context) => CupertinoAlertDialog(
            title: Text(chinese ? '允许编辑邮件？' : 'Allow mail changes?'),
            content: Text(
              chinese ? '关闭使用此资料库的旧客户端后继续。删除或恢复会更新邮箱状态；连接失败时会持久保存并重试。' : 'Close the other Pebble client using this profile. Delete or restore changes update your mailbox; connection failures are saved for retry.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context, false),
                child: Text(chinese ? '取消' : 'Cancel'),
              ),
              CupertinoDialogAction(
                isDefaultAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(chinese ? '允许编辑' : 'Allow changes'),
              ),
            ],
          ),
        );
        if (allow != true || !current()) return;
        if (!await widget.authorizeEditing() || !current()) return;
      }
      final result = detail.isTrashed && !permanently
          ? await widget.restoreMessage(
              accountId: widget.accountId,
              folderId: widget.folderId,
              messageId: widget.messageId,
            )
          : await widget.deleteMessage(
              accountId: widget.accountId,
              folderId: widget.folderId,
              messageId: widget.messageId,
            );
      if (!mounted || generation != _archiveGeneration) return;
      if (result.queued) {
        setState(() => _deleteQueued = true);
      } else if (widget.embedded) {
        widget.onClose?.call();
      } else {
        Navigator.of(context).maybePop();
      }
    } catch (_) {
      if (current()) setState(() => _deleteError = true);
    } finally {
      if (current()) setState(() => _deleteBusy = false);
    }
  }

  Future<void> _move() async {
    if (_mailBusy || _moveQueued) return;
    final generation = ++_archiveGeneration;
    final accountId = widget.accountId;
    final folderId = widget.folderId;
    final messageId = widget.messageId;
    final moveMessage = widget.moveMessage;
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    bool current() => mounted && generation == _archiveGeneration;
    final active = ValueNotifier(true);
    _moveCurrent = active;
    setState(() {
      _moveBusy = true;
      _moveError = false;
    });
    try {
      final target = await showCupertinoModalPopup<FolderSummary>(
        context: context,
        barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
        builder: (_) => MessageMoveSheet(
          accountId: accountId,
          folderId: folderId,
          current: active,
          loadFolders: widget.loadMoveFolders,
        ),
      );
      if (!mounted ||
          !current() ||
          target == null ||
          target.accountId != accountId ||
          target.id.trim().isEmpty) {
        return;
      }
      if (!widget.editingAuthorized()) {
        final allow = await showCupertinoDialog<bool>(
          context: context,
          barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
          builder: (context) => CupertinoAlertDialog(
            title: Text(chinese ? '允许移动邮件？' : 'Allow moving this message?'),
            content: Text(
              chinese ? '关闭使用此资料库的旧客户端后继续。移动会更改邮箱中的邮件位置；连接失败时会持久保存并重试。' : 'Close the other Pebble client using this profile. Moving changes the message location in your mailbox; connection failures are saved for retry.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context, false),
                child: Text(chinese ? '取消' : 'Cancel'),
              ),
              CupertinoDialogAction(
                isDefaultAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(chinese ? '允许编辑' : 'Allow changes'),
              ),
            ],
          ),
        );
        if (allow != true || !current()) return;
        if (!await widget.authorizeEditing() || !current()) return;
      }
      if (!current()) return;
      final result = await moveMessage(
        accountId: accountId,
        folderId: folderId,
        messageId: messageId,
        targetFolderId: target.id,
      );
      if (!mounted || !current()) return;
      if (result.queued) {
        setState(() => _moveQueued = true);
      } else {
        Navigator.of(context).maybePop();
      }
    } catch (_) {
      if (current()) setState(() => _moveError = true);
    } finally {
      if (current()) setState(() => _moveBusy = false);
      if (identical(_moveCurrent, active)) _moveCurrent = null;
    }
  }

  Future<void> _addToBoard() async {
    final update = widget.updateBoardCard;
    if (_mailBusy || _boardBusy || update == null || widget.folderId == null) {
      return;
    }
    final generation = ++_boardGeneration;
    final active = ValueNotifier(true);
    _boardCurrent = active;
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    bool current() => mounted && generation == _boardGeneration && active.value;
    setState(() {
      _boardBusy = true;
      _boardError = false;
      _boardSaved = false;
    });
    try {
      var selected = false;
      final column = await showCupertinoModalPopup<BoardColumn>(
        context: context,
        barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
        builder: (sheetContext) => ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 600,
            maxHeight: MediaQuery.sizeOf(context).height * .85,
          ),
          child: CupertinoActionSheet(
            title: PebbleEditorHeading(chinese ? '添加到看板' : 'Add to board',icon:CupertinoIcons.envelope),
            message: Text(
              chinese ? '仅保存本地看板卡片，不会移动或修改邮件。' : 'Saves a local board card without moving or changing the email.',
            ),
            actions: [
              for (final target in BoardColumn.values)
                CupertinoActionSheetAction(
                  key: ValueKey('reader-board-${target.name}'),
                  onPressed: () {
                    if (selected || !sheetContext.mounted || !current()) return;
                    selected = true;
                    Navigator.pop(sheetContext, target);
                  },
                  child: Text(
                    chinese
                        ? '添加到${_boardTitle(target, true)}'
                        : 'Add to ${_boardTitle(target, false)}',
                  ),
                ),
            ],
            cancelButton: CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(sheetContext),
              child: Text(chinese ? '取消' : 'Cancel'),
            ),
          ),
        ),
      );
      if (!current() || column == null) return;
      if (!mounted) return;
      if (!await _authorizeBoardChange(current)) return;
      await update(column: column);
      if (current()) setState(() => _boardSaved = true);
    } catch (_) {
      if (current()) setState(() => _boardError = true);
    } finally {
      if (current()) setState(() => _boardBusy = false);
      if (identical(_boardCurrent, active)) _boardCurrent = null;
      active.dispose();
    }
  }

  Future<bool> _authorizeBoardChange(
    bool Function() current, {
    bool note = false,
  }) async {
    final actions = note ? widget.boardActions : null;
    final directory = widget.boardProfileDirectory;
    final authorized = note
        ? actions?.authorized ?? false
        : widget.boardEditingAuthorized?.call() ?? widget.editingAuthorized();
    if (authorized) return current();
    if (!mounted || !current() || ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    final allow = await showCupertinoDialog<bool>(
      context: context,
      barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
      builder: (dialogContext) => CupertinoAlertDialog(
        title: Text(
          note
              ? (chinese ? '允许编辑看板备注？' : 'Allow editing board notes?')
              : (chinese ? '允许更改看板？' : 'Allow board changes?'),
        ),
        content: Text(
          note
              ? (chinese
                    ? '请先关闭使用此资料库的旧客户端。读取备注可能升级旧加密格式；开启编辑也会重试已保存的邮件更改。备注操作不修改邮件或卡片归属。'
                    : 'Close the other client using this profile first. Reading can upgrade old note encryption. Enabling editing also retries saved mail changes. Note edits leave mail and card membership unchanged.')
              : (chinese
                    ? '关闭使用此资料库的旧客户端后继续。此操作只保存本地看板卡片。'
                    : 'Close the other Pebble client using this profile first. This only saves a local board card.'),
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () {
              if (dialogContext.mounted &&
                  ModalRoute.of(dialogContext)?.isCurrent == true) {
                Navigator.pop(dialogContext, false);
              }
            },
            child: Text(chinese ? '取消' : 'Cancel'),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () {
              if (dialogContext.mounted &&
                  current() &&
                  ModalRoute.of(dialogContext)?.isCurrent == true) {
                Navigator.pop(dialogContext, true);
              }
            },
            child: Text(chinese ? '允许更改' : 'Allow changes'),
          ),
        ],
      ),
    );
    if (allow != true || !current()) return false;
    if (note) {
      if (actions == null ||
          directory == null ||
          !await actions.authorize(expectedDirectory: directory)) {
        return false;
      }
    } else {
      final authorize = widget.authorizeBoardEditing ?? widget.authorizeEditing;
      if (!await authorize()) return false;
    }
    return current();
  }

  Future<void> _editBoardNote(MessageDetail detail) async {
    final actions = widget.boardActions;
    final directory = widget.boardProfileDirectory;
    final folder = widget.folderId;
    if (!mounted ||
        _mailBusy ||
        actions == null ||
        directory == null ||
        folder == null ||
        folder.trim().isEmpty ||
        detail.accountId != widget.accountId ||
        detail.folderId != folder ||
        detail.id != widget.messageId ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final generation = ++_boardGeneration;
    final active = ValueNotifier(true);
    _boardCurrent = active;
    bool current() => mounted && generation == _boardGeneration && active.value;
    setState(() {
      _boardBusy = true;
      _boardError = false;
      _boardSaved = false;
    });
    try {
      if (!await _authorizeBoardChange(current, note: true) || !current()) {
        return;
      }
      if (!mounted) return;
      final saved = await showCupertinoModalPopup<bool>(
        context: context,
        barrierDismissible: false,
        barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
        builder: (_) => BoardNoteEditor(
          directory: directory,
          accountId: detail.accountId,
          folderId: folder,
          messageId: detail.id,
          subject: detail.subject,
          current: active,
          isCurrent: current,
          actions: actions,
        ),
      );
      if (current() && saved == true) setState(() => _boardSaved = true);
    } catch (_) {
      if (current()) setState(() => _boardError = true);
    } finally {
      if (current()) setState(() => _boardBusy = false);
      if (identical(_boardCurrent, active)) _boardCurrent = null;
      active.dispose();
    }
  }

  void _invalidateBoard() {
    _boardGeneration++;
    final active = _boardCurrent;
    if (active == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(_boardCurrent, active)) active.value = false;
    });
  }

  void _invalidateMove() {
    final active = _moveCurrent;
    _moveCurrent = null;
    if (active == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      active.value = false;
    });
  }

  void _preferencesChanged() {
    if (!mounted) return;
    setState(() => _readingTheme = widget.readingThemePreferences!.theme);
  }

  void _remoteImagesChanged() {
    if (!mounted) return;
    final allow = widget.remoteImagePreferences?.alwaysLoad ?? false;
    if (allow == _allowRemoteImages) return;
    setState(() {
      _allowRemoteImages = allow;
      _blockRemoteImages = false;
      _retainOnRefresh = false;
      _detail = _load();
    });
  }

  @override
  void dispose() {
    _readerFocusNode.dispose();
    profileMailActions.removeListener(_mailChanged);
    _invalidateInvitation();
    _invalidateContact();
    _invalidateMove();
    _invalidateBoard();
    widget.readingThemePreferences?.removeListener(_preferencesChanged);
    widget.remoteImagePreferences?.removeListener(_remoteImagesChanged);
    super.dispose();
  }

  @override
  void didUpdateWidget(MessageDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.loadMessageContact != oldWidget.loadMessageContact) {
      _invalidateContact();
    }
    if (widget.readingThemePreferences != oldWidget.readingThemePreferences) {
      oldWidget.readingThemePreferences?.removeListener(_preferencesChanged);
      widget.readingThemePreferences?.addListener(_preferencesChanged);
      _readingTheme =
          widget.readingThemePreferences?.theme ?? MessageReadingTheme.card;
    }
    if (widget.remoteImagePreferences != oldWidget.remoteImagePreferences) {
      oldWidget.remoteImagePreferences?.removeListener(_remoteImagesChanged);
      widget.remoteImagePreferences?.addListener(_remoteImagesChanged);
      _allowRemoteImages = widget.remoteImagePreferences?.alwaysLoad ?? false;
      _blockRemoteImages = false;
    }
    if (widget.profileDirectory != oldWidget.profileDirectory ||
        widget.actions != oldWidget.actions ||
        widget.accountId != oldWidget.accountId ||
        widget.folderId != oldWidget.folderId ||
        widget.messageId != oldWidget.messageId ||
        widget.loadCachedInvitation != oldWidget.loadCachedInvitation ||
        widget.loadMessageDetail != oldWidget.loadMessageDetail ||
        widget.updateMessageFlags != oldWidget.updateMessageFlags ||
        widget.archiveMessage != oldWidget.archiveMessage ||
        widget.deleteMessage != oldWidget.deleteMessage ||
        widget.restoreMessage != oldWidget.restoreMessage ||
        widget.moveMessage != oldWidget.moveMessage ||
        widget.loadMoveFolders != oldWidget.loadMoveFolders ||
        widget.authorizeEditing != oldWidget.authorizeEditing ||
        widget.boardProfileDirectory != oldWidget.boardProfileDirectory ||
        widget.boardActions != oldWidget.boardActions ||
        widget.updateBoardCard != oldWidget.updateBoardCard ||
        widget.authorizeBoardEditing != oldWidget.authorizeBoardEditing ||
        widget.boardEditingAuthorized != oldWidget.boardEditingAuthorized ||
        widget.onMailto != oldWidget.onMailto ||
        widget.onCompose != oldWidget.onCompose) {
      _composeGeneration++;
      _composing = false;
      _invalidateInvitation();
      _flagBusy = false;
      _archiveBusy = false;
      _deleteBusy = false;
      _deleteError = false;
      _deleteQueued = false;
      _moveBusy = false;
      _moveError = false;
      _moveQueued = false;
      _invalidateMove();
      _boardBusy = false;
      _boardError = false;
      _boardSaved = false;
      _invalidateBoard();
      _archiveGeneration++;
      _archiveError = false;
      _archiveQueued = false;
      _flagError = false;
      _flagTouched = false;
      _waitingForFlags = false;
      _flagState = null;
      _desiredRead = null;
      _desiredStar = null;
      _allowRemoteImages = widget.remoteImagePreferences?.alwaysLoad ?? false;
      _blockRemoteImages = false;
      _readingTheme =
          widget.readingThemePreferences?.theme ?? MessageReadingTheme.card;
      _recipientsExpanded = false;
      _addressCopied = null;
      _invalidateContact();
      _lastDetail = null;
      _retainOnRefresh = false;
      _detail = _load();
    }
  }

  void _invalidateContact() {
    final current = _contactCurrent;
    _contactCurrent = null;
    if (current == null) return;
    // Modal routes are siblings; notify after the reader's build completes.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (current.value) current.value = false;
    });
  }

  Future<void> _composeMailto(
    ComposeDraft draft,
    bool Function() linkCurrent,
  ) async {
    if (_mailBusy || widget.onMailto == null || !linkCurrent()) return;
    final source = _detail;
    setState(() => _composing = true);
    try {
      await widget.onMailto!(
        draft,
        () => mounted && identical(source, _detail) && linkCurrent(),
      );
    } finally {
      if (mounted) setState(() => _composing = false);
    }
  }

  Future<void> _showAddresses(
    String title,
    List<EmailRecipient> recipients,
  ) async {
    if (!mounted || _showingAddresses) return;
    _showingAddresses = true;
    final source = _detail;
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    var selected = false;
    try {
      final action =
          await showCupertinoModalPopup<
            ({String address, bool contact, bool compose})
          >(
            context: context,
            barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
            builder: (sheetContext) {
              void finish(
                String? address, {
                bool contact = false,
                bool compose = false,
              }) {
                if (selected ||
                    !sheetContext.mounted ||
                    ModalRoute.of(sheetContext)?.isCurrent != true) {
                  return;
                }
                selected = true;
                Navigator.pop(
                  sheetContext,
                  address == null
                      ? null
                      : (address: address, contact: contact, compose: compose),
                );
              }

              return ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 600),
                child: CupertinoActionSheet(
                  title: PebbleEditorHeading(title,icon:CupertinoIcons.envelope),
                  message: Text(
                    chinese ? '点按地址以复制。' : 'Tap an address to copy it.',
                  ),
                  actions: [
                    for (final recipient in recipients)
                      CupertinoActionSheetAction(
                        onPressed: () => finish(recipient.address.trim()),
                        child: Semantics(
                          label: chinese ? '复制地址' : 'Copy address',
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (recipient.name?.trim().isNotEmpty == true)
                                Text(recipient.name!.trim()),
                              Text(
                                recipient.address.trim(),
                                textAlign: TextAlign.center,
                                textDirection: TextDirection.ltr,
                              ),
                            ],
                          ),
                        ),
                      ),
                    if (widget.onMailto != null)
                      for (final recipient in recipients)
                        IgnorePointer(
                          ignoring: _mailBusy,
                          child: CupertinoActionSheetAction(
                            onPressed: () =>
                                finish(recipient.address.trim(), compose: true),
                            child: Text(
                              '${chinese ? '写邮件至' : 'Compose to'}: ${recipient.address.trim()}',
                              textDirection: TextDirection.ltr,
                            ),
                          ),
                        ),
                    for (final recipient in recipients)
                      CupertinoActionSheetAction(
                        key: ValueKey(
                          'view-contact-${recipient.address.trim()}',
                        ),
                        onPressed: () =>
                            finish(recipient.address.trim(), contact: true),
                        child: Text(
                          '${chinese ? '查看已保存联系人' : 'View saved contact'}: ${recipient.address.trim()}',
                          textDirection: TextDirection.ltr,
                          textAlign: TextAlign.center,
                        ),
                      ),
                  ],
                  cancelButton: CupertinoActionSheetAction(
                    onPressed: () => finish(null),
                    child: Text(chinese ? '取消' : 'Cancel'),
                  ),
                ),
              );
            },
          );
      if (action == null || !mounted || !identical(source, _detail)) return;
      if (action.compose) {
        final draft = parseMailtoDraft(
          'mailto:${Uri.encodeComponent(action.address)}',
        );
        if (draft != null) {
          await _composeMailto(
            draft,
            () => mounted && identical(source, _detail),
          );
        }
        return;
      }
      if (action.contact) {
        final current = ValueNotifier(true);
        _contactCurrent = current;
        final loader = widget.loadMessageContact;
        final accountId = widget.accountId;
        final folderId = widget.folderId;
        final messageId = widget.messageId;
        try {
          await showCupertinoModalPopup<void>(
            context: context,
            barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
            builder: (context) => MessageContactSheet(
              address: action.address,
              current: current,
              loadContact: () => loader(
                accountId: accountId,
                folderId: folderId,
                messageId: messageId,
                address: action.address,
                isCurrent: () =>
                    mounted &&
                    identical(_contactCurrent, current) &&
                    current.value &&
                    identical(source, _detail),
              ),
            ),
          );
        } finally {
          current.value = false;
          if (identical(_contactCurrent, current)) _contactCurrent = null;
          current.dispose();
        }
        return;
      }
      try {
        await Clipboard.setData(ClipboardData(text: action.address));
        if (mounted && identical(source, _detail)) {
          setState(() => _addressCopied = true);
        }
      } catch (_) {
        if (mounted && identical(source, _detail)) {
          setState(() => _addressCopied = false);
        }
      }
    } finally {
      _showingAddresses = false;
    }
  }

  Future<void> _showReadingTheme() async {
    if (_showingReadingTheme || widget.readingThemePreferences?.busy == true) {
      return;
    }
    _showingReadingTheme = true;
    final source = _detail;
    final preferences = widget.readingThemePreferences;
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    try {
      final theme = await showCupertinoModalPopup<MessageReadingTheme>(
        context: context,
        barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
        builder: (context) {
          var selected = false;
          void finish(MessageReadingTheme? theme) {
            if (selected ||
                !context.mounted ||
                ModalRoute.of(context)?.isCurrent != true) {
              return;
            }
            selected = true;
            Navigator.pop(context, theme);
          }

          return ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: CupertinoActionSheet(
              title: PebbleEditorHeading(chinese ? '阅读样式' : 'Reading appearance',icon:CupertinoIcons.envelope),
              message: Text(
                preferences == null
                    ? (chinese
                          ? '仅用于本次阅读，不会保存。'
                          : 'Applies to this reading only. Not saved.')
                    : (chinese
                          ? '在此设备上记住当前资料库的阅读样式。'
                          : 'Remembered for this profile on this device.'),
              ),
              actions: [
                for (final theme in MessageReadingTheme.values)
                  CupertinoActionSheetAction(
                    key: ValueKey('reading-theme-${theme.name}'),
                    onPressed: () => finish(theme),
                    child: Semantics(
                      selected: theme == _readingTheme,
                      child: Row(
                        children: [
                          Expanded(child: Text(theme.label(chinese))),
                          if (theme == _readingTheme)
                            const Icon(CupertinoIcons.check_mark),
                        ],
                      ),
                    ),
                  ),
              ],
              cancelButton: CupertinoActionSheetAction(
                onPressed: () => finish(null),
                child: Text(chinese ? '取消' : 'Cancel'),
              ),
            ),
          );
        },
      );
      if (theme == null ||
          !mounted ||
          !identical(source, _detail) ||
          preferences != widget.readingThemePreferences) {
        return;
      }
      if (preferences == null) {
        setState(() => _readingTheme = theme);
      } else {
        await preferences.select(theme);
      }
    } finally {
      _showingReadingTheme = false;
    }
  }

  Future<MessageDetail?> _load() {
    final request = _readDetail();
    // FutureBuilder subscribes on the next frame, including after a dialog closes.
    request.ignore();
    return request;
  }

  Future<MessageDetail?> _readDetail() async {
    final accountId = widget.accountId;
    final folderId = widget.folderId;
    final messageId = widget.messageId;
    final detail = await widget.loadMessageDetail(
      accountId: accountId,
      folderId: folderId,
      messageId: messageId,
      privacyMode: _allowRemoteImages
          ? MessagePrivacyMode.loadOnce
          : MessagePrivacyMode.strict,
    );
    if (detail != null &&
        (detail.id != messageId ||
            detail.accountId != accountId ||
            detail.folderId != folderId)) {
      throw StateError('Message context is unavailable');
    }
    if (detail != null && !detail.isRead) {
      unawaited(_markReadOnOpen());
    }
    return detail;
  }

  /// Opening a message marks it as read (user decision, 2026-12-07). Best
  /// effort: when the profile lease is not held this stays silent instead of
  /// prompting, and a failed update simply leaves the message unread.
  Future<void> _markReadOnOpen() async {
    if (_autoMarkReadAttempted) return;
    _autoMarkReadAttempted = true;
    final source = _detail;
    bool current() => mounted && identical(source, _detail);
    try {
      if (!widget.editingAuthorized()) return;
      final result = await widget.updateMessageFlags(
        accountId: widget.accountId,
        folderId: widget.folderId,
        messageId: widget.messageId,
        isRead: true,
      );
      if (!current()) return;
      setState(() {
        _flagState = result;
        _flagTouched = true;
        _waitingForFlags = result.queued;
        _desiredRead = true;
      });
    } catch (_) {
      // Automatic marking must never surface an error in the reader.
    }
  }

  bool _imagesAllowed(MessageDetail detail) =>
      !_blockRemoteImages &&
      (_allowRemoteImages || detail.remoteImagesAllowed == true);

  void _invalidateInvitation() {
    final current = _invitationCurrent;
    if (current != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (identical(_invitationCurrent, current)) current.value = false;
      });
    }
  }

  Future<void> _showInvitation() async {
    final directory = widget.profileDirectory;
    final actions = widget.actions;
    if (_mailBusy || directory == null || actions == null) return;
    final source = _detail;
    final current = _invitationCurrent = ValueNotifier(true);
    setState(() => _showingInvitation = true);
    try {
      await Navigator.of(context).push<void>(
        CupertinoPageRoute(
          builder: (_) => MeetingInvitationPage(
            directory: directory,
            accountId: widget.accountId,
            folderId: widget.folderId,
            messageId: widget.messageId,
            actions: actions,
            current: current,
            loadCached: widget.loadCachedInvitation,
            isCurrent: () =>
                mounted && identical(source, _detail) && current.value,
          ),
        ),
      );
    } finally {
      current.value = false;
      if (identical(_invitationCurrent, current)) _invitationCurrent = null;
      current.dispose();
      if (mounted) setState(() => _showingInvitation = false);
    }
  }

  Future<void> _organize(MessageDetail detail) async {
    final directory = widget.profileDirectory;
    final actions = widget.actions;
    if (_mailBusy || directory == null || actions == null) return;
    final source = _detail;
    bool current() => mounted && identical(source, _detail);
    setState(() => _organizing = true);
    try {
      await Navigator.of(context).push<void>(
        CupertinoPageRoute(
          builder: (_) => MessageToolsPage(
            directory: directory,
            actions: actions,
            accountId: widget.accountId,
            folderId: widget.folderId,
            messageId: widget.messageId,
            sender: detail.fromAddress,
            isCurrent: current,
          ),
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _organizing = false;
          if (current()) _detail = _load();
        });
      }
    }
  }

  /// 在详情页里直接打开摘要／翻译面板，不再跳转到独立页面。
  void _openAssistant({required bool summarize, String? text}) {
    final actions = widget.actions;
    final directory = widget.profileDirectory;
    if (actions == null || directory == null || _mailBusy) return;
    setState(
      () => _assistant = _ReaderAssistantRequest(
        summarize: summarize,
        text: text,
        generation: ++_assistantGeneration,
      ),
    );
  }

  void _openSelectionAssistant(String text) {
    _openAssistant(summarize: false, text: text);
  }

  Future<void> _translateSelectionOrMessage() async {
    if (_mailBusy) return;
    final translated =
        await _bodyKey.currentState?.translateCurrentSelection() ?? false;
    if (!translated && mounted) {
      _openAssistant(summarize: false);
    }
  }

  Widget? _assistantPanel() {
    final request = _assistant;
    final actions = widget.actions;
    final directory = widget.profileDirectory;
    if (request == null || actions == null || directory == null) return null;
    final source = _detail;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
      child: _ReaderAssistantPanel(
        key: ValueKey('reader-assistant-${request.generation}'),
        directory: directory,
        actions: actions,
        accountId: widget.accountId,
        folderId: widget.folderId,
        messageId: widget.messageId,
        summarize: request.summarize,
        text: request.text,
        isCurrent: () => mounted && identical(_detail, source),
        onClose: () {
          if (mounted) setState(() => _assistant = null);
        },
      ),
    );
  }

  Future<void> _showPrivacy(MessageDetail detail) async {
    if (_showingPrivacy) return;
    _showingPrivacy = true;
    final source = _detail;
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    try {
      final allow = await showCupertinoDialog<bool>(
        context: context,
        barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
        builder: (context) => CupertinoAlertDialog(
          title: Text(chinese ? '隐私保护' : 'Privacy protection'),
          content: Column(
            children: [
              Text(
                chinese
                    ? '内容过滤：${detail.imagesBlocked} 张图片 · ${detail.trackersBlocked.length} 个追踪器'
                    : 'Content filter: ${detail.imagesBlocked} images · ${detail.trackersBlocked.length} trackers',
              ),
              const SizedBox(height: 8),
              Text(
                _imagesAllowed(detail)
                    ? (chinese
                          ? '已允许本次阅读加载远程图片。脚本及其他外部资源仍被禁用。'
                          : 'Remote images are allowed by your sender policy or reading choice. Scripts and other external resources remain disabled.')
                    : (chinese
                          ? '远程图片默认被拦截，包括受信任发件人的图片。加载图片可能会向发件人透露 IP 地址和阅读时间；现有发件人信任规则仍适用。此选择不会保存。'
                          : 'Remote images are blocked by default, including images from trusted senders. Loading them may reveal your IP address and reading time to the sender. Existing sender-trust rules still apply. This choice is not saved.'),
              ),
              for (final tracker in detail.trackersBlocked)
                Text('${tracker.domain} · ${tracker.trackerType}'),
            ],
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context),
              child: Text(chinese ? '完成' : 'Done'),
            ),
            if (WebViewPlatform.instance != null)
              CupertinoDialogAction(
                key: const ValueKey('toggle-message-images'),
                onPressed: () =>
                    Navigator.pop(context, !_imagesAllowed(detail)),
                child: Text(
                  _imagesAllowed(detail)
                      ? (chinese ? '拦截远程图片' : 'Block remote images')
                      : (chinese ? '仅本次加载图片' : 'Load images once'),
                ),
              ),
          ],
        ),
      );
      if (allow == null || !mounted || !identical(source, _detail)) return;
      setState(() {
        _allowRemoteImages = allow;
        _blockRemoteImages = !allow;
        _detail = _load();
      });
    } finally {
      _showingPrivacy = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    final source = _detail;
    return FutureBuilder<MessageDetail?>(
      future: source,
      builder: (context, snapshot) => Actions(
        actions: {
          if (desktopCommandsSupported)
            DismissIntent: CallbackAction<DismissIntent>(
              onInvoke: (_) {
                if (mounted && desktopShortcutContextAllowed(context)) {
                  unawaited(Navigator.of(context).maybePop());
                }
                return null;
              },
            ),
        },
        child: Focus(
          focusNode: _readerFocusNode,
          autofocus: desktopCommandsSupported,
          onKeyEvent: (_, event) => _readerKey(event, snapshot, source),
          child: CupertinoPageScaffold(
            navigationBar: CupertinoNavigationBar(
              leading: widget.embedded
                  ? CupertinoButton(
                      padding: EdgeInsets.zero,
                      onPressed: widget.onClose,
                      child: Semantics(
                        label: chinese ? '关闭' : 'Close',
                        child: Icon(
                          CupertinoIcons.xmark,
                          size: 18,
                          color: CupertinoColors.label.resolveFrom(context),
                        ),
                      ),
                    )
                  : null,
              middle: Text(chinese ? '邮件' : 'Message'),
              previousPageTitle: chinese ? '收件箱' : 'Inbox',
              trailing: WebViewPlatform.instance == null
                  ? null
                  : CupertinoButton(
                      key: const ValueKey('message-reading-theme'),
                      padding: EdgeInsets.zero,
                      onPressed: widget.readingThemePreferences?.busy == true
                          ? null
                          : _showReadingTheme,
                      child: Semantics(
                        label:
                            '${chinese ? '阅读样式' : 'Reading appearance'}: ${_readingTheme.label(chinese)}',
                        child: const Icon(CupertinoIcons.textformat),
                      ),
                    ),
            ),
            child: SafeArea(child: _readerContent(context, snapshot, chinese)),
          ),
        ),
      ),
    );
  }

  Widget _readerContent(
    BuildContext context,
    AsyncSnapshot<MessageDetail?> snapshot,
    bool chinese,
  ) {
    // Background refreshes (mail-change notifications reload the
    // detail) keep the current message on screen: the spinner and
    // the error page are only for a first load with nothing to show.
    final snapshotDetail = snapshot.data;
    if (snapshotDetail != null) _lastDetail = snapshotDetail;
    final detail =
        snapshotDetail ??
        (snapshot.connectionState != ConnectionState.done || snapshot.hasError
            ? (_retainOnRefresh ? _lastDetail : null)
            : null);
    if (detail == null &&
        snapshot.connectionState != ConnectionState.done &&
        !snapshot.hasError) {
      return Center(
        child: Semantics(
          label: chinese ? '正在读取邮件' : 'Loading message',
          child: CupertinoActivityIndicator(
            animating: ModalRoute.isCurrentOf(context) ?? true,
          ),
        ),
      );
    }
    if (!snapshot.hasError &&
        detail == null &&
        (_archiveQueued || _deleteQueued || _moveQueued)) {
      final source = _detail;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(source, _detail)) {
          if (widget.embedded) {
            widget.onClose?.call();
          } else if (ModalRoute.of(context)?.isCurrent == true) {
            Navigator.of(context).maybePop();
          }
        }
      });
    }
    if (detail == null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                snapshot.hasError
                    ? (chinese ? '无法读取邮件' : 'Message unavailable')
                    : (chinese ? '邮件已不可用' : 'Message no longer available'),
                textAlign: TextAlign.center,
                style: CupertinoTheme.of(context).textTheme.navTitleTextStyle,
              ),
              const SizedBox(height: 8),
              Text(
                chinese ? '邮件可能已移动或删除，或资料库暂时无法访问。请返回邮箱刷新，或重试。' : 'The message may have moved or been deleted, or the profile may be inaccessible. Return to refresh the mailbox, or retry.',
                textAlign: TextAlign.center,
              ),
              CupertinoButton(
                onPressed: () => setState(() {
                  _retainOnRefresh = false;
                  _detail = _load();
                }),
                child: Text(chinese ? '重试' : 'Retry'),
              ),
            ],
          ),
        ),
      );
    }
    final console = _readingTheme == MessageReadingTheme.console;
    final invitationSource = _detail;
    final invitation =
        widget.profileDirectory != null &&
            detail.attachments.any((attachment) {
              final mime = attachment.mimeType.toLowerCase();
              return mime.startsWith('text/calendar') ||
                  mime.startsWith('application/ics') ||
                  attachment.filename.toLowerCase().endsWith('.ics');
            })
        ? MeetingInvitationCard(
            key: ValueKey(invitationSource),
            directory: widget.profileDirectory!,
            accountId: widget.accountId,
            folderId: widget.folderId,
            messageId: widget.messageId,
            loadCached: widget.loadCachedInvitation,
            isCurrent: () => mounted && identical(invitationSource, _detail),
            onDetails: widget.actions == null || _mailBusy
                ? null
                : _showInvitation,
          )
        : null;
    final controls = _MessageControls(
      key: _controlsKey,
      detail: detail,
      chinese: chinese,
      saveAttachment: widget.saveAttachment,
      loadAttachmentBytes: widget.loadAttachmentBytes,
      shareAttachment: widget.shareAttachment,
      openAttachment: widget.openAttachment,
      allowRemoteImages: _imagesAllowed(detail),
      organize: widget.profileDirectory == null || widget.actions == null
          ? null
          : () => _organize(detail),
      showPrivacy: () => _showPrivacy(detail),
      invitation:
          widget.profileDirectory == null || widget.actions == null || _mailBusy
          ? null
          : _showInvitation,
      readingThemePreferences: widget.readingThemePreferences,
      addToBoard: widget.updateBoardCard == null || widget.folderId == null
          ? null
          : _addToBoard,
      editBoardNote:
          widget.boardProfileDirectory == null ||
              widget.boardActions == null ||
              widget.folderId == null ||
              widget.folderId!.trim().isEmpty
          ? null
          : () => _editBoardNote(detail),
      boardBusy: _mailBusy,
      boardStatus: _boardError
          ? (chinese
                ? '无法更新看板。请检查资料库权限后重试。'
                : 'Could not update the board. Check profile access and retry.')
          : _boardSaved
          ? (chinese ? '看板已更新。' : 'Board updated.')
          : null,
    );
    final body = MessageHtmlView(
      key: _bodyKey,
      sanitizedHtml: detail.bodyHtml,
      allowRemoteImages: _imagesAllowed(detail),
      readingTheme: _readingTheme,
      onOpenMailto: widget.onMailto == null ? null : _composeMailto,
      onTranslateSelection:
          widget.actions != null && widget.profileDirectory != null
          ? _openSelectionAssistant
          : null,
      // 正文按内容撑高，滚动的是整个阅读页而不是 WebView 内部。
      expandToContent: true,
    );
    Widget header(MessageHeaderSection section) => MessageHeader(
      detail: detail,
      chinese: chinese,
      readingTheme: _readingTheme,
      recipientsExpanded: _recipientsExpanded,
      onToggleRecipients: () => setState(() {
        _recipientsExpanded = !_recipientsExpanded;
      }),
      onShowAddresses: _showAddresses,
      addressActionStatus: switch (_addressCopied) {
        true => chinese ? '地址已复制' : 'Address copied',
        false =>
          chinese
              ? '无法复制地址。请点按地址重试。'
              : 'Could not copy address. Tap the address to retry.',
        null => null,
      },
      section: section,
    );
    final reader = Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: console ? 1280 : 860),
        child: LayoutBuilder(
          builder: (context, constraints) {
            if (console &&
                constraints.maxWidth >= 1000 &&
                MediaQuery.textScalerOf(context).scale(17) <= 25.5) {
              // 头部、详情侧栏与正文共用一个滚动视图：正文按内容撑高，
              // 滚动条属于整页而不是 WebView 内部。
              return SingleChildScrollView(
                primary: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    header(MessageHeaderSection.subject),
                    ?_assistantPanel(),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          key: const ValueKey('message-details-rail'),
                          width: 320,
                          child: Column(
                            children: [
                              header(MessageHeaderSection.identity),
                              ?invitation,
                              controls,
                            ],
                          ),
                        ),
                        Expanded(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              border: Border(
                                left: BorderSide(
                                  color: CupertinoColors.separator.resolveFrom(
                                    context,
                                  ),
                                  width: 0.5,
                                ),
                              ),
                            ),
                            child: body,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            }
            return CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: Column(
                    children: [
                      header(MessageHeaderSection.complete),
                      // 窄屏不重复顶部图标条：回复在底部回复行，
                      // 星标/归档/删除/移动在底部标志栏，看板与会议在控件行。
                      if (!PebbleDensity.isCompact(context))
                        _actionToolbar(detail, chinese),
                      ?invitation,
                      controls,
                      ?_assistantPanel(),
                    ],
                  ),
                ),
                // 正文按内容撑高，整页一起滚（原来这里填满剩余高度，
                // 滚动条落在 WebView 内部）。
                SliverToBoxAdapter(child: body),
              ],
            );
          },
        ),
      ),
    );
    final isRead = _flagState?.isRead ?? detail.isRead;
    final isStarred = _flagState?.isStarred ?? detail.isStarred;
    final pending =
        _waitingForFlags &&
        ((_desiredRead != null && isRead != _desiredRead) ||
            (_desiredStar != null && isStarred != _desiredStar));
    final content = Column(
      children: [
        Expanded(child: reader),
        if (widget.onCompose != null ||
            (widget.actions != null && widget.profileDirectory != null))
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: Wrap(
              alignment: WrapAlignment.center,
              spacing: 8,
              runSpacing: 8,
              children: [
                if (widget.onCompose != null)
                  for (final intent in ReplyIntent.values)
                    _detailChip(
                      icon: switch (intent) {
                        ReplyIntent.reply => CupertinoIcons.reply,
                        ReplyIntent.replyAll => CupertinoIcons.reply_all,
                        ReplyIntent.forward =>
                          CupertinoIcons.arrowshape_turn_up_right,
                      },
                      label: switch (intent) {
                        ReplyIntent.reply => chinese ? '回复' : 'Reply',
                        ReplyIntent.replyAll => chinese ? '回复全部' : 'Reply all',
                        ReplyIntent.forward => chinese ? '转发' : 'Forward',
                      },
                      onPressed: _mailBusy || _composing
                          ? null
                          : () => _compose(intent),
                    ),
                if (widget.actions != null && widget.profileDirectory != null)
                  _detailChip(
                    key: const ValueKey('reader-assistant-summarize'),
                    icon: CupertinoIcons.sparkles,
                    label: chinese ? 'AI 摘要' : 'AI summary',
                    onPressed: _mailBusy
                        ? null
                        : () => _openAssistant(summarize: true),
                  ),
                if (widget.actions != null && widget.profileDirectory != null)
                  _detailChip(
                    key: const ValueKey('reader-assistant-translate'),
                    icon: CupertinoIcons.globe,
                    label: chinese ? '翻译' : 'Translate',
                    onPressed: _mailBusy
                        ? null
                        : () => unawaited(_translateSelectionOrMessage()),
                  ),
              ],
            ),
          ),
        MessageFlagActions(
          isRead: isRead,
          isStarred: isStarred,
          isArchived: detail.isArchived,
          isTrashed: detail.isTrashed,
          busy: _flagBusy || _archiveBusy,
          archiveBusy: _archiveBusy || _archiveQueued,
          deleteBusy: _deleteBusy || _deleteQueued,
          moveBusy: _moveBusy || _moveQueued,
          boardBusy: _boardBusy,
          onMove: _move,
          onRead: () => _changeFlags(detail, isRead: !isRead),
          onStar: () => _changeFlags(detail, isStarred: !isStarred),
          onArchive: _archiveOrRestore,
          onDelete: () => _deleteOrRestore(detail),
          onDeletePermanently: () =>
              _deleteOrRestore(detail, permanently: true),
          status: _moveError
              ? (chinese
                    ? '无法移动。请检查资料库权限及账户连接后重试。'
                    : 'Could not move. Check profile access and the account connection, then retry.')
              : _moveQueued
              ? (chinese
                    ? '移动已排队；邮箱连接恢复后会自动重试。'
                    : 'Move is queued and will retry when the account is reachable.')
              : _deleteError
              ? (chinese
                    ? '无法删除或恢复。请检查资料库权限及账户连接后重试。'
                    : 'Could not delete or restore. Check profile access and the account connection, then retry.')
              : _deleteQueued
              ? (chinese
                    ? '删除或恢复已排队；邮箱连接恢复后会自动重试。'
                    : 'Delete or restore is queued and will retry when the account is reachable.')
              : _archiveError
              ? (chinese
                    ? '无法归档或恢复。请检查资料库权限及账户连接后重试。'
                    : 'Could not archive or restore. Check profile access and the account connection, then retry.')
              : _archiveQueued
              ? (chinese
                    ? '归档或恢复已排队；邮箱连接恢复后会自动重试。'
                    : 'Archive or restore is queued and will retry when the account is reachable.')
              : _flagError
              ? (chinese
                    ? '无法更改。请关闭旧客户端，检查资料库权限及账户连接后重试。'
                    : 'Change unavailable. Close the other client, check profile access and the account connection, then retry.')
              : !_flagTouched
              ? null
              : pending
              ? (chinese
                    ? '更改已排队，尚未同步。可在设置中查看待处理状态。'
                    : 'Change queued and not yet synced. Check pending status in Settings.')
              : (chinese ? '更改已保存。' : 'Change saved.'),
        ),
      ],
    );
    return console
        ? CupertinoTheme(
            data: CupertinoTheme.of(context).copyWith(
              brightness: Brightness.dark,
              primaryColor: const Color(0xff5aa9ff),
              scaffoldBackgroundColor: const Color(0xff0f1115),
            ),
            child: ColoredBox(
              color: const Color(0xff0f1115),
              child: DefaultTextStyle.merge(
                style: const TextStyle(color: Color(0xffeef2f7)),
                child: content,
              ),
            ),
          )
        : content;
  }
}

/// Neutral pill chip used for the reader's bottom action rows and the
/// controls row: hover-coloured fill, 14px icon, 13px label-coloured text.
/// Accent is reserved for primary actions elsewhere.
extension on _MessageDetailPageState {
  Widget _detailChip({
    Key? key,
    required IconData icon,
    required String label,
    required VoidCallback? onPressed,
  }) {
    final foreground = PebbleColors.text.resolveFrom(context);
    return CupertinoButton(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      minimumSize: Size.square(PebbleTouch.target),
      color:PebbleColors.sunken.resolveFrom(context),
      borderRadius: BorderRadius.circular(PebbleRadius.control),
      onPressed: onPressed,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: PebbleTouch.enabled?17:14, color: foreground),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: PebbleTouch.enabled?15:PebbleType.body, color: foreground),
            ),
          ),
        ],
      ),
    );
  }
}

/// Single-row icon action toolbar under the message header, restoring the
/// legacy UI's MessageActionToolbar order and metrics (UI_PARITY_AUDIT.md
/// §2.4): reply, reply all, forward, star, archive, restore (when trashed),
/// delete, meeting diagnostics, board. The text reply row and the bottom
/// flag bar remain for compatibility.
extension on _MessageDetailPageState {
  Widget _actionToolbar(MessageDetail detail, bool chinese) {
    final isStarred = _flagState?.isStarred ?? detail.isStarred;
    final composeBusy = _mailBusy || _composing;
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    Widget button({
      required IconData icon,
      required String label,
      required VoidCallback? onPressed,
      Color? color,
    }) {
      return CupertinoButton(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        minimumSize: Size.square(PebbleTouch.target),
        borderRadius: BorderRadius.circular(PebbleRadius.control),
        onPressed: onPressed,
        child: Icon(
          icon,
          size: 18,
          color: color ?? secondary,
          semanticLabel: label,
        ),
      );
    }

    Widget divider() => Container(
      width: 1,
      height: 16,
      margin: const EdgeInsets.symmetric(horizontal: 6),
      color: PebbleColors.border.resolveFrom(context),
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 0),
      child: Wrap(crossAxisAlignment:WrapCrossAlignment.center,
        children: [
          if (widget.onCompose != null) ...[
            button(
              icon: CupertinoIcons.reply,
              label: chinese ? '回复' : 'Reply',
              onPressed: composeBusy ? null : () => _compose(ReplyIntent.reply),
            ),
            button(
              icon: CupertinoIcons.reply_all,
              label: chinese ? '回复全部' : 'Reply all',
              onPressed: composeBusy
                  ? null
                  : () => _compose(ReplyIntent.replyAll),
            ),
            button(
              icon: CupertinoIcons.arrowshape_turn_up_right,
              label: chinese ? '转发' : 'Forward',
              onPressed: composeBusy
                  ? null
                  : () => _compose(ReplyIntent.forward),
            ),
            divider(),
          ],
          button(
            icon: isStarred ? CupertinoIcons.star_fill : CupertinoIcons.star,
            label: chinese ? '星标' : 'Star',
            color: isStarred ? PebbleColors.star : null,
            onPressed: _flagBusy
                ? null
                : () => _changeFlags(detail, isStarred: !isStarred),
          ),
          button(
            icon: CupertinoIcons.archivebox,
            label: detail.isArchived
                ? (chinese ? '取消归档' : 'Unarchive')
                : (chinese ? '归档' : 'Archive'),
            onPressed: (_archiveBusy || _archiveQueued)
                ? null
                : _archiveOrRestore,
          ),
          if (detail.isTrashed)
            button(
              icon: CupertinoIcons.arrow_counterclockwise,
              label: chinese ? '恢复' : 'Restore',
              onPressed: (_deleteBusy || _deleteQueued)
                  ? null
                  : () => _deleteOrRestore(detail),
            ),
          button(
            icon: CupertinoIcons.trash,
            label: chinese ? '删除' : 'Delete',
            onPressed: (_deleteBusy || _deleteQueued)
                ? null
                : () => _deleteOrRestore(detail),
          ),
          if (widget.profileDirectory != null && widget.actions != null)
            divider(),
          if (widget.profileDirectory != null && widget.actions != null)
            button(
              icon: CupertinoIcons.calendar,
              label: chinese ? '会议诊断' : 'Meeting',
              onPressed: _mailBusy ? null : _showInvitation,
            ),
          if (widget.updateBoardCard != null && widget.folderId != null)
            button(
              icon: CupertinoIcons.square_grid_2x2,
              label: chinese ? '看板' : 'Board',
              onPressed: _mailBusy ? null : _addToBoard,
            ),
        ],
      ),
    );
  }
}

/// Keep secondary actions visually quieter than the reply controls.
Widget _controlsChip(
  BuildContext context, {
  Key? key,
  required IconData icon,
  required String label,
  required VoidCallback? onPressed,
}) {
  final foreground = PebbleColors.text.resolveFrom(context);
  return CupertinoButton(
    key: key,
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    minimumSize: Size(0, PebbleTouch.target),
    borderRadius: BorderRadius.circular(PebbleRadius.control),
    onPressed: onPressed,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: foreground),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: PebbleType.body, color: foreground),
          ),
        ),
      ],
    ),
  );
}

class _MessageControls extends StatelessWidget {
  const _MessageControls({
    super.key,
    required this.detail,
    required this.chinese,
    required this.saveAttachment,
    required this.loadAttachmentBytes,
    required this.shareAttachment,
    required this.openAttachment,
    required this.allowRemoteImages,
    required this.showPrivacy,
    this.readingThemePreferences,
    this.addToBoard,
    this.editBoardNote,
    this.boardBusy = false,
    this.boardStatus,
    this.organize,
    this.invitation,
  });

  final MessageDetail detail;
  final bool chinese;
  final ExportAttachment saveAttachment;
  final ExportAttachment shareAttachment;
  final ExportAttachment openAttachment;
  final LoadAttachmentBytes loadAttachmentBytes;
  final bool allowRemoteImages;
  final VoidCallback showPrivacy;
  final ReadingThemePreferences? readingThemePreferences;
  final VoidCallback? addToBoard;
  final VoidCallback? editBoardNote;
  final bool boardBusy;
  final String? boardStatus;
  final VoidCallback? organize;
  final VoidCallback? invitation;

  @override
  Widget build(BuildContext context) {
    final preferences = readingThemePreferences;
    final preferenceStatus = preferences?.status;
    final preferenceMessage = switch (preferenceStatus) {
      ReadingThemePreferenceStatus.loading =>
        chinese ? '正在读取保存的阅读样式…' : 'Loading saved appearance…',
      ReadingThemePreferenceStatus.saving =>
        chinese ? '正在保存阅读样式…' : 'Saving appearance…',
      ReadingThemePreferenceStatus.saved =>
        chinese ? '已为当前资料库保存阅读样式。' : 'Appearance saved for this profile.',
      ReadingThemePreferenceStatus.loadError =>
        chinese
            ? '无法读取保存的阅读样式。当前选择仅用于本次阅读。'
            : 'Saved appearance unavailable. This choice is temporary.',
      ReadingThemePreferenceStatus.saveError =>
        chinese
            ? '无法保存阅读样式。当前选择仅用于本次阅读。'
            : 'Could not save appearance. This choice is temporary.',
      _ => null,
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (preferenceMessage != null) ...[
            Semantics(
              liveRegion: true,
              child: Text(
                preferenceMessage,
                key: const ValueKey('reading-theme-status'),
              ),
            ),
            if (preferenceStatus == ReadingThemePreferenceStatus.loadError ||
                preferenceStatus == ReadingThemePreferenceStatus.saveError)
              _controlsChip(
                context,
                key: const ValueKey('retry-reading-theme'),
                icon: CupertinoIcons.arrow_clockwise,
                label: chinese ? '重试阅读样式偏好' : 'Retry appearance preference',
                onPressed: preferences!.retry,
              )
            else
              const SizedBox(height: 8),
          ],
          Text(
            chinese ? '远程图片需单独允许；网页链接需确认后在外部打开。' : 'Remote images need permission; web links open externally after confirmation.',
            style: TextStyle(
              color: PebbleColors.textSecondary.resolveFrom(context),
              fontSize: PebbleType.snippet,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _controlsChip(
                context,
                key: const ValueKey('message-privacy'),
                icon: CupertinoIcons.eye_slash,
                label: allowRemoteImages
                    ? (chinese
                          ? '已允许本次阅读加载图片'
                          : 'Images allowed for this reading')
                    : chinese
                    ? '远程图片已拦截 · 隐私详情'
                    : 'Remote images blocked · Privacy details',
                onPressed: showPrivacy,
              ),
              if (organize != null)
                _controlsChip(
                  context,
                  key: const ValueKey('message-organize'),
                  icon: CupertinoIcons.tag,
                  label: chinese
                      ? '标签、稍后提醒与发件人信任'
                      : 'Labels, reminders and sender trust',
                  onPressed: boardBusy ? null : organize,
                ),
              if (addToBoard != null)
                _controlsChip(
                  context,
                  key: const ValueKey('message-add-to-board'),
                  icon: CupertinoIcons.square_grid_2x2,
                  label: boardBusy
                      ? (chinese ? '正在更新看板…' : 'Updating board…')
                      : (chinese ? '添加到看板' : 'Add to board'),
                  onPressed: boardBusy ? null : addToBoard,
                ),
              if (editBoardNote != null)
                _controlsChip(
                  context,
                  key: const ValueKey('message-edit-board-note'),
                  icon: CupertinoIcons.pencil,
                  label: chinese ? '编辑看板备注' : 'Edit board note',
                  onPressed: boardBusy ? null : editBoardNote,
                ),
              if (invitation != null)
                _controlsChip(
                  context,
                  key: const ValueKey('show-meeting-invitation'),
                  icon: CupertinoIcons.calendar,
                  label: chinese ? '会议邀请' : 'Meeting invitation',
                  onPressed: invitation,
                ),
            ],
          ),
          if ((addToBoard != null || editBoardNote != null) &&
              boardStatus != null) ...[
            const SizedBox(height: 8),
            Semantics(
              liveRegion: true,
              child: Text(
                boardStatus!,
                key: const ValueKey('message-board-status'),
              ),
            ),
          ],
          if (detail.attachments.isNotEmpty) ...[
            const SizedBox(height: 12),
            MessageAttachments(
              detail: detail,
              chinese: chinese,
              saveAttachment: saveAttachment,
              loadAttachmentBytes: loadAttachmentBytes,
              shareAttachment: shareAttachment,
              openAttachment: openAttachment,
              canSave: supportsAttachmentSave,
              canShare: supportsAttachmentShare,
              canOpen: supportsAttachmentOpen,
            ),
          ],
          const SizedBox(height: 16),
          Container(
            height: 0.5,
            color: CupertinoColors.separator.resolveFrom(context),
          ),
        ],
      ),
    );
  }
}

/// 一次摘要／翻译请求（详情页内联面板，2026-12-08）。
class _ReaderAssistantRequest {
  const _ReaderAssistantRequest({
    required this.summarize,
    required this.generation,
    this.text,
  });

  final bool summarize;

  /// 选区文本；为 null 时处理整封邮件。
  final String? text;

  /// 每次打开自增，用作面板的 key，保证重开时重新执行。
  final int generation;
}

/// 详情页里的 AI 摘要／翻译面板。
///
/// 以前点「AI 摘要」或「翻译」会跳到一个独立页面，正文被整个顶掉；
/// 现在结果直接显示在邮件正文上方，可复制、可重试、可关闭。
class _ReaderAssistantPanel extends StatefulWidget {
  const _ReaderAssistantPanel({
    super.key,
    required this.directory,
    required this.actions,
    required this.accountId,
    required this.folderId,
    required this.messageId,
    required this.summarize,
    required this.text,
    required this.isCurrent,
    required this.onClose,
  });

  final String directory;
  final ProfileMailActions actions;
  final String accountId;
  final String? folderId;
  final String messageId;
  final bool summarize;
  final String? text;
  final bool Function() isCurrent;
  final VoidCallback onClose;

  @override
  State<_ReaderAssistantPanel> createState() => _ReaderAssistantPanelState();
}

class _ReaderAssistantPanelState extends State<_ReaderAssistantPanel> {
  final _preferences = ReaderLanguagePreferences();

  var _targetLang = 'zh';
  var _languageChosen = false;
  var _busy = false;
  var _bilingual = true;
  var _copied = false;
  String? _error;
  AssistantResult? _result;

  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current => mounted && widget.isCurrent();
  bool get _reader => widget.text == null;

  /// 只有摘要能用「原文」；翻译必须给一个具体的目标语言。
  List<(String, String, String)> get _languageOptions =>
      widget.summarize ? readerSummaryLanguageOptions : readerLanguageOptions;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await _restoreLanguage();
      if (mounted) unawaited(_run());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 设置里没选过时，默认用与界面相反的语言，避免「中文界面翻译成中文」。
    // 不能在 initState 里读 Localizations（那时还不能建立依赖）。
    if (_languageChosen) return;
    _languageChosen = true;
    _targetLang = _zh ? 'en' : 'zh';
  }

  /// 语言在「设置 › AI 助手设置 / 翻译服务设置」里配；这里只读取。
  /// 没配过或存的值已不在选项里就用默认值。
  Future<void> _restoreLanguage() async {
    final stored = await _preferences.load(summarize: widget.summarize);
    if (!mounted || stored == null) return;
    if (!_languageOptions.any((option) => option.$1 == stored)) return;
    setState(() => _targetLang = stored);
  }

  Future<void> _run() async {
    if (_busy || !_current) return;
    setState(() {
      _busy = true;
      _error = null;
      _copied = false;
    });
    try {
      // 点一下就直接执行：不再弹「发送到所选服务？」或「允许编辑资料库？」。
      // 只在需要时静默取得资料库授权；失败才在面板里报错。
      if (!widget.actions.authorized) {
        final granted = await widget.actions.authorize(
          expectedDirectory: widget.directory,
        );
        if (!granted || !_current) {
          setState(
            () => _error = _zh
                ? '无法打开资料库，请关闭正在使用同一资料库的其他客户端后重试。'
                : 'The profile could not be opened. Close other clients using it, then retry.',
          );
          return;
        }
      }
      final settings = await widget.actions.intelligenceSettings(
        directory: widget.directory,
        isCurrent: () => _current,
      );
      if (!_current) return;
      final usesTranslate = _reader
          ? !widget.summarize
          : settings.ai?.enabled != true;
      final config = usesTranslate ? settings.translate : settings.ai;
      if (config == null || !config.enabled) {
        throw StateError('Service unavailable');
      }
      final result = _reader
          ? await widget.actions.readerIntelligence(
              directory: widget.directory,
              accountId: widget.accountId,
              folderId: widget.folderId,
              messageId: widget.messageId,
              summarize: widget.summarize,
              targetLang: _targetLang,
              isCurrent: () => _current,
            )
          : await widget.actions.assistCompose(
              directory: widget.directory,
              accountId: widget.accountId,
              request: ComposeAssistantRequest(
                action: AssistantAction.translate,
                text: widget.text!,
                fromLang: 'auto',
                toLang: _targetLang,
                tone: AssistantTone.neutral,
                length: AssistantLength.medium,
              ),
              isCurrent: () => _current,
            );
      if (_current) setState(() => _result = result);
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh
              ? '操作未完成。请在「设置 › AI / 翻译」里启用服务后重试。'
              : 'The action did not finish. Enable a service in Settings › AI / Translate, then retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copy() async {
    final text = _result?.text;
    if (text == null || text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) setState(() => _copied = true);
  }

  @override
  Widget build(BuildContext context) {
    final ink = PebbleColors.text.resolveFrom(context);
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final tertiary = PebbleColors.textTertiary.resolveFrom(context);
    final hair = PebbleColors.border.resolveFrom(context);
    final result = _result;
    final title = widget.summarize
        ? (_zh ? 'AI 摘要' : 'AI summary')
        : (_zh ? '翻译' : 'Translation');
    return Container(
      decoration: BoxDecoration(
        color: PebbleColors.card.resolveFrom(context),
        border: Border.all(color: hair),
        borderRadius: BorderRadius.circular(PebbleRadius.card),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 标题行
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
            child: Row(
              children: [
                Icon(
                  widget.summarize
                      ? CupertinoIcons.sparkles
                      : CupertinoIcons.globe,
                  size: 16,
                  color: PebbleColors.accent,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: ink,
                    ),
                  ),
                ),
                // 语言在设置里配；这里只显示当前用的哪种，不在阅读中临时改。
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: Text(
                    readerLanguageName(_targetLang, chinese: _zh),
                    key: const ValueKey('reader-assistant-language'),
                    style: TextStyle(fontSize: 12, color: secondary),
                  ),
                ),
                if (_busy)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: CupertinoActivityIndicator(
                      // 确认弹层盖住时暂停，避免动画永不静止。
                      animating: ModalRoute.isCurrentOf(context) ?? true,
                    ),
                  ),
                CupertinoButton(
                  key: const ValueKey('reader-assistant-close'),
                  padding: const EdgeInsets.all(6),
                  minimumSize: const Size(0, 0),
                  onPressed: _busy ? null : widget.onClose,
                  child: Icon(
                    CupertinoIcons.xmark,
                    size: 15,
                    color: tertiary,
                    semanticLabel: _zh ? '关闭' : 'Close',
                  ),
                ),
              ],
            ),
          ),
          Container(height: 0.5, color: hair),
          // 结果区
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: _error != null
                ? Text(
                    _error!,
                    style: TextStyle(
                      fontSize: 14,
                      height: 1.5,
                      color: PebbleColors.danger,
                    ),
                  )
                : result == null
                ? Text(
                    _busy
                        ? (_zh ? '正在生成…' : 'Working…')
                        : (_zh ? '尚未生成结果。' : 'No result yet.'),
                    style: TextStyle(fontSize: 14, color: secondary),
                  )
                : _bilingual && result.segments.isNotEmpty
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final segment in result.segments)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                segment.source,
                                style: TextStyle(
                                  fontSize: 13,
                                  height: 1.5,
                                  color: tertiary,
                                ),
                              ),
                              const SizedBox(height: 2),
                              // SelectableText 没有 Cupertino 导出。
                              // ignore: deprecated_member_use
                              SelectableText(
                                segment.target,
                                style: TextStyle(
                                  fontSize: 15,
                                  height: 1.6,
                                  color: ink,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  )
                : // ignore: deprecated_member_use
                  SelectableText(
                    result.text,
                    style: TextStyle(
                      fontSize: 15,
                      height: 1.6,
                      color: ink,
                    ),
                  ),
          ),
          // 操作行
          Container(height: 0.5, color: hair),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              children: [
                CupertinoButton(
                  key: const ValueKey('reader-assistant-retry'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  minimumSize: const Size(0, 0),
                  onPressed: _busy ? null : () => unawaited(_run()),
                  child: Text(
                    _zh ? '重新生成' : 'Regenerate',
                    style: TextStyle(fontSize: 14, color: secondary),
                  ),
                ),
                if (result != null && result.segments.isNotEmpty)
                  CupertinoButton(
                    key: const ValueKey('reader-assistant-bilingual'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    minimumSize: const Size(0, 0),
                    onPressed: _busy
                        ? null
                        : () => setState(() => _bilingual = !_bilingual),
                    child: Text(
                      _bilingual
                          ? (_zh ? '只看译文' : 'Translation only')
                          : (_zh ? '双语对照' : 'Bilingual'),
                      style: TextStyle(fontSize: 14, color: secondary),
                    ),
                  ),
                const Spacer(),
                CupertinoButton(
                  key: const ValueKey('reader-assistant-copy'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  minimumSize: const Size(0, 0),
                  onPressed: result == null || _busy ? null : _copy,
                  child: Text(
                    _copied
                        ? (_zh ? '已复制' : 'Copied')
                        : (_zh ? '复制' : 'Copy'),
                    style: TextStyle(
                      fontSize: 14,
                      color: result == null ? tertiary : PebbleColors.accent,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
