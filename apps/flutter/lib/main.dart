import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'account_colors.dart';
import 'ios_gmail_receive.dart';
import 'sync_mode_preferences.dart';
import 'background_maintenance.dart';
import 'board_page.dart';
import 'background_image_preferences.dart';
import 'contacts_page.dart';
import 'desktop_background_mode.dart';
import 'compose_navigation.dart';
import 'drafts_page.dart';
import 'mailto.dart';
import 'mailto_intake.dart';
import 'push_open_intake.dart';
import 'mailbox_page.dart';
import 'mail_actions.dart';
import 'mail_editing_settings.dart';
import 'mail_search_page.dart';
import 'message_detail_page.dart';
import 'message_contact_sheet.dart';
import 'pebble_empty_state.dart';
import 'pebble_touch.dart';
import 'pebble_tokens.dart';
import 'pebble_toast.dart';
import 'profile_accounts.dart';
import 'reading_theme_preferences.dart';
import 'remote_image_preferences.dart';
import 'ui_theme_preferences.dart';
import 'rust_api.dart';
import 'shell_commands.dart';
import 'shortcut_bindings.dart';
import 'window_state.dart';
import 'window_theme.dart';

final _windowState = WindowStateController(
  profileDirectory: loadProfileDirectory,
);

void main(List<String> arguments) {
  WidgetsFlutterBinding.ensureInitialized();
  registerMaintenanceRunHandler();
  unawaited(pruneExpiredProfileExports());
  unawaited(desktopBackgroundMode.initialize());
  unawaited(_windowState.restore());
  WidgetsBinding.instance.addPostFrameCallback((_) {
    unawaited(
      desktopBackgroundMode.completeStartup(
        showWindow: arguments.any(
          (argument) =>
              Uri.tryParse(argument)?.scheme.toLowerCase() == 'mailto',
        ),
      ),
    );
  });
  runApp(
    PebbleApp(
      shortcutPreferences: ShortcutPreferences(
        namespace: loadProfileStorageNamespace,
      ),
      mailtoIntake: MailtoIntake(initialUrls: arguments),
      pushOpenIntake: Platform.isAndroid || Platform.isIOS
          ? PushOpenIntake()
          : null,
      loadSyncAccounts: loadProfileSyncAccounts,
      loadUnreadCounts: loadProfileUnreadCounts,
      loadMessageLabels: loadProfileMessageLabels,
      backgroundImagePreferences: BackgroundImagePreferences(
        profileDirectory: loadProfileDirectory,
      ),
      readingThemePreferences: ReadingThemePreferences(
        profileDirectory: loadProfileDirectory,
      ),
      uiThemePreferences: UiThemePreferences(),
      remoteImagePreferences: RemoteImagePreferences(
        profileDirectory: loadProfileDirectory,
      ),
    ),
  );
}

class PebbleApp extends StatelessWidget {
  const PebbleApp({
    super.key,
    this.locale,
    this.loadAccounts = loadProfileAccounts,
    this.loadFolders = loadProfileFolders,
    this.loadMessages = loadProfileMessages,
    this.loadStarredMessages = loadProfileStarredMessages,
    this.loadSnoozedMessages = loadProfileSnoozedMessages,
    this.loadMessageDetail = loadProfileMessageDetail,
    this.loadMessageContact = loadProfileMessageContact,
    this.loadContacts = loadProfileContacts,
    this.loadBoard = loadProfileBoard,
    this.searchMessages = searchProfileMessages,
    this.readingThemePreferences,
    this.remoteImagePreferences,
    this.uiThemePreferences,
    this.loadSyncAccounts,
    this.syncActions,
    this.loadUnreadCounts,
    this.mailtoIntake,
    this.pushOpenIntake,
    this.loadMessageLabels,
    this.backgroundImagePreferences,
    this.shortcutPreferences,
  });

  final Locale? locale;
  final Future<List<AccountSummary>> Function() loadAccounts;
  final LoadFolders loadFolders;
  final LoadMessages loadMessages;
  final LoadSavedMessages loadStarredMessages;
  final LoadSavedMessages loadSnoozedMessages;
  final LoadMessageDetail loadMessageDetail;
  final LoadMessageContact loadMessageContact;
  final LoadContacts loadContacts;
  final LoadBoardMessages loadBoard;
  final SearchMessages searchMessages;
  final ReadingThemePreferences? readingThemePreferences;
  final RemoteImagePreferences? remoteImagePreferences;
  final UiThemePreferences? uiThemePreferences;
  final LoadSyncAccounts? loadSyncAccounts;
  final ProfileMailActions? syncActions;
  final LoadMailboxUnreadCounts? loadUnreadCounts;
  final MailtoIntake? mailtoIntake;
  final PushOpenIntake? pushOpenIntake;
  final LoadMessageLabels? loadMessageLabels;
  final BackgroundImagePreferences? backgroundImagePreferences;
  final ShortcutPreferences? shortcutPreferences;

  @override
  Widget build(BuildContext context) {
    final themePreferences = uiThemePreferences;
    if (themePreferences == null) return _buildApp(context);
    return ListenableBuilder(
      listenable: themePreferences,
      builder: (context, _) {
        PebbleColors.palette = themePreferences.palette;
        return _buildApp(context);
      },
    );
  }

  Widget _buildApp(BuildContext context) {
    Widget app() {
      final background = backgroundImagePreferences?.image;
      return CupertinoApp(
        title: 'Pebble',
        debugShowCheckedModeBanner: false,
        locale: uiThemePreferences?.language.locale ?? locale,
        localizationsDelegates: GlobalCupertinoLocalizations.delegates,
        supportedLocales: [Locale('en'), Locale('zh')],
        theme: CupertinoThemeData(
          primaryColor: PebbleColors.accent,
          scaffoldBackgroundColor: background == null
              ? PebbleColors.main
              : const Color(0x00000000),
          barBackgroundColor: PebbleColors.main,
          textTheme: CupertinoTextThemeData(
            textStyle: TextStyle(color: PebbleColors.text, fontSize: PebbleTouch.enabled ? 16 : 14),
            navTitleTextStyle: TextStyle(inherit:false, color:PebbleColors.text,fontWeight:FontWeight.w600,fontSize:PebbleTouch.enabled?17:16),
            navLargeTitleTextStyle: TextStyle(inherit:false, color:PebbleColors.text,fontWeight:FontWeight.w700,fontSize:PebbleTouch.enabled?29:24,letterSpacing:-.5),
            tabLabelTextStyle: TextStyle(color:PebbleColors.textSecondary,fontSize:11,fontWeight:FontWeight.w500),
          ),
        ),
        builder: (context, child) {
          final image = backgroundImagePreferences?.image;
          return WindowThemeSync(
            child: PebbleToastHost(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (image != null)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: Opacity(
                          opacity: image.opacity,
                          child: Image.file(
                            File(image.path),
                            alignment: Alignment.center,
                            fit: switch (image.fit) {
                              BackgroundImageFit.cover => BoxFit.cover,
                              BackgroundImageFit.contain => BoxFit.contain,
                              BackgroundImageFit.repeat => BoxFit.none,
                            },
                            repeat: image.fit == BackgroundImageFit.repeat
                                ? ImageRepeat.repeat
                                : ImageRepeat.noRepeat,
                            errorBuilder: (_, _, _) => const SizedBox.shrink(),
                          ),
                        ),
                      ),
                    ),
                  ?child,
                ],
              ),
            ),
          );
        },
        home: PebbleShell(
          loadAccounts: loadAccounts,
          loadFolders: loadFolders,
          loadMessages: loadMessages,
          loadStarredMessages: loadStarredMessages,
          loadSnoozedMessages: loadSnoozedMessages,
          loadMessageDetail: loadMessageDetail,
          loadMessageContact: loadMessageContact,
          loadContacts: loadContacts,
          loadBoard: loadBoard,
          searchMessages: searchMessages,
          readingThemePreferences: readingThemePreferences,
          remoteImagePreferences: remoteImagePreferences,
          uiThemePreferences: uiThemePreferences,
          loadSyncAccounts: loadSyncAccounts,
          syncActions: syncActions,
          loadUnreadCounts: loadUnreadCounts,
          mailtoIntake: mailtoIntake,
          pushOpenIntake: pushOpenIntake,
          loadMessageLabels: loadMessageLabels,
          backgroundImagePreferences: backgroundImagePreferences,
        ),
      );
    }

    final preferences = backgroundImagePreferences;
    return ShortcutScope(
      preferences: shortcutPreferences,
      child: preferences == null
          ? app()
          : AnimatedBuilder(
              animation: preferences,
              builder: (context, _) => app(),
            ),
    );
  }
}

class _Destination {
  const _Destination(
    this.englishTitle,
    this.chineseTitle,
    this.icon,
    this.selectedIcon,
  );

  final String englishTitle;
  final String chineseTitle;
  final IconData icon;
  final IconData selectedIcon;

  String title(Locale locale) =>
      locale.languageCode == 'zh' ? chineseTitle : englishTitle;
}

const _destinations = <_Destination>[
  _Destination('Inbox', '收件箱', CupertinoIcons.tray, CupertinoIcons.tray_fill),
  _Destination(
    'Board',
    '看板',
    CupertinoIcons.square_grid_2x2,
    CupertinoIcons.square_grid_2x2_fill,
  ),
  _Destination('Search', '搜索', CupertinoIcons.search, CupertinoIcons.search),
  _Destination(
    'Contacts',
    '联系人',
    CupertinoIcons.person_2,
    CupertinoIcons.person_2_fill,
  ),
  _Destination(
    'Settings',
    '设置',
    CupertinoIcons.settings,
    CupertinoIcons.settings_solid,
  ),
];

const _wideLayoutBreakpoint = 900.0;

