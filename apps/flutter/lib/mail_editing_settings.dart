import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:file_selector/file_selector.dart';

import 'background_image_preferences.dart';
import 'remote_image_preferences.dart';
import 'pebble_tokens.dart';
import 'ui_theme_preferences.dart';
import 'background_image_settings_page.dart';
import 'mail_actions.dart';
import 'default_mail_settings.dart';
import 'document_files.dart';
import 'desktop_background_mode.dart';
import 'login_items.dart';
import 'login_items_settings.dart';
import 'about_page.dart';
import 'legacy_desktop_preferences.dart';
import 'backup_page.dart';
import 'account_names_page.dart';
import 'profile_accounts.dart';
import 'rust_api.dart';
import 'profile_management_page.dart';
import 'push_settings_page.dart';
import 'service_settings_page.dart';
import 'sync_mode_preferences.dart';
import 'shortcut_bindings.dart';
import 'shortcut_settings_page.dart';

class MailEditingSettings extends StatefulWidget {
  const MailEditingSettings({
    super.key,
    this.actions,
    this.loadAccounts = loadProfileAccounts,
    this.backgroundImagePreferences,
    this.remoteImagePreferences,
    this.uiThemePreferences,
    this.onCommands,
  });

  final ProfileMailActions? actions;
  final Future<List<AccountSummary>> Function() loadAccounts;
  final BackgroundImagePreferences? backgroundImagePreferences;
  final RemoteImagePreferences? remoteImagePreferences;
  final UiThemePreferences? uiThemePreferences;
  final VoidCallback? onCommands;

  @override
  State<MailEditingSettings> createState() => _MailEditingSettingsState();
}

class _MailEditingSettingsState extends State<MailEditingSettings> {
  var _busy = false;
  var _error = false;
  var _notificationBusy = false;
  var _defaultMailSettingsBusy = false;
  var _defaultMailSettingsFailed = false;
  var _notificationTestBusy = false;
  bool? _notificationTestSucceeded;
  var _notificationTestGeneration = 0;
  var _pushPermissionBusy = false;
  var _pushPermissionGeneration = 0;
  var _pushPermission = NotificationPermissionStatus.unknown;
  var _syncModeImportBusy = false;
  String? _syncModeImportStatus;
  var _desktopPreferenceImportBusy = false;
  var _desktopPreferenceGeneration = 0;
  bool _desktopPreferenceFailed = false;
  String? _desktopPreferenceImportStatus;
  ProfileMailActions get _actions => widget.actions ?? profileMailActions;

  @override
  void initState() {
    super.initState();
    _actions.addListener(_changed);
    desktopBackgroundMode.addListener(_changed);
    unawaited(desktopBackgroundMode.initialize());
  }

  void _changed() {
    if (mounted) {
      setState(() {
        if (!_actions.authorized || !_actions.notificationsEnabled) {
          _resetNotificationTest();
        }
        if (!_actions.authorized) _syncModeImportStatus = null;
      });
    }
  }

  void _resetNotificationTest() {
    _notificationTestGeneration++;
    _notificationTestBusy = false;
    _notificationTestSucceeded = null;
  }