class PebbleShell extends StatefulWidget {
  const PebbleShell({
    super.key,
    required this.loadAccounts,
    required this.loadFolders,
    required this.loadMessages,
    this.loadStarredMessages = loadProfileStarredMessages,
    this.loadSnoozedMessages = loadProfileSnoozedMessages,
    required this.loadMessageDetail,
    this.loadMessageContact = loadProfileMessageContact,
    this.loadContacts = loadProfileContacts,
    this.loadBoard = loadProfileBoard,
    this.searchMessages = searchProfileMessages,
    this.readingThemePreferences,
    this.remoteImagePreferences,
    this.uiThemePreferences,
    this.loadSyncAccounts,
    this.syncActions,
    this.loadUnreadCounts,
    this.mailtoIntake,
    this.pushOpenIntake,
    this.loadMessageLabels,
    this.backgroundImagePreferences,
  });

  final Future<List<AccountSummary>> Function() loadAccounts;
  final LoadFolders loadFolders;
  final LoadMessages loadMessages;
  final LoadSavedMessages loadStarredMessages;
  final LoadSavedMessages loadSnoozedMessages;
  final LoadMessageDetail loadMessageDetail;
  final LoadMessageContact loadMessageContact;
  final LoadContacts loadContacts;
  final LoadBoardMessages loadBoard;
  final SearchMessages searchMessages;
  final ReadingThemePreferences? readingThemePreferences;
  final RemoteImagePreferences? remoteImagePreferences;
  final UiThemePreferences? uiThemePreferences;
  final LoadSyncAccounts? loadSyncAccounts;
  final ProfileMailActions? syncActions;
  final LoadMailboxUnreadCounts? loadUnreadCounts;
  final MailtoIntake? mailtoIntake;
  final PushOpenIntake? pushOpenIntake;
  final LoadMessageLabels? loadMessageLabels;
  final BackgroundImagePreferences? backgroundImagePreferences;

  @override
  State<PebbleShell> createState() => _PebbleShellState();
}