  @override
  void didUpdateWidget(MailEditingSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.actions != widget.actions) {
      (oldWidget.actions ?? profileMailActions).removeListener(_changed);
      _actions.addListener(_changed);
      _busy = false;
      _error = false;
      _notificationBusy = false;
      _pushPermissionBusy = false;
      _pushPermissionGeneration++;
      _pushPermission = NotificationPermissionStatus.unknown;
      _syncModeImportBusy = false;
      _syncModeImportStatus = null;
      _desktopPreferenceImportBusy = false;
      _desktopPreferenceGeneration++;
      _desktopPreferenceImportStatus = null;
      _desktopPreferenceFailed = false;
      _resetNotificationTest();
    }
  }

  @override
  void dispose() {
    _desktopPreferenceGeneration++;
    _actions.removeListener(_changed);
    desktopBackgroundMode.removeListener(_changed);
    super.dispose();
  }

  Future<void> _toggle() async {
    if (_busy) return;
    final source = _actions;
    setState(() {
      _busy = true;
      _error = false;
    });
    try {
      if (source.authorized) {
        source.close();
      } else {
        await source.authorize();
      }
    } catch (_) {
      if (mounted && identical(source, _actions)) setState(() => _error = true);
    } finally {
      if (mounted && identical(source, _actions)) setState(() => _busy = false);
    }
  }

  Future<void> _check() async {
    if (_busy) return;
    final source = _actions;
    setState(() => _busy = true);
    try {
      await source.retry();
    } finally {
      if (mounted && identical(source, _actions)) setState(() => _busy = false);
    }
  }

  Future<void> _toggleNotifications(bool enabled) async {
    if (_notificationBusy) return;
    final source = _actions;
    setState(() {
      _notificationBusy = true;
      _resetNotificationTest();
    });
    try {
      await source.setNotificationsEnabled(enabled);
    } catch (_) {
      // The session may have been revoked while the switch was being tapped.
    } finally {
      if (mounted && identical(source, _actions)) {
        setState(() => _notificationBusy = false);
      }
    }
  }

  Future<void> _testNotification(bool chinese) async {
    if (_busy ||
        _notificationBusy ||
        _notificationTestBusy ||
        !_actions.authorized ||
        !_actions.notificationsEnabled) {
      return;
    }
    final source = _actions;
    final request = ++_notificationTestGeneration;
    bool current() =>
        mounted &&
        identical(source, _actions) &&
        request == _notificationTestGeneration &&
        source.authorized &&
        source.notificationsEnabled;
    setState(() {
      _notificationTestBusy = true;
      _notificationTestSucceeded = null;
    });
    try {
      final submitted = await source.showTestNotification(chinese: chinese);
      if (current()) setState(() => _notificationTestSucceeded = submitted);
    } catch (_) {
      if (current()) setState(() => _notificationTestSucceeded = false);
    } finally {
      if (current()) setState(() => _notificationTestBusy = false);
    }
  }

  Future<void> _readPushPermission({required bool request}) async {
    if (_pushPermissionBusy ||
        _notificationBusy ||
        !_actions.notificationsSupported) {
      return;
    }
    final source = _actions;
    final generation = ++_pushPermissionGeneration;
    setState(() {
      _pushPermissionBusy = true;
      _pushPermission = NotificationPermissionStatus.unknown;
    });
    try {
      final status = request
          ? await source.requestMobilePushPermission()
          : await source.getMobilePushPermission();
      if (mounted &&
          identical(source, _actions) &&
          generation == _pushPermissionGeneration) {
        setState(() => _pushPermission = status);
      }
    } catch (_) {
      if (mounted &&
          identical(source, _actions) &&
          generation == _pushPermissionGeneration) {
        setState(() => _pushPermission = NotificationPermissionStatus.unknown);
      }
    } finally {
      if (mounted &&
          identical(source, _actions) &&
          generation == _pushPermissionGeneration) {
        setState(() => _pushPermissionBusy = false);
      }
    }
  }

  Future<void> _importLegacySyncMode(bool chinese) async {
    if (_syncModeImportBusy ||
        !_actions.authorized ||
        _actions.syncModePreferenceBusy) {
      return;
    }
    final source = _actions;
    final generation = source.authorizationGeneration;
    bool current() =>
        mounted &&
        identical(source, _actions) &&
        source.authorized &&
        generation == source.authorizationGeneration;
    setState(() {
      _syncModeImportBusy = true;
      _syncModeImportStatus = null;
    });
    try {
      final selected = await pickDocument(
        maximumBytes: legacySyncModeImportMaximumBytes,
        types: const [
          XTypeGroup(label: 'JSON', extensions: ['json']),
        ],
      );
      if (selected == null || !current()) return;
      final mode = parseLegacySyncModeExport(selected.bytes);
      final imported = await source.importRealtimeMode(mode);
      if (current()) {
        setState(() {
          _syncModeImportStatus = imported
              ? (chinese
                    ? '已导入同步模式；导入不会开启本次会话的自动同步。'
                    : 'Sync mode imported. Import does not enable automatic sync for this session.')
              : (chinese
                    ? '此资料库已有 Flutter 同步设置，未覆盖。'
                    : 'This profile already has a Flutter sync setting; it was not changed.');
        });
      }
    } catch (_) {
      if (current()) {
        setState(() {
          _syncModeImportStatus = chinese ? '无法导入文件。请检查文件并确认当前资料库仍已授权。' : 'The file could not be imported. Check it and confirm this profile is still authorized.';
        });
      }
    } finally {
      if (mounted && identical(source, _actions)) {
        setState(() => _syncModeImportBusy = false);
      }
    }
  }

  Future<void> _importLegacyDesktopBehavior(bool chinese) async {
    if (_desktopPreferenceImportBusy ||
        !desktopBackgroundMode.supported ||
        !desktopBackgroundMode.ready ||
        desktopBackgroundMode.busy) {
      return;
    }
    setState(() {
      _desktopPreferenceImportBusy = true;
      _desktopPreferenceImportStatus = null;
    });
    final generation = ++_desktopPreferenceGeneration;
    bool current() => mounted && generation == _desktopPreferenceGeneration;
    try {
      final selected = await pickDocument(
        maximumBytes: legacyDesktopPreferenceImportMaximumBytes,
        types: const [
          XTypeGroup(label: 'JSON', extensions: ['json']),
        ],
      );
      if (selected == null || !current()) return;
      final settings = parseLegacyDesktopBehavior(selected.bytes);
      final imported = await desktopBackgroundMode
          .importLegacyPreferenceIfAbsent(
            settings.keepRunningInBackground,
            startHidden: settings.startHiddenToTray,
            isCurrent: current,
          );
      var autostartImported = false;
      if (settings.launchAtStartup == true && current()) {
        // Migrate the legacy launch-at-login choice only when Flutter
        // has no login item of its own yet; an existing registration
        // (or an approval requirement) is a Flutter-side choice and is
        // preserved. The legacy client's registration is never touched.
        const loginItems = LoginItems();
        if (loginItems.supported) {
          try {
            final status = await loginItems.read();
            if (current() && status == LoginItemStatus.notRegistered) {
              final applied = await loginItems.setEnabled(true);
              autostartImported = applied.requested;
            }
          } catch (_) {
            // Best effort: the window preferences above still stand.
          }
        }
      }
      if (current()) {
        setState(() {
          _desktopPreferenceImportStatus =
              (imported
                  ? (chinese
                        ? '已导入尚未设置的窗口偏好；启动时隐藏将在下次启动生效。'
                        : 'Unset window preferences imported. Start hidden takes effect next launch.')
                  : (chinese
                        ? 'Flutter 已有相应窗口设置，未覆盖。'
                        : 'Existing Flutter window preferences were preserved.')) +
              (autostartImported
                  ? (chinese
                        ? '已按旧客户端的选择启用登录时启动。'
                        : ' Launch at login was enabled from the legacy choice.')
                  : '');
        });
      }
    } catch (_) {
      if (current()) {
        setState(() {
          _desktopPreferenceImportStatus = chinese
              ? '导入未全部完成；已保存的项目会保留。请检查文件和系统托盘后重试。'
              : 'Import did not fully complete; saved preferences are retained. Check the file and system tray, then retry.';
        });
      }
    } finally {
      if (current()) setState(() => _desktopPreferenceImportBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    // Settings footnote: small secondary text aligned with the grouped
    // section cards, used for explanations and live status lines.
    Widget note(Widget child) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
      child: DefaultTextStyle(
        style: TextStyle(
          fontSize: 13,
          color: CupertinoColors.secondaryLabel.resolveFrom(context),
        ),
        child: child,
      ),
    );
    Widget iconFor(IconData icon, CupertinoDynamicColor color) => Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: color.resolveFrom(context),
        borderRadius: BorderRadius.circular(7),
      ),
      child: Icon(icon, size: 16, color: CupertinoColors.white),
    );
    return CupertinoPageScaffold(
      child: CustomScrollView(
        slivers: [
          CupertinoSliverNavigationBar(
            largeTitle: Text(chinese ? '设置' : 'Settings'),
          ),
          SliverToBoxAdapter(
            child: SafeArea(
              top: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 680),
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const LoginItemsSettings(),
                        if (Platform.isWindows)
                          CupertinoListSection.insetGrouped(
                            header: Text(
                              chinese ? '默认邮件应用' : 'Default mail app',
                            ),
                            children: [
                              CupertinoListTile.notched(
                                key: const ValueKey(
                                  'open-default-mail-settings',
                                ),
                                title: Text(
                                  chinese
                                      ? '将 Pebble 设为默认邮件应用'
                                      : 'Set Pebble as the default email app',
                                ),
                                subtitle: Semantics(
                                  liveRegion: _defaultMailSettingsFailed,
                                  child: Text(
                                    _defaultMailSettingsFailed
                                        ? (chinese
                                              ? '无法打开 Windows 默认应用设置，轻点重试。'
                                              : 'Windows default app settings could not be opened. Tap to retry.')
                                        : (chinese
                                              ? '打开 Windows 设置；你需要在系统中确认 Pebble。'
                                              : 'Opens Windows Settings, where you can confirm Pebble.'),
                                  ),
                                ),
                                trailing: _defaultMailSettingsBusy
                                    ? CupertinoActivityIndicator(
                                        animating:
                                            ModalRoute.isCurrentOf(context) ??
                                            true,
                                      )
                                    : const Icon(
                                        CupertinoIcons.chevron_forward,
                                      ),
                                onTap: _defaultMailSettingsBusy
                                    ? null
                                    : _openDefaultMailSettings,
                              ),
                            ],
                          ),
                        CupertinoListSection.insetGrouped(
                          header: Text(chinese ? '资料库' : 'Profile'),
                          footer: Text(
                            chinese
                                ? '开启前请关闭使用同一资料库的其他客户端。首次开启需选择资料库目录，之后会记住授权。连接失败的更改会保存并在应用运行时重试。'
                                : 'Close any other client using this profile first. The first enable asks you to choose the profile folder; the authorization is remembered afterwards. Failed changes are saved and retried while the app runs.',
                          ),
                          children: [
                            CupertinoListTile.notched(
                              leading: iconFor(
                                CupertinoIcons.folder,
                                CupertinoColors.systemBlue,
                              ),
                              title: Text(chinese ? '资料库状态' : 'Profile status'),
                              subtitle: Text(
                                _actions.authorized
                                    ? (chinese
                                          ? '已允许当前资料库的邮件与账户名称更改。'
                                          : 'Mail and account name changes are enabled for this profile.')
                                    : (chinese
                                          ? '当前以只读方式浏览邮件。'
                                          : 'Mail browsing is currently read-only.'),
                              ),
                            ),
                            CupertinoListTile.notched(
                              key: const ValueKey('toggle-profile-editing'),
                              leading: iconFor(
                                _actions.authorized
                                    ? CupertinoIcons.lock_open
                                    : CupertinoIcons.lock,
                                CupertinoColors.systemOrange,
                              ),
                              title: Text(
                                _actions.authorized
                                    ? (chinese
                                          ? '切回只读并释放资料库'
                                          : 'Return to read-only and release profile')
                                    : (chinese
                                          ? '允许资料库更改'
                                          : 'Allow profile changes'),
                              ),
                              trailing: _busy
                                  ? const CupertinoActivityIndicator()
                                  : null,
                              onTap: _busy ? null : _toggle,
                            ),
                            if (_actions.authorized &&
                                _actions.pendingCount != null)
                              CupertinoListTile.notched(
                                key: const ValueKey('check-pending-mail'),
                                leading: iconFor(
                                  CupertinoIcons.arrow_clockwise,
                                  CupertinoColors.systemTeal,
                                ),
                                title: Text(
                                  chinese ? '检查待处理更改' : 'Check pending changes',
                                ),
                                subtitle: Text(
                                  chinese
                                      ? '待处理更改：${_actions.pendingCount}；失败：${_actions.failedCount ?? 0}。'
                                      : 'Unsynced operations: ${_actions.pendingCount}; failed: ${_actions.failedCount ?? 0}.',
                                ),
                                onTap:
                                    _busy || (_actions.pendingCount ?? 0) == 0
                                    ? null
                                    : _check,
                              ),
                          ],
                        ),
                        if (_actions.retryFailed)
                          note(
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                chinese ? '无法检查待处理状态，记录仍保留。请检查连接后重试。' : 'Pending status is unavailable. Saved operations are retained; check the connection and retry.',
                              ),
                            ),
                          ),
                        if (_error)
                          Semantics(
                            liveRegion: true,
                            child: Padding(
                              padding: const EdgeInsets.only(top: 12),
                              child: Text(
                                chinese ? '无法开启编辑。请关闭旧客户端，检查资料库及安全密钥权限后重试。' : 'Editing is unavailable. Close the other client, check profile and secure-key access, and retry.',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: CupertinoColors.secondaryLabel
                                      .resolveFrom(context),
                                ),
                              ),
                            ),
                          ),
                        if (widget.onCommands != null ||
                            ShortcutScope.of(context) != null ||
                            widget.backgroundImagePreferences != null ||
                            widget.uiThemePreferences != null)
                          CupertinoListSection.insetGrouped(
                            header: Text(
                              chinese ? '外观与快捷键' : 'Appearance and shortcuts',
                            ),
                            children: [
                              if (widget.uiThemePreferences != null)
                                ListenableBuilder(
                                  listenable: widget.uiThemePreferences!,
                                  builder: (context, _) =>
                                      CupertinoListTile.notched(
                                        key: const ValueKey('ui-theme-picker'),
                                        leading: iconFor(
                                          CupertinoIcons.circle_lefthalf_fill,
                                          CupertinoColors.systemIndigo,
                                        ),
                                        title: Text(chinese ? '主题' : 'Theme'),
                                        subtitle: Text(
                                          widget.uiThemePreferences!.palette ==
                                                  PebblePalette.warm
                                              ? (chinese
                                                    ? '暖陶重塑'
                                                    : 'Warm terracotta')
                                              : (chinese
                                                    ? '原生深邃'
                                                    : 'Native depth'),
                                        ),
                                        trailing: const Icon(
                                          CupertinoIcons.chevron_forward,
                                          size: 14,
                                        ),
                                        onTap: widget.uiThemePreferences!.busy
                                            ? null
                                            : () => _chooseUiTheme(chinese),
                                      ),
                                ),
                              if (widget.onCommands != null)
                                CupertinoListTile.notched(
                                  key: const ValueKey(
                                    'settings-command-palette',
                                  ),
                                  leading: iconFor(
                                    CupertinoIcons.command,
                                    CupertinoColors.systemGrey,
                                  ),
                                  title: Text(
                                    chinese
                                        ? '命令与快捷键'
                                        : 'Commands and shortcuts',
                                  ),
                                  trailing: const Icon(
                                    CupertinoIcons.chevron_forward,
                                    size: 14,
                                  ),
                                  onTap: widget.onCommands,
                                ),
                              if (ShortcutScope.of(context)
                                  case final preferences?)
                                CupertinoListTile.notched(
                                  key: const ValueKey('custom-shortcuts'),
                                  leading: iconFor(
                                    CupertinoIcons.keyboard,
                                    CupertinoColors.systemGrey,
                                  ),
                                  title: Text(
                                    chinese ? '自定义快捷键' : 'Custom shortcuts',
                                  ),
                                  trailing: const Icon(
                                    CupertinoIcons.chevron_forward,
                                    size: 14,
                                  ),
                                  onTap: () =>
                                      Navigator.of(
                                        context,
                                        rootNavigator: true,
                                      ).push<void>(
                                        CupertinoPageRoute(
                                          builder: (_) => ShortcutSettingsPage(
                                            preferences: preferences,
                                          ),
                                        ),
                                      ),
                                ),
                              if (widget.backgroundImagePreferences != null)
                                CupertinoListTile.notched(
                                  key: const ValueKey(
                                    'open-appearance-settings',
                                  ),
                                  leading: iconFor(
                                    CupertinoIcons.paintbrush,
                                    CupertinoColors.systemPink,
                                  ),
                                  title: Text(
                                    chinese ? '外观设置' : 'Appearance settings',
                                  ),
                                  trailing: const Icon(
                                    CupertinoIcons.chevron_forward,
                                    size: 14,
                                  ),
                                  onTap: _busy
                                      ? null
                                      : () =>
                                            Navigator.of(
                                              context,
                                              rootNavigator: true,
                                            ).push<void>(
                                              CupertinoPageRoute(
                                                builder: (_) =>
                                                    BackgroundImageSettingsPage(
                                                      preferences: widget
                                                          .backgroundImagePreferences!,
                                                    ),
                                              ),
                                            ),
                                ),
                            ],
                          ),
                        CupertinoListSection.insetGrouped(
                          header: Text(chinese ? '同步' : 'Sync'),
                          footer: Text(
                            chinese
                                ? '按所选模式轮询各账户；离开前台或关闭开关时停止。IMAP IDLE 可用时优先推送，轮询兜底。首次授权时选择一次资料库文件夹，之后启动会自动恢复并继续同步。'
                                : 'Accounts are polled at the selected mode; leaving the foreground or switching sync off requests a stop. IMAP IDLE is used when available, with polling as a fallback. The first authorization asks for the profile folder once; later launches restore it and resume sync automatically.',
                          ),
                          children: [
                            CupertinoListTile.notched(
                              leading: iconFor(
                                CupertinoIcons.arrow_clockwise,
                                CupertinoColors.systemBlue,
                              ),
                              title: Text(
                                chinese ? '前台同步模式' : 'Foreground sync mode',
                              ),
                              subtitle: Text(
                                _actions.syncModePreferenceBusy
                                    ? (chinese ? '正在处理…' : 'Working…')
                                    : _realtimeModeLabel(
                                        _actions.realtimeMode,
                                        chinese,
                                      ),
                              ),
                              onTap:
                                  _busy ||
                                      _syncModeImportBusy ||
                                      !_actions.authorized ||
                                      _actions.syncModePreferenceBusy
                                  ? null
                                  : () => _chooseRealtimeMode(chinese),
                            ),
                            CupertinoListTile.notched(
                              leading: iconFor(
                                CupertinoIcons.refresh,
                                CupertinoColors.systemGreen,
                              ),
                              title: Text(
                                chinese ? '应用在前台时自动同步所有账户' : 'Sync all accounts while in the foreground',
                              ),
                              trailing: CupertinoSwitch(
                                key: const ValueKey('toggle-foreground-sync'),
                                applyTheme: true,
                                value: _actions.foregroundSyncEnabled,
                                onChanged:
                                    _busy ||
                                        !_actions.authorized ||
                                        (!_actions.foregroundSyncEnabled &&
                                            !_actions.canEnableForegroundSync)
                                    ? null
                                    : (enabled) {
                                        if (_actions.authorized) {
                                          _actions.setForegroundSyncEnabled(
                                            enabled,
                                          );
                                        }
                                      },
                              ),
                            ),
                            CupertinoListTile.notched(
                              key: const ValueKey('import-legacy-sync-mode'),
                              leading: iconFor(
                                CupertinoIcons.arrow_down_circle,
                                CupertinoColors.systemGrey,
                              ),
                              title: Text(
                                _syncModeImportBusy
                                    ? (chinese ? '正在导入…' : 'Importing…')
                                    : (chinese
                                          ? '导入旧版同步模式'
                                          : 'Import legacy sync mode'),
                              ),
                              subtitle: Text(
                                chinese ? '选择旧版 Pebble 导出的 JSON；已有设置不覆盖。' : 'Select the JSON exported by legacy Pebble. Existing settings are preserved.',
                              ),
                              onTap:
                                  _busy ||
                                      _syncModeImportBusy ||
                                      !_actions.authorized ||
                                      _actions.syncModePreferenceBusy
                                  ? null
                                  : () => _importLegacySyncMode(chinese),
                            ),
                          ],
                        ),
                        if (_syncModeImportStatus != null)
                          note(
                            Semantics(
                              liveRegion: true,
                              child: Text(_syncModeImportStatus!),
                            ),
                          ),
                        if (_actions.authorized) ...[
                          note(
                            Semantics(
                              liveRegion: true,
                              child: Text(_syncModeStatusLabel(chinese)),
                            ),
                          ),
                          if (_actions.syncModePreferenceStatus ==
                                  SyncModePreferenceStatus.loadError ||
                              _actions.syncModePreferenceStatus ==
                                  SyncModePreferenceStatus.saveError)
                            CupertinoButton(
                              key: const ValueKey('retry-sync-mode-preference'),
                              onPressed: _actions.syncModePreferenceBusy
                                  ? null
                                  : () async {
                                      try {
                                        await _actions
                                            .retrySyncModePreference();
                                      } catch (_) {}
                                    },
                              child: Text(
                                chinese ? '重试同步设置' : 'Retry sync settings',
                              ),
                            ),
                        ],
                        if (_actions.foregroundSyncEnabled &&
                            (_actions.foregroundSyncRunning ||
                                _actions.foregroundSyncFailed))
                          note(
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                _actions.foregroundSyncRunning
                                    ? (chinese
                                          ? '正在同步账户…'
                                          : 'Syncing accounts…')
                                    : (chinese
                                          ? '部分账户未能完成同步，将在下次前台检查时重试。'
                                          : 'Some accounts did not finish syncing. The next foreground check will retry.'),
                              ),
                            ),
                          ),
                        if (_actions.foregroundSyncEnabled &&
                            _actions.imapIdleAccountCount > 0)
                          note(
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                chinese
                                    ? 'IMAP IDLE 可用：${_actions.imapIdleAccountCount} 个账户；保留定时轮询兜底。'
                                    : 'IMAP IDLE available for ${_actions.imapIdleAccountCount} accounts; polling remains as a fallback.',
                              ),
                            ),
                          ),
                        CupertinoListSection.insetGrouped(
                          header: Text(chinese ? '通知' : 'Notifications'),
                          footer: Text(
                            chinese
                                ? '仅显示新邮件数量，不含发件人、主题或正文；历史邮件回填不提醒。开启后会记住，重新打开自动恢复。'
                                : 'Only a new mail count is shown, without senders, subjects or message text. History downloads stay silent. Once enabled it is remembered and restored on reopen.',
                          ),
                          children: [
                            CupertinoListTile.notched(
                              leading: iconFor(
                                CupertinoIcons.bell,
                                CupertinoColors.systemRed,
                              ),
                              title: Text(
                                chinese ? '新邮件系统通知' : 'New mail notifications',
                              ),
                              trailing: CupertinoSwitch(
                                key: const ValueKey(
                                  'toggle-mail-notifications',
                                ),
                                applyTheme: true,
                                value: _actions.notificationsEnabled,
                                onChanged:
                                    _busy ||
                                        _notificationBusy ||
                                        _pushPermissionBusy ||
                                        !_actions.authorized ||
                                        !_actions.notificationsSupported
                                    ? null
                                    : _toggleNotifications,
                              ),
                            ),
                            CupertinoListTile.notched(
                              key: const ValueKey('test-mail-notification'),
                              leading: iconFor(
                                CupertinoIcons.paperplane,
                                CupertinoColors.systemGrey,
                              ),
                              title: Text(
                                _notificationTestBusy
                                    ? (chinese
                                          ? '正在请求测试通知…'
                                          : 'Requesting test notification…')
                                    : (chinese ? '测试通知' : 'Test notification'),
                              ),
                              onTap:
                                  _busy ||
                                      _notificationBusy ||
                                      _notificationTestBusy ||
                                      !_actions.authorized ||
                                      !_actions.notificationsEnabled ||
                                      !_actions.notificationsSupported
                                  ? null
                                  : () => _testNotification(chinese),
                            ),
                          ],
                        ),
                        if (_notificationTestSucceeded != null)
                          note(
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                _notificationTestSucceeded!
                                    ? (chinese
                                          ? '已向系统提交通知测试请求，是否显示由系统通知设置决定。'
                                          : 'Test notification submitted. Display depends on system notification settings.')
                                    : (chinese
                                          ? '未能请求测试通知，请检查系统权限或重新开启本次会话通知。'
                                          : 'The test notification could not be requested. Check system permissions or enable session notifications again.'),
                              ),
                            ),
                          ),
                        if (_notificationBusy)
                          const Padding(
                            padding: EdgeInsets.all(12),
                            child: CupertinoActivityIndicator(),
                          ),
                        if (_actions.notificationsFailed)
                          note(
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                chinese ? '通知不可用。请检查系统通知权限，再重新开启。邮件同步不受影响。' : 'Notifications are unavailable. Check system notification permissions, then enable again. Mail sync is unaffected.',
                              ),
                            ),
                          ),
                        if (_actions.notificationPermission ==
                            NotificationPermissionStatus.denied)
                          note(
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                chinese ? '系统已拒绝通知权限，请在系统设置中允许 Pebble 通知。' : 'System notification permission is denied. Allow Pebble notifications in system settings.',
                              ),
                            ),
                          ),
                        if (_actions.notificationsSupported) ...[
                          CupertinoListSection.insetGrouped(
                            header: Text(chinese ? '推送' : 'Push'),
                            footer: Text(
                              chinese
                                  ? '这里只读取或请求系统通知权限，不会注册设备、上传令牌或修改推送服务器设置。'
                                  : 'This only reads or requests system notification permission. It does not register a device, upload a token, or change push-server settings.',
                            ),
                            children: [
                              CupertinoListTile.notched(
                                title: Text(chinese ? '系统状态' : 'System status'),
                                subtitle: Text(
                                  _pushPermissionLabel(
                                    _pushPermission,
                                    chinese,
                                  ),
                                ),
                              ),
                              CupertinoListTile.notched(
                                key: const ValueKey('check-push-permission'),
                                title: Text(
                                  chinese ? '读取推送权限' : 'Read push permission',
                                ),
                                onTap: _pushPermissionBusy || _notificationBusy
                                    ? null
                                    : () => _readPushPermission(request: false),
                              ),
                              CupertinoListTile.notched(
                                key: const ValueKey('request-push-permission'),
                                title: Text(
                                  chinese
                                      ? '请求推送权限'
                                      : 'Request push permission',
                                ),
                                onTap: _pushPermissionBusy || _notificationBusy
                                    ? null
                                    : () => _readPushPermission(request: true),
                              ),
                              CupertinoListTile.notched(
                                key: const ValueKey('open-push-settings'),
                                title: Text(
                                  chinese ? '推送服务器设置' : 'Push server settings',
                                ),
                                trailing: const Icon(
                                  CupertinoIcons.chevron_forward,
                                  size: 14,
                                ),
                                onTap: _busy
                                    ? null
                                    : () =>
                                          Navigator.of(
                                            context,
                                            rootNavigator: true,
                                          ).push<void>(
                                            CupertinoPageRoute(
                                              builder: (_) => PushSettingsPage(
                                                actions: _actions,
                                              ),
                                            ),
                                          ),
                              ),
                            ],
                          ),
                          if (_pushPermissionBusy)
                            const Padding(
                              padding: EdgeInsets.all(12),
                              child: CupertinoActivityIndicator(),
                            ),
                        ],
                        if (widget.remoteImagePreferences != null)
                          CupertinoListSection.insetGrouped(
                            header: Text(chinese ? '阅读' : 'Reading'),
                            children: [
                              ListenableBuilder(
                                listenable: widget.remoteImagePreferences!,
                                builder: (context, _) =>
                                    CupertinoListTile.notched(
                                      leading: iconFor(
                                        CupertinoIcons.photo,
                                        CupertinoColors.systemPink,
                                      ),
                                      title: Text(
                                        chinese
                                            ? '始终加载远程图片'
                                            : 'Always load remote images',
                                      ),
                                      subtitle: Text(
                                        chinese ? '打开邮件时自动加载远程图片；跟踪像素仍会被拦截。' : 'Remote images load automatically when you open a message; tracking pixels are still blocked.',
                                      ),
                                      trailing: CupertinoSwitch(
                                        key: const ValueKey(
                                          'always-load-remote-images',
                                        ),
                                        applyTheme: true,
                                        value: widget
                                            .remoteImagePreferences!
                                            .alwaysLoad,
                                        onChanged:
                                            widget.remoteImagePreferences!.busy
                                            ? null
                                            : (value) => widget
                                                  .remoteImagePreferences!
                                                  .setAlwaysLoad(value),
                                      ),
                                    ),
                              ),
                            ],
                          ),
                        CupertinoListSection.insetGrouped(
                          header: Text(
                            chinese ? '账户与服务' : 'Accounts and services',
                          ),
                          children: [
                            CupertinoListTile.notched(
                              key: const ValueKey('open-account-names'),
                              leading: iconFor(
                                CupertinoIcons.person_crop_circle,
                                CupertinoColors.systemBlue,
                              ),
                              title: Text(
                                chinese
                                    ? '账户名称与标签'
                                    : 'Account names and labels',
                              ),
                              trailing: const Icon(
                                CupertinoIcons.chevron_forward,
                                size: 14,
                              ),
                              onTap: () =>
                                  Navigator.of(
                                    context,
                                    rootNavigator: true,
                                  ).push<void>(
                                    CupertinoPageRoute(
                                      builder: (context) => AccountNamesPage(
                                        loadAccounts: widget.loadAccounts,
                                        actions: widget.actions,
                                      ),
                                    ),
                                  ),
                            ),
                            CupertinoListTile.notched(
                              key: const ValueKey('open-profile-management'),
                              leading: iconFor(
                                CupertinoIcons.lock_shield,
                                CupertinoColors.systemPurple,
                              ),
                              title: Text(
                                chinese ? '隐私、规则、代理与待处理操作' : 'Privacy, rules, proxy and pending operations',
                              ),
                              trailing: const Icon(
                                CupertinoIcons.chevron_forward,
                                size: 14,
                              ),
                              onTap: _busy
                                  ? null
                                  : () =>
                                        Navigator.of(
                                          context,
                                          rootNavigator: true,
                                        ).push<void>(
                                          CupertinoPageRoute(
                                            builder: (_) =>
                                                ProfileManagementPage(
                                                  actions: _actions,
                                                ),
                                          ),
                                        ),
                            ),
                            CupertinoListTile.notched(
                              key: const ValueKey('open-backup-settings'),
                              leading: iconFor(
                                CupertinoIcons.cloud,
                                CupertinoColors.systemTeal,
                              ),
                              title: Text(
                                chinese
                                    ? '设置备份与 WebDAV'
                                    : 'Settings backups and WebDAV',
                              ),
                              trailing: const Icon(
                                CupertinoIcons.chevron_forward,
                                size: 14,
                              ),
                              onTap: _busy
                                  ? null
                                  : () =>
                                        Navigator.of(
                                          context,
                                          rootNavigator: true,
                                        ).push<void>(
                                          CupertinoPageRoute(
                                            builder: (_) =>
                                                BackupPage(actions: _actions),
                                          ),
                                        ),
                            ),
                            for (final ai in [true, false])
                              CupertinoListTile.notched(
                                leading: iconFor(
                                  ai
                                      ? CupertinoIcons.sparkles
                                      : CupertinoIcons.globe,
                                  ai
                                      ? CupertinoColors.systemIndigo
                                      : CupertinoColors.systemGreen,
                                ),
                                title: Text(
                                  ai
                                      ? (chinese
                                            ? 'AI 助手设置'
                                            : 'AI assistant settings')
                                      : (chinese
                                            ? '翻译服务设置'
                                            : 'Translation settings'),
                                ),
                                trailing: const Icon(
                                  CupertinoIcons.chevron_forward,
                                  size: 14,
                                ),
                                onTap: _busy
                                    ? null
                                    : () =>
                                          Navigator.of(
                                            context,
                                            rootNavigator: true,
                                          ).push<void>(
                                            CupertinoPageRoute(
                                              builder: (_) =>
                                                  ServiceSettingsPage(
                                                    actions: _actions,
                                                    ai: ai,
                                                  ),
                                            ),
                                          ),
                              ),
                          ],
                        ),
                        if (desktopBackgroundMode.supported)
                          CupertinoListSection.insetGrouped(
                            header: Text(
                              chinese ? '窗口与系统托盘' : 'Window and system tray',
                            ),
                            children: [
                              CupertinoListTile.notched(
                                leading: iconFor(
                                  CupertinoIcons.tray,
                                  CupertinoColors.systemGrey,
                                ),
                                title: Text(
                                  chinese
                                      ? '关闭窗口时保留应用运行'
                                      : 'Keep running when the window closes',
                                ),
                                subtitle: Text(
                                  chinese ? '从系统托盘重新打开，或在托盘菜单中退出。' : 'Reopen from the system tray, or choose Quit there to exit.',
                                ),
                                trailing: CupertinoSwitch(
                                  key: const ValueKey('close-to-background'),
                                  applyTheme: true,
                                  value: desktopBackgroundMode.enabled,
                                  onChanged:
                                      !desktopBackgroundMode.ready ||
                                          _desktopPreferenceImportBusy ||
                                          desktopBackgroundMode.busy
                                      ? null
                                      : _setCloseToBackground,
                                ),
                              ),
                              CupertinoListTile.notched(
                                leading: iconFor(
                                  CupertinoIcons.eye_slash,
                                  CupertinoColors.systemGrey,
                                ),
                                title: Text(
                                  chinese ? '启动时隐藏到托盘' : 'Start hidden to tray',
                                ),
                                subtitle: Text(
                                  chinese ? '下次启动时生效；托盘不可用时显示窗口。' : 'Applies next launch; the window stays visible if the tray is unavailable.',
                                ),
                                trailing: CupertinoSwitch(
                                  key: const ValueKey('start-hidden-to-tray'),
                                  applyTheme: true,
                                  value:
                                      desktopBackgroundMode.startHiddenToTray,
                                  onChanged:
                                      !desktopBackgroundMode.ready ||
                                          desktopBackgroundMode.busy ||
                                          _desktopPreferenceImportBusy
                                      ? null
                                      : _setStartHiddenToTray,
                                ),
                              ),
                              CupertinoListTile.notched(
                                key: const ValueKey(
                                  'import-legacy-desktop-behavior',
                                ),
                                leading: iconFor(
                                  CupertinoIcons.arrow_down_circle,
                                  CupertinoColors.systemGrey,
                                ),
                                title: Text(
                                  _desktopPreferenceImportBusy
                                      ? (chinese ? '正在导入…' : 'Importing…')
                                      : (chinese
                                            ? '导入旧版窗口行为'
                                            : 'Import legacy window behavior'),
                                ),
                                subtitle: Text(
                                  chinese ? '选择旧版 Pebble 导出的 JSON；已有设置逐项保留。' : 'Select the legacy Pebble JSON export. Existing settings are preserved individually.',
                                ),
                                onTap:
                                    _desktopPreferenceImportBusy ||
                                        !desktopBackgroundMode.ready ||
                                        desktopBackgroundMode.busy
                                    ? null
                                    : () =>
                                          _importLegacyDesktopBehavior(chinese),
                              ),
                            ],
                          ),
                        if (_desktopPreferenceFailed)
                          note(
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                chinese ? '窗口偏好未能保存；请检查系统托盘后重试。' : 'Window preferences could not be saved. Check the system tray and retry.',
                              ),
                            ),
                          ),
                        if (_desktopPreferenceImportStatus != null)
                          note(
                            Semantics(
                              liveRegion: true,
                              child: Text(_desktopPreferenceImportStatus!),
                            ),
                          ),
                        CupertinoListSection.insetGrouped(
                          header: Text(chinese ? '关于' : 'About'),
                          children: [
                            CupertinoListTile.notched(
                              key: const ValueKey('open-about-checks'),
                              leading: iconFor(
                                CupertinoIcons.info_circle,
                                CupertinoColors.systemGrey,
                              ),
                              title: Text(
                                chinese ? '关于与检查' : 'About and checks',
                              ),
                              trailing: const Icon(
                                CupertinoIcons.chevron_forward,
                                size: 14,
                              ),
                              onTap: () =>
                                  Navigator.of(
                                    context,
                                    rootNavigator: true,
                                  ).push<void>(
                                    CupertinoPageRoute(
                                      builder: (_) => const AboutPage(),
                                    ),
                                  ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _setCloseToBackground(bool enabled) async {
    setState(() => _desktopPreferenceFailed = false);
    try {
      await desktopBackgroundMode.setEnabled(enabled);
    } catch (_) {
      if (mounted) setState(() => _desktopPreferenceFailed = true);
    }
  }

  Future<void> _setStartHiddenToTray(bool value) async {
    setState(() => _desktopPreferenceFailed = false);
    try {
      await desktopBackgroundMode.setStartHiddenToTray(value);
    } catch (_) {
      if (mounted) setState(() => _desktopPreferenceFailed = true);
    }
  }

  Future<void> _openDefaultMailSettings() async {
    if (_defaultMailSettingsBusy) return;
    setState(() {
      _defaultMailSettingsBusy = true;
      _defaultMailSettingsFailed = false;
    });
    try {
      await openDefaultMailSettings();
    } catch (_) {
      if (mounted) setState(() => _defaultMailSettingsFailed = true);
    } finally {
      if (mounted) setState(() => _defaultMailSettingsBusy = false);
    }
  }

  String _realtimeModeLabel(RealtimeMode mode, bool chinese) => switch (mode) {
    RealtimeMode.realtime => chinese ? '快速轮询（15 秒）' : 'Fast polling (15 sec)',
    RealtimeMode.balanced => chinese ? '均衡（1 分钟）' : 'Balanced (1 min)',
    RealtimeMode.battery => chinese ? '省电（5 分钟）' : 'Battery (5 min)',
    RealtimeMode.manual => chinese ? '手动' : 'Manual',
  };

  String _syncModeStatusLabel(bool chinese) =>
      switch (_actions.syncModePreferenceStatus) {
        SyncModePreferenceStatus.loading =>
          chinese ? '正在读取此资料库的同步模式…' : 'Loading this profile’s sync mode…',
        SyncModePreferenceStatus.saving =>
          chinese ? '正在保存此资料库的同步模式…' : 'Saving this profile’s sync mode…',
        SyncModePreferenceStatus.loadError =>
          chinese ? '无法读取已保存的同步模式。请选择模式或重试，自动同步仍关闭。' : 'Saved sync mode could not be loaded. Choose a mode or retry; automatic sync stays off.',
        SyncModePreferenceStatus.saveError =>
          chinese ? '当前同步模式仅本次会话有效，保存失败；可重试。' : 'This sync mode is temporary for this session because saving failed. Retry to keep it.',
        SyncModePreferenceStatus.ready || SyncModePreferenceStatus.saved =>
          chinese ? '同步模式按此设备的资料库保存；授权被记住后，启动时自动恢复同步。' : 'The mode is saved for this profile on this device; once editing authorization is remembered, sync resumes automatically at launch.',
      };

  String _pushPermissionLabel(
    NotificationPermissionStatus status,
    bool chinese,
  ) => switch (status) {
    NotificationPermissionStatus.notDetermined =>
      chinese ? '未决定' : 'Not determined',
    NotificationPermissionStatus.denied => chinese ? '已拒绝' : 'Denied',
    NotificationPermissionStatus.authorized => chinese ? '已允许' : 'Authorized',
    NotificationPermissionStatus.provisional =>
      chinese ? '临时允许' : 'Provisional',
    NotificationPermissionStatus.ephemeral => chinese ? '临时会话' : 'Ephemeral',
    NotificationPermissionStatus.unknown => chinese ? '未知' : 'Unknown',
  };

  Future<void> _chooseUiTheme(bool chinese) async {
    final preferences = widget.uiThemePreferences;
    if (preferences == null) return;
    final selected = await showCupertinoModalPopup<PebblePalette>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: Text(chinese ? '主题' : 'Theme'),
        actions: [
          for (final palette in PebblePalette.values)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context, palette),
              child: Text(
                palette == PebblePalette.warm
                    ? (chinese ? '暖陶重塑' : 'Warm terracotta')
                    : (chinese ? '原生深邃' : 'Native depth'),
              ),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: Text(chinese ? '取消' : 'Cancel'),
        ),
      ),
    );
    if (selected == null || !mounted) return;
    await preferences.setPalette(selected);
  }

  Future<void> _chooseRealtimeMode(bool chinese) async {
    final source = _actions;
    final generation = source.authorizationGeneration;
    final selected = await showCupertinoModalPopup<RealtimeMode>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: Text(chinese ? '前台同步模式' : 'Foreground sync mode'),
        actions: [
          for (final mode in RealtimeMode.values)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context, mode),
              child: Text(_realtimeModeLabel(mode, chinese)),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: Text(chinese ? '取消' : 'Cancel'),
        ),
      ),
    );
    if (selected == null ||
        !mounted ||
        !identical(source, _actions) ||
        !source.authorized ||
        generation != source.authorizationGeneration) {
      return;
    }
    try {
      await source.setRealtimeMode(selected);
    } catch (_) {
      // Authorization may be revoked while the sheet is open.
    }
  }
}