class _PebbleShellState extends State<PebbleShell> with WidgetsBindingObserver {
  MessagePreview? _readerMessage;
  String? _readerFolderId;
  String? _readerProfileDirectory;
  List<AccountSummary>? _readerAccounts;
  Future<List<AccountSummary>>? _readerAccountSource;
  ProfileMailActions? _readerActions;
  int _readerAccountSelection = 0;
  int _readerSourceTab = 0;
  (String?, String?, MailboxView, int)? _readerScope;
  AdjacentMailboxMessage? _readerAdjacent;
  bool _readerNavigating = false;
  late Future<List<AccountSummary>> _accounts;
  late final _contacts = ContactsController(widget.loadContacts);
  final _tabs = CupertinoTabController();
  int _beforeSettings = 0;
  final _settingsNav = GlobalKey<NavigatorState>();
  final _searchFocus = FocusNode(debugLabel: 'Mail search');
  final _searchSeed = ValueNotifier<String?>(null);
  String? _selectedAccountId;
  String? _selectedFolderId;
  var _view = MailboxView.folders;
  var _mailRevision = 0;
  var _accountRequest = 0;
  var _accountSelection = 0;
  String? _accountDirectory;
  final _manualSyncs = <(String, String)>{};
  bool get _syncing => _manualSyncs.contains((_accountDirectory, _selectedAccountId));
  bool _composing = false;
  bool? _syncSucceeded;
  MailboxSyncEvent? _syncProgress;
  PendingPushOpen? _openingPush;
  var _paletteOpen = false;
  var _commandBusy = false;
  final _sidebarStorage = SharedPreferencesAsync();
  var _sidebarCollapsed = false;
  ProfileMailActions get _actions => widget.syncActions ?? profileMailActions;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _accounts = _loadAccounts();
    _tabs.addListener(_tabChanged);
    if (Platform.isMacOS) _windowState.onOpenSettings = _openSettingsFromMenu;
    FocusManager.instance.addLateKeyEventHandler(_backKey);
    _actions.addListener(_mailChanged);
    widget.mailtoIntake?.addListener(_mailtoChanged);
    widget.mailtoIntake?.start();
    widget.pushOpenIntake?.addListener(_pushOpenChanged);
    if (widget.pushOpenIntake != null) {
      unawaited(widget.pushOpenIntake!.start());
    }
    unawaited(_loadSidebarPreference());
    unawaited(_restoreAuthorizedSession());
    unawaited(_foregroundGmail());
  }

  final _gmailReconnect = <(String,String)>{};
  bool _gmailPassRunning = false;
  bool _gmailRepeat = false;
  int _gmailEpoch = 0;
  bool get _canReceiveNow => mounted && (WidgetsBinding.instance.lifecycleState == null ||
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  Future<void> _foregroundGmail() async {
    if (!Platform.isIOS || !_canReceiveNow || widget.loadSyncAccounts == null) return;
    if (_gmailPassRunning) { _gmailRepeat = true; return; }
    final epoch = _gmailEpoch;
    bool active() => _canReceiveNow && _gmailEpoch == epoch;
    _gmailPassRunning = true;
    var refreshed = false;
    try {
      final records = await _accounts;
      final dir = _accountDirectory;
      if (dir == null || !active() || await SyncModePreferences().load(dir) == RealtimeMode.manual) return;
      for (final account in records) {
        if (account.provider != 'gmail' || account.needsReconnectAfterRestore || !active() || dir != _accountDirectory) continue;
        try {
          if (!await iosGmailReceive.enabled(dir, account.id) || !active()) continue;
          if (_actions.authorized) {
            await _actions.receiveInOpenEditor(dir,account.id);
          } else {
            await iosGmailReceive.receive(dir,account.id,active:()=>active() && _accountDirectory==dir);
          }
          if (active()) {
            refreshed = true;
            setState(() { _gmailReconnect.remove((dir,account.id)); _mailRevision++; });
          }
        } on GmailReceiveFailure catch (e) {
          if(active() && e.reason=='reconnect') setState(()=>_gmailReconnect.add((dir,account.id)));
        } catch (_) { /* No dialog or permission change on network or sign-in failure. */ }
      }
    } catch (_) { /* The optional cache refresh cannot block opening Mail. */ }
    finally {
      _gmailPassRunning = false;
      if (refreshed && active()) unawaited(_actions.refreshBadge(readOnlyDirectory: _accountDirectory));
      final repeat=_gmailRepeat; _gmailRepeat=false;
      if (repeat && epoch != _gmailEpoch && _canReceiveNow) unawaited(_foregroundGmail());
    }
  }

  Future<void> _restoreAuthorizedSession() async {
    try {
      await _actions.authorize(restoreOnly: true, autoStartSync: true);
    } catch (_) {
      // Read-only browsing remains available when restore is declined.
    }
  }

  Future<void> _loadSidebarPreference() async {
    try {
      final collapsed =
          await _sidebarStorage.getBool('pebble-sidebar-collapsed') ?? false;
      if (mounted) setState(() => _sidebarCollapsed = collapsed);
    } catch (_) {
      // The expanded sidebar remains available when storage is not.
    }
  }

  void _toggleSidebar() {
    setState(() => _sidebarCollapsed = !_sidebarCollapsed);
    unawaited(_saveSidebarPreference());
  }

  Future<void> _saveSidebarPreference() async {
    try {
      await _sidebarStorage.setBool(
        'pebble-sidebar-collapsed',
        _sidebarCollapsed,
      );
    } catch (_) {
      // Collapse is cosmetic; the in-memory choice still applies.
    }
  }

  Future<List<AccountSummary>> _loadAccounts() async {
    final request = ++_accountRequest;
    final load = widget.loadSyncAccounts;
    if (load == null) {
      _accountDirectory = null;
      return widget.loadAccounts();
    }
    final result = await load();
    if (mounted &&
        request == _accountRequest &&
        result.directory != _accountDirectory) {
      if (_accountDirectory != null) {
        unawaited(ShortcutScope.read(context)?.reload());
      }
      if (_accountDirectory != null) {
        widget.mailtoIntake?.clear();
        widget.pushOpenIntake?.clear();
      }
      _accountDirectory = result.directory;
      _contacts.sourceChanged();
      _accountSelection++;
      _syncSucceeded = null;
      _syncProgress = null;
    }
    return result.accounts;
  }

  void _mailChanged() {
    if (mounted) {
      setState(() {
        _mailRevision++;
        _accounts = _loadAccounts();
      });
    }
  }

  void _tabChanged() {
    if (_tabs.index != 4) _beforeSettings = _tabs.index;
    setState(() {});
  }

  void _openSettingsFromMenu() {
    if (desktopShortcutContextAllowed(context, allowTextInput: true)) {
      unawaited(_runShellCommand(ShellCommand.settings));
    }
  }

  // Run after editors, shortcut capture, readers and dialogs have had first
  // refusal. A guarded route must receive maybePop, never a forced pop.
  KeyEventResult _backKey(KeyEvent event) {
    if (!mounted ||
        !desktopCommandsSupported ||
        event is! KeyDownEvent ||
        !const SingleActivator(LogicalKeyboardKey.escape)
            .accepts(event, HardwareKeyboard.instance) ||
        !_canReceiveNow ||
        !desktopEditorAllowsShortcut(allowTextInput: true)) {
      return KeyEventResult.ignored;
    }
    final focus = FocusManager.instance.primaryFocus?.context;
    final route = focus == null ? null : ModalRoute.of(focus);
    if (route != null &&
        (route is PageRoute || route is CupertinoModalPopupRoute) &&
        route.isCurrent && !route.isFirst) {
      unawaited(route.navigator!.maybePop());
      return KeyEventResult.handled;
    }
    if (_tabs.index == 4 && _shellActive && !_paletteOpen) {
      final nav = _settingsNav.currentState;
      if (nav != null && nav.canPop()) {
        unawaited(nav.maybePop());
      } else {
        _tabs.index = _beforeSettings;
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _mailtoChanged() {
    if (mounted) setState(() {});
  }

  bool get _shellActive =>
      mounted &&
      ModalRoute.of(context)?.isCurrent == true &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_shellActive) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _pushOpenChanged();
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused || state == AppLifecycleState.detached) _gmailEpoch++;
    if (state == AppLifecycleState.resumed) {
      _pushOpenChanged();
      if (_actions.supportsRememberedEditing && !_actions.authorized) {
        unawaited(_restoreAuthorizedSession());
      }
      unawaited(_foregroundGmail());
    }
  }

  void _pushOpenChanged() {
    final request = widget.pushOpenIntake?.pending;
    if (request == null || _openingPush != null || !_shellActive) return;
    _openingPush = request;
    unawaited(_openPushNotification(request));
  }

  Future<void> _openPushNotification(PendingPushOpen request) async {
    final intake = widget.pushOpenIntake;
    final load = widget.loadSyncAccounts;
    if (intake == null) return;
    if (load == null) {
      intake.consume(request);
      _openingPush = null;
      return;
    }
    try {
      final expectedDirectory = _accountDirectory;
      final snapshot = await load();
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted ||
          !identical(widget.pushOpenIntake, intake) ||
          widget.loadSyncAccounts != load ||
          !identical(intake.pending, request)) {
        return;
      }
      if ((expectedDirectory != null &&
              snapshot.directory != expectedDirectory) ||
          (_accountDirectory != null &&
              snapshot.directory != _accountDirectory) ||
          !snapshot.accounts.any(
            (account) => account.id == request.accountId,
          )) {
        intake.consume(request);
        return;
      }
      if (!_shellActive) return;
      _accountRequest++;
      setState(() {
        _accountDirectory = snapshot.directory;
        _accountSelection++;
        _selectedAccountId = request.accountId;
        _selectedFolderId = null;
        _view = MailboxView.folders;
        _syncSucceeded = null;
        _syncProgress = null;
        _mailRevision++;
        _accounts = Future.value(snapshot.accounts);
      });
      _tabs.index = 0;
      intake.consume(request);
      final messageId = request.messageId;
      if (messageId != null) {
        _openMessage(
          context,
          MessagePreview(
            id: messageId,
            accountId: request.accountId,
            subject: '',
            snippet: '',
            fromAddress: '',
            fromName: '',
            dateSeconds: DateTime.now().millisecondsSinceEpoch ~/ 1000,
            isRead: false,
            isStarred: false,
            hasAttachments: false,
          ),
          null,
          snapshot.directory,
          snapshot.accounts,
          pane: true,
        );
      }
    } catch (_) {
      if (mounted) intake.consume(request);
    } finally {
      if (identical(_openingPush, request)) _openingPush = null;
      final pending = widget.pushOpenIntake?.pending;
      if (mounted && pending != null && !identical(pending, request)) {
        _pushOpenChanged();
      }
    }
  }

  Future<void> _runShellCommand(ShellCommand command) async {
    if (!desktopCommandsSupported ||
        !_shellActive ||
        _composing ||
        _commandBusy ||
        _paletteOpen) {
      return;
    }
    if (command == ShellCommand.palette) {
      _paletteOpen = true;
      final directory = _accountDirectory;
      final selection = _accountSelection;
      final actions = _actions;
      final load = widget.loadSyncAccounts;
      final source = _accounts;
      ShellCommand? selected;
      try {
        var canCompose = false;
        try {
          canCompose = directory != null && (await source).isNotEmpty;
        } catch (_) {
          // Navigation remains available when the mailbox cannot be loaded.
        }
        if (!mounted ||
            !_shellActive ||
            directory != _accountDirectory ||
            selection != _accountSelection ||
            !identical(actions, _actions) ||
            load != widget.loadSyncAccounts ||
            !identical(source, _accounts)) {
          return;
        }
        // Legacy desktop form: a 480px floating panel 20vh from the top
        // (UI_PARITY_AUDIT.md §2.9); narrow windows keep the full page.
        final overlay =
            MediaQuery.sizeOf(context).width >= _wideLayoutBreakpoint;
        selected = await Navigator.of(context, rootNavigator: true)
            .push<ShellCommand>(
              overlay
                  ? PageRouteBuilder<ShellCommand>(
                      opaque: false,
                      barrierDismissible: true,
                      barrierColor: const Color(0x4D000000),
                      transitionDuration: PebbleMotion.panelIn,
                      reverseTransitionDuration: PebbleMotion.fadeIn,
                      pageBuilder: (context, animation, _) => Align(
                        alignment: Alignment.topCenter,
                        child: Padding(
                          padding: EdgeInsets.only(
                            top: MediaQuery.sizeOf(context).height * 0.2,
                          ),
                          child: SizedBox(
                            width: 480,
                            height: 440,
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(
                                PebbleRadius.xxl,
                              ),
                              child: ShellCommandPalette(
                                canCompose: canCompose,
                              ),
                            ),
                          ),
                        ),
                      ),
                      transitionsBuilder: (context, animation, _, child) =>
                          FadeTransition(
                            opacity: animation,
                            child: ScaleTransition(
                              scale: Tween<double>(
                                begin: 0.96,
                                end: 1,
                              ).animate(animation),
                              child: child,
                            ),
                          ),
                    )
                  : CupertinoPageRoute<ShellCommand>(
                      builder: (_) =>
                          ShellCommandPalette(canCompose: canCompose),
                    ),
            );
        await WidgetsBinding.instance.endOfFrame;
      } finally {
        _paletteOpen = false;
      }
      if (selected != null &&
          mounted &&
          directory == _accountDirectory &&
          selection == _accountSelection &&
          identical(actions, _actions) &&
          load == widget.loadSyncAccounts) {
        await _runShellCommand(selected);
      }
      return;
    }
    if (command == ShellCommand.notifications) {
      final actions = _actions;
      _commandBusy = true;
      try {
        await actions.setNotificationsEnabled(!actions.notificationsEnabled);
      } catch (_) {
        // Notification settings expose the failure and retry.
      } finally {
        _commandBusy = false;
      }
      return;
    }
    if (command == ShellCommand.compose || command == ShellCommand.drafts) {
      final directory = _accountDirectory;
      if (directory == null) return;
      final source = _accounts;
      final selection = _accountSelection;
      _commandBusy = true;
      try {
        final accounts = await source;
        if (!mounted ||
            !_shellActive ||
            !identical(source, _accounts) ||
            selection != _accountSelection ||
            directory != _accountDirectory ||
            accounts.isEmpty) {
          return;
        }
        await _openComposeDestination(
          context,
          directory,
          accounts,
          command == ShellCommand.drafts,
        );
      } catch (_) {
        // The mailbox already exposes profile-loading errors and retry.
      } finally {
        _commandBusy = false;
      }
      return;
    }
    final tab = switch (command) {
      ShellCommand.board => 1,
      ShellCommand.search => 2,
      ShellCommand.contacts => 3,
      ShellCommand.settings => 4,
      _ => 0,
    };
    if (tab == 0) {
      setState(() {
        _view = switch (command) {
          ShellCommand.starred => MailboxView.starred,
          ShellCommand.snoozed => MailboxView.snoozed,
          _ => MailboxView.folders,
        };
        _selectedFolderId = null;
        _accountSelection++;
      });
    }
    _tabs.index = tab;
    if (command == ShellCommand.search) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_shellActive && _tabs.index == 2 && _searchFocus.context != null) {
          _searchFocus.requestFocus();
        }
      });
    }
  }

  void _selectAccount(String? id) {
    setState(() {
      if (_selectedAccountId != id) {
        _accountSelection++;
        _syncSucceeded = null;
        _syncProgress = null;
      }
      _selectedAccountId = id;
      _selectedFolderId = null;
    });
  }

  Widget _buildReaderPage({
    required BuildContext context,
    required MessagePreview message,
    required String? folderId,
    required ValueChanged<int>? onNavigate,
    required String? profileDirectory,
    required List<AccountSummary> accounts,
    required ProfileMailActions actions,
    bool embedded = false,
    VoidCallback? onClose,
  }) {
    final boardFolderId = folderId;
    final canEditBoard = profileDirectory != null && boardFolderId != null;
    return MessageDetailPage(
      key: ValueKey((message.accountId, folderId, message.id)),
      onNavigateMessage: onNavigate,
      profileDirectory: profileDirectory,
      actions: actions,
      accountId: message.accountId,
      folderId: folderId,
      messageId: message.id,
      loadMessageDetail: widget.loadMessageDetail,
      loadMoveFolders: widget.loadFolders,
      loadMessageContact: widget.loadMessageContact,
      readingThemePreferences: widget.readingThemePreferences,
      remoteImagePreferences: widget.remoteImagePreferences,
      boardProfileDirectory: canEditBoard ? profileDirectory : null,
      boardActions: canEditBoard ? actions : null,
      updateBoardCard: !canEditBoard
          ? null
          : ({required BoardColumn column}) => actions.updateBoardCard(
              profileDirectory: profileDirectory,
              accountId: message.accountId,
              folderId: boardFolderId,
              messageId: message.id,
              column: column,
            ),
      authorizeBoardEditing: !canEditBoard
          ? null
          : () => actions.authorize(expectedDirectory: profileDirectory),
      boardEditingAuthorized: !canEditBoard ? null : () => actions.authorized,
      embedded: embedded,
      onClose: onClose,
      onMailto: profileDirectory == null
          ? null
          : (draft, readerCurrent) async {
              final matching = accounts.where((a) => a.id == message.accountId);
              if (matching.isEmpty) return;
              await openComposePage(
                context: context,
                directory: profileDirectory,
                account: matching.first,
                actions: actions,
                initial: draft,
                isCurrent: () => mounted && readerCurrent(),
              );
            },
      onCompose: profileDirectory == null
          ? null
          : (intent, readerCurrent) async {
              final matching = accounts.where((a) => a.id == message.accountId);
              if (matching.isEmpty) return;
              await openComposePage(
                context: context,
                directory: profileDirectory,
                account: matching.first,
                actions: actions,
                intent: intent,
                folderId: folderId,
                messageId: message.id,
                isCurrent: () => mounted && readerCurrent(),
              );
            },
    );
  }

  void _closeReader() {
    if (!mounted) return;
    setState(() {
      _readerMessage = null;
      _readerAdjacent = null;
      _readerNavigating = false;
    });
  }

  void _navigateReader(BuildContext paneContext, int offset) {
    final adjacent = _readerAdjacent;
    final current = _readerMessage;
    if (adjacent == null || current == null) return;
    if (!mounted ||
        !paneContext.mounted ||
        _readerNavigating ||
        _readerProfileDirectory != _accountDirectory ||
        _readerActions != _actions ||
        !identical(_readerAccountSource, _accounts) ||
        _readerAccountSelection != _accountSelection ||
        _readerScope !=
            (_selectedAccountId, _selectedFolderId, _view, _mailRevision) ||
        _tabs.index != _readerSourceTab ||
        !desktopShortcutContextAllowed(paneContext)) {
      return;
    }
    final target = adjacent(current, offset);
    if (target == null) return;
    _readerNavigating = true;
    setState(() {
      _readerMessage = target.message;
      _readerFolderId = target.folderId;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _readerNavigating = false;
    });
  }

  Widget? _buildReaderPane() {
    final message = _readerMessage;
    final accounts = _readerAccounts;
    final actions = _readerActions;
    if (message == null ||
        accounts == null ||
        actions == null ||
        _readerProfileDirectory != _accountDirectory) {
      return null;
    }
    return Builder(
      builder: (paneContext) => _buildReaderPage(
        context: paneContext,
        message: message,
        folderId: _readerFolderId,
        onNavigate: _readerAdjacent == null
            ? null
            : (offset) => _navigateReader(paneContext, offset),
        profileDirectory: _readerProfileDirectory,
        accounts: accounts,
        actions: actions,
        embedded: true,
        onClose: _closeReader,
      ),
    );
  }

  void _openMessage(
    BuildContext context,
    MessagePreview message,
    String? folderId,
    String? profileDirectory,
    List<AccountSummary> accounts, {
    AdjacentMailboxMessage? adjacentMessage,
    bool pane = false,
  }) {
    final actions = _actions;
    final accountSource = _accounts;
    final accountSelection = _accountSelection;
    final sourceTab = _tabs.index;
    final mailboxScope = (
      _selectedAccountId,
      _selectedFolderId,
      _view,
      _mailRevision,
    );
    if (pane && MediaQuery.sizeOf(context).width >= _wideLayoutBreakpoint) {
      setState(() {
        _readerMessage = message;
        _readerFolderId = folderId;
        _readerProfileDirectory = profileDirectory;
        _readerAccounts = accounts;
        _readerAccountSource = accountSource;
        _readerActions = actions;
        _readerAccountSelection = accountSelection;
        _readerSourceTab = sourceTab;
        _readerScope = mailboxScope;
        _readerAdjacent = adjacentMessage;
        _readerNavigating = false;
      });
      return;
    }
    Widget buildReader(
      MessagePreview message,
      String? folderId,
      ValueChanged<int>? onNavigate,
    ) => _buildReaderPage(
      context: context,
      message: message,
      folderId: folderId,
      onNavigate: onNavigate,
      profileDirectory: profileDirectory,
      accounts: accounts,
      actions: actions,
    );

    var currentMessage = message;
    var currentFolderId = folderId;
    var navigating = false;
    Navigator.of(context, rootNavigator: true).push<void>(
      CupertinoPageRoute(
        builder: (_) => StatefulBuilder(
          builder: (readerContext, updateReader) => buildReader(
            currentMessage,
            currentFolderId,
            adjacentMessage == null
                ? null
                : (offset) {
                    if (!mounted ||
                        !readerContext.mounted ||
                        navigating ||
                        profileDirectory != _accountDirectory ||
                        actions != _actions ||
                        !identical(accountSource, _accounts) ||
                        accountSelection != _accountSelection ||
                        mailboxScope !=
                            (
                              _selectedAccountId,
                              _selectedFolderId,
                              _view,
                              _mailRevision,
                            ) ||
                        _tabs.index != sourceTab ||
                        !desktopShortcutContextAllowed(readerContext)) {
                      return;
                    }
                    final target = adjacentMessage(currentMessage, offset);
                    if (target == null) return;
                    navigating = true;
                    updateReader(() {
                      currentMessage = target.message;
                      currentFolderId = target.folderId;
                    });
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      navigating = false;
                    });
                  },
          ),
        ),
      ),
    );
  }

  Future<bool> _openComposeDestination(
    BuildContext context,
    String directory,
    List<AccountSummary> accounts,
    bool drafts, {
    ComposeDraft? initial,
    bool Function()? isCurrent,
  }) async {
    if (_composing) return false;
    setState(() => _composing = true);
    final selection = _accountSelection;
    bool current() =>
        mounted &&
        selection == _accountSelection &&
        directory == _accountDirectory &&
        isCurrent?.call() != false;
    try {
      final selected = accounts.where((a) => a.id == _selectedAccountId);
      AccountSummary? account = selected.isNotEmpty
          ? selected.first
          : accounts.length == 1
          ? accounts.first
          : null;
      if (account == null) {
        final zh = Localizations.localeOf(context).languageCode == 'zh';
        account = await showCupertinoModalPopup<AccountSummary>(
          context: context,
          builder: (context) => Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 600),
              child: CupertinoActionSheet(
                title: Text(zh ? '选择发件账户' : 'Choose sending account'),
                actions: [
                  for (final account in accounts)
                    CupertinoActionSheetAction(
                      onPressed: () => Navigator.pop(context, account),
                      child: Text(account.email),
                    ),
                ],
                cancelButton: CupertinoActionSheetAction(
                  onPressed: () => Navigator.pop(context),
                  child: Text(zh ? '取消' : 'Cancel'),
                ),
              ),
            ),
          ),
        );
      }
      if (!context.mounted || account == null || !current()) return false;
      if (!drafts) {
        return await openComposePage(
          context: context,
          directory: directory,
          account: account,
          actions: _actions,
          initial:
              initial ??
              const ComposeDraft(
                to: [],
                cc: [],
                bcc: [],
                subject: '',
                bodyText: '',
                attachments: [],
              ),
          isCurrent: current,
        );
      } else if (await authorizeCompose(context, directory, _actions) &&
          current()) {
        if (!context.mounted) return false;
        final chosen = account;
        await Navigator.of(context, rootNavigator: true).push<void>(
          CupertinoPageRoute(
            builder: (_) => DraftsPage(
              directory: directory,
              account: chosen,
              actions: _actions,
            ),
          ),
        );
        return true;
      }
      return false;
    } catch (_) {
      if (current() && context.mounted) {
        final zh = Localizations.localeOf(context).languageCode == 'zh';
        await showCupertinoDialog<void>(
          context: context,
          builder: (context) => CupertinoAlertDialog(
            title: Text(zh ? '无法访问草稿' : 'Drafts unavailable'),
            content: Text(
              zh ? '请关闭原客户端并检查资料库权限后重试。' : 'Close the other client and check profile access, then retry.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context),
                child: Text(zh ? '关闭' : 'Close'),
              ),
            ],
          ),
        );
      }
      return false;
    } finally {
      if (mounted) setState(() => _composing = false);
    }
  }

  @override
  void didUpdateWidget(PebbleShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    _contacts.updateLoader(widget.loadContacts);
    if (oldWidget.mailtoIntake != widget.mailtoIntake) {
      oldWidget.mailtoIntake?.removeListener(_mailtoChanged);
      oldWidget.mailtoIntake?.stop();
      widget.mailtoIntake?.addListener(_mailtoChanged);
      widget.mailtoIntake?.start();
    }
    if (oldWidget.pushOpenIntake != widget.pushOpenIntake) {
      oldWidget.pushOpenIntake?.removeListener(_pushOpenChanged);
      oldWidget.pushOpenIntake?.stop();
      widget.pushOpenIntake?.addListener(_pushOpenChanged);
      if (widget.pushOpenIntake != null) {
        unawaited(widget.pushOpenIntake!.start());
      }
    }
    if (oldWidget.syncActions != widget.syncActions) {
      (oldWidget.syncActions ?? profileMailActions).removeListener(
        _mailChanged,
      );
      _actions.addListener(_mailChanged);
      _accountSelection++;
      _syncSucceeded = null;
      _syncProgress = null;
    }
    if (oldWidget.loadSyncAccounts != widget.loadSyncAccounts ||
        oldWidget.loadAccounts != widget.loadAccounts) {
      widget.mailtoIntake?.clear();
      widget.pushOpenIntake?.clear();
      _accountDirectory = null;
      _accountSelection++;
      _syncSucceeded = null;
      _syncProgress = null;
      _accounts = _loadAccounts();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.mailtoIntake?.removeListener(_mailtoChanged);
    widget.mailtoIntake?.stop();
    widget.pushOpenIntake?.removeListener(_pushOpenChanged);
    widget.pushOpenIntake?.stop();
    _actions.removeListener(_mailChanged);
    _contacts.dispose();
    _searchFocus.dispose();
    _searchSeed.dispose();
    FocusManager.instance.removeLateKeyEventHandler(_backKey);
    if (Platform.isMacOS && _windowState.onOpenSettings == _openSettingsFromMenu) {
      _windowState.onOpenSettings = null;
    }
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _syncAccount(String accountId, String directory) async {
    final selection = _accountSelection;
    bool isCurrent() =>
        mounted &&
        selection == _accountSelection &&
        _selectedAccountId == accountId &&
        _accountDirectory == directory;
    final key = (directory, accountId);
    if (!isCurrent() || _manualSyncs.contains(key)) return;
    final actions = _actions;
    setState(() {
      _manualSyncs.add(key);
      _syncSucceeded = null;
      _syncProgress = null;
    });
    try {
      final account=(await _accounts).where((a)=>a.id==accountId).firstOrNull;
      if (!mounted || !isCurrent()) return;
      if (Platform.isIOS && account?.provider=='gmail' && account?.needsReconnectAfterRestore!=true) {
        final enrolled=await iosGmailReceive.enabled(directory,accountId);
        if (!mounted || !isCurrent()) return;
        String ticket='';
        if (!enrolled) {
          final zh=Localizations.localeOf(context).languageCode=='zh';
          final mode=await showCupertinoDialog<String>(context:context,builder:(c)=>CupertinoAlertDialog(
            title:Text(zh?'怎样收取这个 Gmail 的邮件？':'How should this Gmail receive mail?'),
            content:Text(zh?'自动收取只会在打开或返回 Pebble 时下载此账户的邮件，不授权发信、删除或编辑。可在“账户名称与标签”里关闭。':'Automatically receive mail when you open or return to Pebble. This does not allow sending, deleting, or editing. Turn it off in Account names.'),
            actions:[
              CupertinoDialogAction(onPressed:()=>Navigator.pop(c),child:Text(zh?'取消':'Cancel')),
              CupertinoDialogAction(onPressed:()=>Navigator.pop(c,'once'),child:Text(zh?'仅本次':'Just once')),
              CupertinoDialogAction(isDefaultAction:true,onPressed:()=>Navigator.pop(c,'always'),child:Text(zh?'允许自动收取':'Allow automatic receive')),
            ]));
          if (mode==null || !isCurrent()) return;
          ticket=await iosGmailReceive.choose(directory,accountId,mode);
        }
        try {
          if (!mounted || !isCurrent()) return;
          if (actions.authorized) { await actions.receiveInOpenEditor(directory,accountId); }
          else { await iosGmailReceive.receive(directory,accountId,ticket:ticket,active:()=>mounted && _canReceiveNow && _accountDirectory==directory); }
          if (isCurrent()) setState(() { _syncSucceeded=true; _gmailReconnect.remove((directory,accountId)); _mailRevision++; });
        } finally { await iosGmailReceive.finish(directory,accountId,ticket); }
        return;
      }
      if (!actions.authorized) {
        final zh = Localizations.localeOf(context).languageCode == 'zh';
        final confirmed = await showCupertinoDialog<bool>(
          context: context,
          builder: (dialog) => CupertinoAlertDialog(
            title: Text(zh ? '允许同步此邮箱？' : 'Sync this mailbox?'),
            content: Text(
              zh ? '请先关闭使用此资料库的原客户端。同步会启用编辑权限，并保存下载的邮件。' : 'Close the other client using this profile first. Sync enables editing access and saves downloaded mail.',
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(dialog, false),
                child: Text(zh ? '取消' : 'Cancel'),
              ),
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(dialog, true),
                child: Text(zh ? '允许同步' : 'Allow sync'),
              ),
            ],
          ),
        );
        if (confirmed != true || !isCurrent()) return;
        if (!await actions.authorize(expectedDirectory: directory)) {
          if (isCurrent()) setState(() => _syncSucceeded = false);
          return;
        }
      }
      if (!mounted || !isCurrent()) return;
      await actions.syncAccount(
        profileDirectory: directory,
        accountId: accountId,
        onProgress: (event) {
          if (isCurrent()) setState(() => _syncProgress = event);
        },
      );
      if (isCurrent()) setState(() => _syncSucceeded = true);
    } on GmailReceiveFailure catch(e) {
      if(isCurrent()) setState(() { _syncSucceeded=false; if(e.reason=='reconnect') _gmailReconnect.add((directory,accountId)); });
    } catch (_) {
      if (isCurrent()) setState(() => _syncSucceeded = false);
    } finally {
      if (mounted) setState(() => _manualSyncs.remove(key));
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<AccountSummary>>(
      future: _accounts,
      builder: (context, snapshot) {
        final accountId =
            (snapshot.data ?? const <AccountSummary>[]).any(
              (account) => account.id == _selectedAccountId,
            )
            ? _selectedAccountId
            : null;
        final view = _selectedAccountId != null && accountId == null
            ? MailboxView.folders
            : _view;
        final directory = _accountDirectory;
        final available = snapshot.data ?? const <AccountSummary>[];
        final inbox = MailboxPage(
          profileDirectory: directory,
          actions: _actions,
          revision: _mailRevision,
          accounts: snapshot,
          selectedAccountId: accountId,
          selectedFolderId: accountId == null ? null : _selectedFolderId,
          view: view,
          onSelectAccount: _selectAccount,
          onSelectFolder: (id) => setState(() {
            _selectedFolderId = id;
            _view = MailboxView.folders;
          }),
          onSelectView: (value) => setState(() {
            _selectedFolderId = null;
            _view = value;
          }),
          loadFolders: widget.loadFolders,
          loadUnreadCounts: widget.loadUnreadCounts,
          loadMessageLabels: widget.loadMessageLabels,
          loadMessages: widget.loadMessages,
          loadStarredMessages: widget.loadStarredMessages,
          loadSnoozedMessages: widget.loadSnoozedMessages,
          onSearchSubmit: (query) {
            _searchSeed.value = query;
            setState(() => _tabs.index = 2);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _shellActive && _tabs.index == 2) {
                _searchFocus.requestFocus();
              }
            });
          },
          onOpenThreadMessage: (message) => _openMessage(
            context,
            message,
            message.readerFolderId,
            directory,
            available,
          ),
          onOpenThreadMessageInList: (message, adjacent) => _openMessage(
            context,
            message,
            message.readerFolderId,
            directory,
            available,
            adjacentMessage: adjacent,
          ),
          onOpenMessage: (message) => _openMessage(
            context,
            message,
            view != MailboxView.folders
                ? message.readerFolderId
                : accountId == null
                ? null
                : _selectedFolderId,
            directory,
            available,
            pane: true,
          ),
          onOpenMessageInList: (message, adjacent) => _openMessage(
            context,
            message,
            view != MailboxView.folders
                ? message.readerFolderId
                : accountId == null
                ? null
                : _selectedFolderId,
            directory,
            available,
            adjacentMessage: adjacent,
            pane: true,
          ),
          onReload: () => setState(() {
            _accounts = _loadAccounts();
          }),
          mailtoNotice: _mailtoNotice(context, directory, available),
          onCompose: directory == null || available.isEmpty || _composing
              ? null
              : () => _openComposeDestination(
                  context,
                  directory,
                  available,
                  false,
                ),
          onDrafts: directory == null || available.isEmpty || _composing
              ? null
              : () => _openComposeDestination(
                  context,
                  directory,
                  available,
                  true,
                ),
          onSync: accountId == null || directory == null
              ? null
              : () => _syncAccount(accountId, directory),
          gmailReconnect: directory!=null && accountId!=null && _gmailReconnect.contains((directory,accountId)),
          syncing: _syncing,
          syncSucceeded: _syncSucceeded,
          syncProgress: _syncProgress,
          locale: Localizations.localeOf(context),
        );
        final source = (directory, _mailRevision, _accounts);
        void openScoped(MessagePreview message) => _openMessage(
          context,
          message,
          message.readerFolderId,
          directory,
          available,
        );
        final board = BoardPage(
          accounts: available,
          accountId: _selectedAccountId,
          profileDirectory: directory,
          actions: _actions,
          source: source,
          load: widget.loadBoard,
          onOpenMessage: openScoped,
          onOpenMessageInList: (message, adjacent) => _openMessage(
            context,
            message,
            message.readerFolderId,
            directory,
            available,
            adjacentMessage: adjacent,
          ),
        );
        final search = MailSearchPage(
          queryFocusNode: _searchFocus,
          seedQuery: _searchSeed,
          profileDirectory: directory,
          actions: _actions,
          accounts: available,
          accountId: _selectedAccountId,
          source: source,
          searchMessages: widget.searchMessages,
          onSelectAccount: _selectAccount,
          onOpenMessage: openScoped,
          onOpenMessageInList: (message, adjacent) => _openMessage(
            context,
            message,
            message.readerFolderId,
            directory,
            available,
            adjacentMessage: adjacent,
          ),
        );
        final contacts = ContactsPage(
          controller: _contacts,
          profileDirectory: directory,
          actions: _actions,
          onCompose: directory == null || available.isEmpty
              ? null
              : (address, current) async {
                  final draft = parseMailtoDraft(
                    'mailto:${Uri.encodeComponent(address)}',
                  );
                  if (draft == null) return;
                  await _openComposeDestination(
                    context,
                    directory,
                    available,
                    false,
                    initial: draft,
                    isCurrent: current,
                  );
                },
        );
        return ShellKeyboardShortcuts(
          onCommand: (command) => unawaited(_runShellCommand(command)),
          child: LayoutBuilder(
            builder: (context, constraints) =>
                constraints.maxWidth >= _wideLayoutBreakpoint
                ? _WideShell(
                    locale: Localizations.localeOf(context),
                    selectedIndex: _tabs.index,
                    retainSettings: _settingsNav.currentState?.canPop() ?? false,
                    onSelect: (index) => _tabs.index = index,
                    sidebarCollapsed: _sidebarCollapsed,
                    onToggleSidebar: _toggleSidebar,
                    onCommands: desktopCommandsSupported
                        ? () =>
                              unawaited(_runShellCommand(ShellCommand.palette))
                        : null,
                    accounts: available,
                    selectedAccountId: accountId,
                    onSelectAccount: (id) {
                      _selectAccount(id);
                      _tabs.index = 0;
                    },
                    selectedFolderId: _selectedFolderId,
                    onSelectFolder: (id) {
                      setState(() {
                        _selectedFolderId = id;
                        _view = MailboxView.folders;
                      });
                      _tabs.index = 0;
                    },
                    mailboxView: view,
                    onSelectView: (value) {
                      setState(() {
                        _selectedFolderId = null;
                        _view = value;
                      });
                      _tabs.index = 0;
                    },
                    profileDirectory: directory,
                    loadFolders: widget.loadFolders,
                    loadUnreadCounts: widget.loadUnreadCounts,
                    mailRevision: _mailRevision,
                    syncing: _syncing,
                    syncSucceeded: _syncSucceeded,
                    reader: _buildReaderPane(),
                    onCompose:
                        directory == null || available.isEmpty || _composing
                        ? null
                        : () => _openComposeDestination(
                            context,
                            directory,
                            available,
                            false,
                          ),
                    inbox: inbox,
                    board: board,
                    search: search,
                    contacts: contacts,
                    settings: MailEditingSettings(
                      navigatorKey: _settingsNav,
                      onCommands: desktopCommandsSupported
                          ? () => unawaited(
                              _runShellCommand(ShellCommand.palette),
                            )
                          : null,
                      actions: widget.syncActions,
                      loadAccounts: widget.loadAccounts,
                      backgroundImagePreferences:
                          widget.backgroundImagePreferences,
                      remoteImagePreferences: widget.remoteImagePreferences,
                      uiThemePreferences: widget.uiThemePreferences,
                    ),
                  )
                : _CompactShell(
                    controller: _tabs,
                    inbox: inbox,
                    board: board,
                    search: search,
                    contacts: contacts,
                    settings: MailEditingSettings(
                      navigatorKey: _settingsNav,
                      onCommands: desktopCommandsSupported
                          ? () => unawaited(
                              _runShellCommand(ShellCommand.palette),
                            )
                          : null,
                      actions: widget.syncActions,
                      loadAccounts: widget.loadAccounts,
                      backgroundImagePreferences:
                          widget.backgroundImagePreferences,
                      remoteImagePreferences: widget.remoteImagePreferences,
                      uiThemePreferences: widget.uiThemePreferences,
                    ),
                  ),
          ),
        );
      },
    );
  }

  Widget? _mailtoNotice(
    BuildContext context,
    String? directory,
    List<AccountSummary> accounts,
  ) {
    final intake = widget.mailtoIntake;
    if (intake == null || (intake.pendingCount == 0 && !intake.failed)) {
      return null;
    }
    final request = intake.first;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    return CupertinoListSection.insetGrouped(
      header: Semantics(
        liveRegion: true,
        child: Text(
          zh
              ? '待处理邮件链接（${intake.pendingCount}）'
              : 'Pending mail links (${intake.pendingCount})',
        ),
      ),
      children: [
        if (request != null) ...[
          CupertinoListTile(
            key: const ValueKey('review-pending-mailto'),
            title: Text(zh ? '查看邮件链接' : 'Review mail link'),
            subtitle: Text(
              directory == null || accounts.isEmpty
                  ? (zh
                        ? '请先载入有发件账户的资料库。'
                        : 'Load a profile with a sending account first.')
                  : (zh
                        ? '打开草稿后，请核对收件人和内容。'
                        : 'Check the recipients and content before sending.'),
            ),
            onTap: directory == null || accounts.isEmpty || _composing
                ? null
                : () async {
                    final opened = await _openComposeDestination(
                      context,
                      directory,
                      accounts,
                      false,
                      initial: request.draft,
                      isCurrent: () =>
                          identical(widget.mailtoIntake, intake) &&
                          intake.contains(request),
                    );
                    if (opened &&
                        mounted &&
                        identical(widget.mailtoIntake, intake)) {
                      intake.dismiss(request);
                    }
                  },
          ),
          CupertinoListTile(
            key: const ValueKey('dismiss-pending-mailto'),
            title: Text(zh ? '忽略此链接' : 'Dismiss this link'),
            onTap: _composing ? null : () => intake.dismiss(request),
          ),
        ],
        if (intake.failed)
          CupertinoListTile(
            key: const ValueKey('retry-mailto-intake'),
            title: Text(
              zh
                  ? '未能读取邮件链接，轻点重试'
                  : 'Mail links could not be read. Tap to retry.',
            ),
            onTap: intake.refresh,
          ),
      ],
    );
  }
}

class _InboxScope extends InheritedWidget {
  const _InboxScope({
    required this.inbox,
    required this.board,
    required this.search,
    required this.contacts,
    required this.settings,
    required super.child,
  });

  final Widget inbox;
  final Widget board;
  final Widget search;
  final Widget contacts;
  final Widget settings;

  static Widget paneOf(BuildContext context, int index) {
    final panes = context.dependOnInheritedWidgetOfExactType<_InboxScope>()!;
    return switch (index) {
      0 => panes.inbox,
      1 => panes.board,
      2 => panes.search,
      3 => panes.contacts,
      _ => panes.settings,
    };
  }

  @override
  bool updateShouldNotify(_InboxScope oldWidget) =>
      inbox != oldWidget.inbox ||
      board != oldWidget.board ||
      search != oldWidget.search ||
      contacts != oldWidget.contacts ||
      settings != oldWidget.settings;
}

class _CompactShell extends StatelessWidget {
  const _CompactShell({
    required this.controller,
    required this.inbox,
    required this.board,
    required this.search,
    required this.contacts,
    required this.settings,
  });

  final CupertinoTabController controller;
  final Widget inbox;
  final Widget board;
  final Widget search;
  final Widget contacts;
  final Widget settings;

  @override
  Widget build(BuildContext context) {
    return _InboxScope(
      inbox: inbox,
      board: board,
      search: search,
      contacts: contacts,
      settings: settings,
      child: CupertinoTabScaffold(
        controller: controller,
        tabBar: CupertinoTabBar(
          height: PebbleTouch.enabled ? 56 : 50,
          backgroundColor: PebbleColors.main.resolveFrom(context),
          inactiveColor: PebbleColors.textSecondary.resolveFrom(context),
          activeColor: PebbleTouch.ink(PebbleColors.accent.resolveFrom(context), PebbleColors.main.resolveFrom(context)),
          iconSize: 22,
          items: [
            for (final destination in _destinations)
              BottomNavigationBarItem(
                icon: Icon(destination.icon),
                activeIcon: PebbleTouch.enabled ? PebbleActiveTabIcon(destination.selectedIcon) : Icon(destination.selectedIcon),
                label: destination.title(Localizations.localeOf(context)),
              ),
          ],
        ),
        tabBuilder: (context, index) => CupertinoTabView(
          builder: (context) => _InboxScope.paneOf(context, index),
        ),
      ),
    );
  }
}

class _WideShell extends StatelessWidget {
  const _WideShell({
    required this.locale,
    required this.selectedIndex,
    required this.retainSettings,
    required this.onSelect,
    required this.inbox,
    required this.board,
    required this.search,
    required this.contacts,
    required this.settings,
    required this.accounts,
    required this.selectedAccountId,
    required this.onSelectAccount,
    required this.selectedFolderId,
    required this.onSelectFolder,
    required this.mailboxView,
    required this.onSelectView,
    required this.profileDirectory,
    required this.loadFolders,
    required this.loadUnreadCounts,
    required this.mailRevision,
    required this.syncing,
    required this.syncSucceeded,
    this.onCommands,
    this.onCompose,
    this.sidebarCollapsed = false,
    this.onToggleSidebar,
    this.reader,
  });

  final Locale locale;
  final int selectedIndex;
  final bool retainSettings;
  final ValueChanged<int> onSelect;
  final Widget inbox;
  final Widget board;
  final Widget search;
  final Widget contacts;
  final Widget settings;
  final List<AccountSummary> accounts;
  final String? selectedAccountId;
  final ValueChanged<String?> onSelectAccount;
  final String? selectedFolderId;
  final ValueChanged<String?> onSelectFolder;
  final MailboxView mailboxView;
  final ValueChanged<MailboxView> onSelectView;
  final String? profileDirectory;
  final LoadFolders loadFolders;
  final LoadMailboxUnreadCounts? loadUnreadCounts;
  final int mailRevision;
  final bool syncing;
  final bool? syncSucceeded;
  final VoidCallback? onCommands;
  final VoidCallback? onCompose;
  final bool sidebarCollapsed;
  final VoidCallback? onToggleSidebar;
  final Widget? reader;

  @override
  Widget build(BuildContext context) {
    final zh = locale.languageCode == 'zh';
    final selectedAccount = accounts
        .where((account) => account.id == selectedAccountId)
        .firstOrNull;
    return CupertinoPageScaffold(
      child: SafeArea(
        child: Stack(
          children: [
            Column(
              children: [
                _TitleBar(onCompose: onCompose, locale: locale),
                Expanded(
                  child: Row(
                    children: [
                      AnimatedContainer(
                        duration: PebbleMotion.sidebarResize,
                        curve: Curves.ease,
                        width: sidebarCollapsed
                            ? PebbleSpace.sidebarCollapsedWidth
                            : PebbleSpace.sidebarWidth,
                        child: Container(
                          color: PebbleColors.sidebar.resolveFrom(context),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const SizedBox(height: 8),
                              for (
                                var index = 0;
                                index < _destinations.length;
                                index++
                              )
                                _SidebarItem(
                                  destination: _destinations[index],
                                  locale: locale,
                                  selected: selectedIndex == index,
                                  collapsed: sidebarCollapsed,
                                  onPressed: () => onSelect(index),
                                ),
                              if (!sidebarCollapsed) ...[
                                const SizedBox(height: 10),
                                Expanded(
                                  child: _SidebarMailSection(
                                    locale: locale,
                                    accounts: accounts,
                                    selectedAccountId: selectedAccountId,
                                    onSelectAccount: onSelectAccount,
                                    selectedFolderId: selectedFolderId,
                                    onSelectFolder: onSelectFolder,
                                    view: mailboxView,
                                    onSelectView: onSelectView,
                                    profileDirectory: profileDirectory,
                                    loadFolders: loadFolders,
                                    loadUnreadCounts: loadUnreadCounts,
                                    mailRevision: mailRevision,
                                  ),
                                ),
                              ] else
                                const Spacer(),
                              Container(
                                height: 1,
                                color: PebbleColors.border.resolveFrom(context),
                              ),
                              Padding(
                                padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
                                child: sidebarCollapsed
                                    ? Column(
                                        children: [
                                          if (onCommands != null)
                                            CupertinoButton(
                                              key: const ValueKey(
                                                'open-command-palette',
                                              ),
                                              padding: const EdgeInsets.all(6),
                                              minimumSize: const Size(32, 32),
                                              onPressed: onCommands,
                                              child: Icon(
                                                CupertinoIcons.command,
                                                size: 16,
                                                color: PebbleColors.text
                                                    .resolveFrom(context),
                                                semanticLabel: ShellCommand
                                                    .palette
                                                    .label(zh),
                                              ),
                                            ),
                                          if (onToggleSidebar != null)
                                            CupertinoButton(
                                              key: const ValueKey(
                                                'toggle-sidebar',
                                              ),
                                              padding: const EdgeInsets.all(6),
                                              minimumSize: const Size(32, 32),
                                              onPressed: onToggleSidebar,
                                              child: Icon(
                                                CupertinoIcons.chevron_right,
                                                size: 14,
                                                color: PebbleColors
                                                    .textSecondary
                                                    .resolveFrom(context),
                                              ),
                                            ),
                                        ],
                                      )
                                    : Row(
                                        children: [
                                          if (onCommands != null)
                                            Expanded(
                                              child: _SidebarRow(
                                                key: const ValueKey(
                                                  'open-command-palette',
                                                ),
                                                icon: CupertinoIcons.command,
                                                label: ShellCommand.palette
                                                    .label(zh),
                                                selected: false,
                                                onPressed: onCommands!,
                                              ),
                                            ),
                                          if (onToggleSidebar != null)
                                            CupertinoButton(
                                              key: const ValueKey(
                                                'toggle-sidebar',
                                              ),
                                              padding: const EdgeInsets.all(6),
                                              minimumSize: const Size(28, 28),
                                              onPressed: onToggleSidebar,
                                              child: Icon(
                                                CupertinoIcons.chevron_left,
                                                size: 14,
                                                color: PebbleColors
                                                    .textSecondary
                                                    .resolveFrom(context),
                                              ),
                                            ),
                                        ],
                                      ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      Container(
                        width: 1,
                        color: PebbleColors.border.resolveFrom(context),
                      ),
                      Expanded(
                        child: Stack(fit: StackFit.expand, children: [
                          if (selectedIndex == 4 || retainSettings)
                            Offstage(
                              key: const ValueKey('settings-workspace'),
                              offstage: selectedIndex != 4,
                              child: ExcludeFocus(
                                excluding: selectedIndex != 4,
                                child: TickerMode(enabled: selectedIndex == 4, child: settings),
                              ),
                            ),
                          if (selectedIndex != 4) _ViewEnter(
                          key: ValueKey(selectedIndex),
                          child: switch (selectedIndex) {
                            0 => LayoutBuilder(
                              builder: (context, constraints) {
                                final showReader = reader != null;
                                return Row(
                                  children: [
                                    AnimatedContainer(
                                      duration: PebbleMotion.viewEnter,
                                      curve: PebbleMotion.curve,
                                      width: showReader
                                          ? (constraints.maxWidth * 0.32).clamp(
                                              260.0,
                                              360.0,
                                            )
                                          : constraints.maxWidth,
                                      child: inbox,
                                    ),
                                    if (showReader)
                                      Expanded(
                                        child: Container(
                                          decoration: BoxDecoration(
                                            border: Border(
                                              left: BorderSide(
                                                color: PebbleColors.border
                                                    .resolveFrom(context),
                                              ),
                                            ),
                                          ),
                                          child: reader!,
                                        ),
                                      ),
                                  ],
                                );
                              },
                            ),
                            1 => board,
                            2 => search,
                            _ => contacts,
                          },
                        ),
                        ]),
                      ),
                    ],
                  ),
                ),
                _StatusBar(
                  locale: locale,
                  syncing: syncing,
                  syncSucceeded: syncSucceeded,
                  contextLabel:
                      selectedAccount?.email ?? (zh ? '所有邮箱' : 'All accounts'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 36px desktop title bar (UI_PARITY_AUDIT.md §2.1): brand block at the old
/// metrics; window controls stay with the OS chrome.
class _TitleBar extends StatelessWidget {
  const _TitleBar({this.onCompose, required this.locale});

  final VoidCallback? onCompose;
  final Locale locale;

  @override
  Widget build(BuildContext context) {
    final zh = locale.languageCode == 'zh';
    return Container(
      height: PebbleSpace.titleBarHeight,
      decoration: BoxDecoration(
        color: PebbleColors.sidebar.resolveFrom(context),
        border: Border(
          bottom: BorderSide(color: PebbleColors.border.resolveFrom(context)),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          Container(
            width: 20,
            height: 20,
            decoration: BoxDecoration(
              color: PebbleColors.accent,
              borderRadius: BorderRadius.circular(5),
            ),
            child: const Icon(
              CupertinoIcons.tray_fill,
              size: 12,
              color: Color(0xffffffff),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            'Pebble',
            style: TextStyle(
              color: PebbleColors.text.resolveFrom(context),
              fontSize: PebbleType.title,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          if (onCompose != null)
            Semantics(
              button: true,
              label: zh ? '写信' : 'Compose',
              child: CupertinoButton(
                padding: EdgeInsets.zero,
                minimumSize: const Size(34, 32),
                borderRadius: BorderRadius.circular(PebbleRadius.control),
                color: PebbleTouch.ink(PebbleColors.accent.resolveFrom(context),CupertinoColors.white),
                onPressed: onCompose,
                child: const Icon(
                  CupertinoIcons.square_pencil,
                  size: 16,
                  color: Color(0xffffffff),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 24px bottom status bar (UI_PARITY_AUDIT.md §2.1): sync state on the left,
/// the current mailbox context on the right.
class _StatusBar extends StatelessWidget {
  const _StatusBar({
    required this.locale,
    required this.syncing,
    required this.syncSucceeded,
    required this.contextLabel,
  });

  final Locale locale;
  final bool syncing;
  final bool? syncSucceeded;
  final String contextLabel;

  @override
  Widget build(BuildContext context) {
    final zh = locale.languageCode == 'zh';
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final style = TextStyle(color: secondary, fontSize: PebbleType.caption);
    return Container(
      height: PebbleSpace.statusBarHeight,
      decoration: BoxDecoration(
        color: PebbleColors.sidebar.resolveFrom(context),
        border: Border(
          top: BorderSide(color: PebbleColors.border.resolveFrom(context)),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: Row(
        children: [
          if (syncing) ...[
            const CupertinoActivityIndicator(radius: 5, animating: false),
            const SizedBox(width: 6),
            Text(zh ? '邮箱同步中…' : 'Syncing mailbox…', style: style),
          ] else if (syncSucceeded == false) ...[
            const Icon(
              CupertinoIcons.exclamationmark_circle_fill,
              size: 11,
              color: PebbleColors.danger,
            ),
            const SizedBox(width: 4),
            Text(
              zh ? '同步失败' : 'Sync failed',
              style: const TextStyle(
                color: PebbleColors.danger,
                fontSize: PebbleType.caption,
              ),
            ),
          ] else if (syncSucceeded == true) ...[
            const Icon(
              CupertinoIcons.checkmark_circle_fill,
              size: 11,
              color: PebbleColors.success,
            ),
            const SizedBox(width: 4),
            Text(zh ? '已同步' : 'Synced', style: style),
          ] else
            Text(zh ? '就绪' : 'Ready', style: style),
          const Spacer(),
          Text(contextLabel, style: style),
        ],
      ),
    );
  }
}

class _SidebarItem extends StatelessWidget {
  const _SidebarItem({
    required this.destination,
    required this.locale,
    required this.selected,
    required this.onPressed,
    this.collapsed = false,
  });

  final _Destination destination;
  final Locale locale;
  final bool selected;
  final VoidCallback onPressed;
  final bool collapsed;

  @override
  Widget build(BuildContext context) {
    final foreground = PebbleColors.text.resolveFrom(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      child: CupertinoButton(
        alignment: AlignmentDirectional.centerStart,
        minimumSize: Size(0, PebbleTouch.enabled ? PebbleTouch.target : 36),
        padding: const EdgeInsets.symmetric(
          horizontal: PebbleSpace.sidebarRowPaddingH,
          vertical: PebbleSpace.sidebarRowPaddingV,
        ),
        borderRadius: BorderRadius.circular(PebbleRadius.control),
        color: selected
            ? PebbleColors.sidebarActive.resolveFrom(context)
            : null,
        onPressed: onPressed,
        child: Row(
          mainAxisAlignment: collapsed
              ? MainAxisAlignment.center
              : MainAxisAlignment.start,
          children: [
            Semantics(
              label: collapsed ? destination.title(locale) : null,
              child: Icon(
                selected ? destination.selectedIcon : destination.icon,
                size: 16,
                color: foreground,
              ),
            ),
            if (!collapsed) ...[
              const SizedBox(width: 10),
              Expanded(child:Text(
                destination.title(locale),
                style: TextStyle(
                  color: foreground,
                  fontSize: PebbleType.body,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                ),
              )),
            ],
          ],
        ),
      ),
    );
  }
}

IconData _folderIcon(String name) {
  final lower = name.toLowerCase();
  if (lower.contains('inbox') || name.contains('收件箱')) {
    return CupertinoIcons.tray;
  }
  if (lower.contains('sent') || name.contains('已发送') || name.contains('已發送')) {
    return CupertinoIcons.paperplane;
  }
  if (lower.contains('draft') || name.contains('草稿')) {
    return CupertinoIcons.square_pencil;
  }
  if (lower.contains('trash') ||
      lower.contains('deleted') ||
      name.contains('垃圾箱') ||
      name.contains('已删除') ||
      name.contains('已刪除')) {
    return CupertinoIcons.trash;
  }
  if (lower.contains('spam') ||
      lower.contains('junk') ||
      name.contains('垃圾邮件') ||
      name.contains('垃圾郵件')) {
    return CupertinoIcons.exclamationmark_shield;
  }
  if (lower.contains('archive') || name.contains('归档') || name.contains('歸檔')) {
    return CupertinoIcons.archivebox;
  }
  return CupertinoIcons.folder;
}

/// The accounts + folders half of the wide sidebar (UI_PARITY_AUDIT.md §2.2,
/// Classic layout): account rows with initial avatars and pill unread
/// badges, then the selected account's folder tree with accent unread
/// counts, plus the starred / snoozed view entries.
class _SidebarMailSection extends StatefulWidget {
  const _SidebarMailSection({
    required this.locale,
    required this.accounts,
    required this.selectedAccountId,
    required this.onSelectAccount,
    required this.selectedFolderId,
    required this.onSelectFolder,
    required this.view,
    required this.onSelectView,
    required this.profileDirectory,
    required this.loadFolders,
    required this.loadUnreadCounts,
    required this.mailRevision,
  });

  final Locale locale;
  final List<AccountSummary> accounts;
  final String? selectedAccountId;
  final ValueChanged<String?> onSelectAccount;
  final String? selectedFolderId;
  final ValueChanged<String?> onSelectFolder;
  final MailboxView view;
  final ValueChanged<MailboxView> onSelectView;
  final String? profileDirectory;
  final LoadFolders loadFolders;
  final LoadMailboxUnreadCounts? loadUnreadCounts;
  final int mailRevision;

  @override
  State<_SidebarMailSection> createState() => _SidebarMailSectionState();
}

class _SidebarMailSectionState extends State<_SidebarMailSection> {
  List<FolderSummary> _folders = const [];
  MailboxUnreadCounts? _counts;
  var _generation = 0;
  var _loading = true;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void didUpdateWidget(_SidebarMailSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.profileDirectory != widget.profileDirectory ||
        oldWidget.selectedAccountId != widget.selectedAccountId ||
        oldWidget.mailRevision != widget.mailRevision) {
      _reload();
    }
  }

  Future<void> _reload() async {
    final generation = ++_generation;
    final directory = widget.profileDirectory;
    final accountId = widget.selectedAccountId;
    if (directory == null) {
      setState(() {
        _folders = const [];
        _counts = null;
        _loading = false;
      });
      return;
    }
    setState(() => _loading = true);
    MailboxUnreadCounts? counts;
    try {
      counts = await widget.loadUnreadCounts?.call(
        directory: directory,
        accountId: accountId,
      );
    } catch (_) {
      counts = null;
    }
    var folders = const <FolderSummary>[];
    if (accountId != null) {
      try {
        folders = await widget.loadFolders(accountId);
      } catch (_) {
        folders = const [];
      }
    }
    if (!mounted || generation != _generation) return;
    setState(() {
      _counts = counts;
      _folders = folders;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final zh = widget.locale.languageCode == 'zh';
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final totalUnread =
        _counts?.accounts.values.fold<int>(0, (sum, value) => sum + value) ?? 0;
    final inboxId = _folders
        .where((folder) => _folderIcon(folder.name) == CupertinoIcons.tray)
        .firstOrNull
        ?.id;
    final effectiveFolderId = widget.selectedFolderId ?? inboxId;
    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
          child: Text(
            zh ? '邮箱' : 'MAIL',
            style: TextStyle(
              color: secondary,
              fontSize: PebbleType.caption,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.5,
            ),
          ),
        ),
        _SidebarRow(
          key: const ValueKey('all-mailboxes'),
          icon: CupertinoIcons.tray_2,
          label: zh ? '所有邮箱' : 'All accounts',
          selected: widget.selectedAccountId == null,
          trailing: totalUnread > 0 ? '$totalUnread' : null,
          onPressed: () => widget.onSelectAccount(null),
        ),
        for (final account in widget.accounts)
          _AccountRow(
            key: ValueKey('account-${account.id}'),
            account: account,
            unread: _counts?.accounts[account.id] ?? 0,
            selected: widget.selectedAccountId == account.id,
            onPressed: () => widget.onSelectAccount(account.id),
          ),
        const SizedBox(height: 10),
        if (widget.selectedAccountId != null && _loading && _folders.isEmpty)
          const Padding(
            padding: EdgeInsets.fromLTRB(10, 4, 10, 0),
            child: PebbleSkeleton(rows: 4),
          ),
        if (widget.selectedAccountId != null) ...[
          for (final folder in _folders)
            _SidebarRow(
              icon: _folderIcon(folder.name),
              label: folder.name,
              selected:
                  widget.view == MailboxView.folders &&
                  effectiveFolderId == folder.id,
              trailing: !(Platform.isMacOS && folder.role == 'sent') && (_counts?.folders[folder.id] ?? 0) > 0
                  ? '${_counts!.folders[folder.id]}'
                  : null,
              onPressed: () => widget.onSelectFolder(folder.id),
            ),
          _SidebarRow(
            icon: CupertinoIcons.star,
            label: zh ? '星标' : 'Starred',
            selected: widget.view == MailboxView.starred,
            onPressed: () => widget.onSelectView(MailboxView.starred),
          ),
          _SidebarRow(
            icon: CupertinoIcons.clock,
            label: zh ? '稍后' : 'Snoozed',
            selected: widget.view == MailboxView.snoozed,
            onPressed: () => widget.onSelectView(MailboxView.snoozed),
          ),
        ] else ...[
          _SidebarRow(
            icon: CupertinoIcons.tray,
            label: zh ? '全部邮件' : 'All mail',
            selected: widget.view == MailboxView.folders,
            onPressed: () => widget.onSelectView(MailboxView.folders),
          ),
          _SidebarRow(
            icon: CupertinoIcons.star,
            label: zh ? '星标' : 'Starred',
            selected: widget.view == MailboxView.starred,
            onPressed: () => widget.onSelectView(MailboxView.starred),
          ),
          _SidebarRow(
            icon: CupertinoIcons.clock,
            label: zh ? '稍后' : 'Snoozed',
            selected: widget.view == MailboxView.snoozed,
            onPressed: () => widget.onSelectView(MailboxView.snoozed),
          ),
        ],
      ],
    );
  }
}

class _SidebarRow extends StatelessWidget {
  const _SidebarRow({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onPressed,
    this.trailing,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onPressed;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    final foreground = PebbleColors.text.resolveFrom(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: CupertinoButton(
        alignment: AlignmentDirectional.centerStart,
        minimumSize: Size(0, PebbleTouch.enabled ? PebbleTouch.target : 36),
        padding: const EdgeInsets.symmetric(
          horizontal: PebbleSpace.sidebarRowPaddingH,
          vertical: PebbleSpace.sidebarRowPaddingV,
        ),
        borderRadius: BorderRadius.circular(PebbleRadius.control),
        color: selected
            ? PebbleColors.sidebarActive.resolveFrom(context)
            : null,
        onPressed: onPressed,
        child: Row(
          children: [
            Icon(icon, size: 16, color: foreground),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: foreground,
                  fontSize: PebbleType.body,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                ),
              ),
            ),
            if (trailing != null)
              Text(
                trailing!,
                style: TextStyle(
                  color: PebbleColors.accent,
                  fontSize: PebbleType.caption,
                  fontWeight: FontWeight.w600,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _AccountRow extends StatelessWidget {
  const _AccountRow({
    super.key,
    required this.account,
    required this.unread,
    required this.selected,
    required this.onPressed,
  });

  final AccountSummary account;
  final int unread;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final name = account.displayName.trim().isEmpty
        ? account.email
        : account.displayName;
    final color =
        savedAccountColor(account.color) ??
        savedAccountColor(
          accountColorPresets[account.id.hashCode.abs() %
              accountColorPresets.length],
        ) ??
        PebbleColors.accent;
    final initial = name.isEmpty ? '?' : name.characters.first.toUpperCase();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: CupertinoButton(
        alignment: AlignmentDirectional.centerStart,
        minimumSize: const Size(0, 36),
        padding: const EdgeInsets.symmetric(
          horizontal: PebbleSpace.sidebarRowPaddingH,
          vertical: PebbleSpace.sidebarRowPaddingV,
        ),
        borderRadius: BorderRadius.circular(PebbleRadius.control),
        color: selected ? PebbleColors.sidebarActive.resolveFrom(context) : null,
        onPressed: onPressed,
        child: Row(
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: 24,
                  height: 24,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                  ),
                  child: Center(
                    child: Text(
                      initial,
                      textScaler: TextScaler.noScaling,
                      style: const TextStyle(
                        color: Color(0xffffffff),
                        fontSize: PebbleType.caption,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
                if (unread > 0)
                  Positioned(
                    left: -4,
                    top: -4,
                    child: Container(
                      height: 14,
                      constraints: const BoxConstraints(minWidth: 14),
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      decoration: BoxDecoration(
                        color: PebbleColors.accent,
                        borderRadius: BorderRadius.circular(7),
                      ),
                      child: Center(
                        child: Text(
                          unread > 99 ? '99+' : '$unread',
                          textScaler: TextScaler.noScaling,
                          style: const TextStyle(
                            color: Color(0xffffffff),
                            fontSize: PebbleType.badge,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: PebbleColors.text.resolveFrom(context),
                  fontSize: PebbleType.body,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Legacy view transition (UI_PARITY_AUDIT.md §1.7): a 320ms fade + rise
/// with the brand curve whenever the wide shell switches panes. Opacity
/// never reaches zero so the incoming pane stays hit-testable, and
/// reduced-motion preferences skip the animation entirely.
class _ViewEnter extends StatefulWidget {
  const _ViewEnter({super.key, required this.child});

  final Widget child;

  @override
  State<_ViewEnter> createState() => _ViewEnterState();
}

class _ViewEnterState extends State<_ViewEnter>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: PebbleMotion.viewEnter,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (MediaQuery.disableAnimationsOf(context)) {
        _controller.value = 1;
      } else {
        _controller.forward();
      }
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      child: widget.child,
      builder: (context, child) {
        final t = PebbleMotion.curve.transform(_controller.value);
        return Opacity(
          opacity: 0.15 + 0.85 * t,
          child: Transform.translate(
            offset: Offset(0, 8 * (1 - t)),
            child: child,
          ),
        );
      },
    );
  }
}
