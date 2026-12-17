import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'pebble_tokens.dart';

import 'pebble_secondary.dart';
import 'deep_settings_layout.dart';
import 'mail_actions.dart';
import 'profile_editing_consent.dart';
import 'profile_accounts.dart';
import 'pebble_form.dart';
import 'rust_api.dart';
import 'gmail_beta_page.dart';

enum _PushOperation { register, watches, unregister, forgetQuarantine }

class PushSettingsPage extends StatefulWidget {
  const PushSettingsPage({
    super.key,
    required this.actions,
    this.loadGmailAccounts = loadProfileSyncAccounts,
    this.gmailBetaSupported,
  });
  final ProfileMailActions actions;
  final LoadSyncAccounts loadGmailAccounts;
  // Widget tests exercise this native route without opening a real profile.
  final bool? gmailBetaSupported;

  @override
  State<PushSettingsPage> createState() => _PushSettingsPageState();
}

class _PushSettingsPageState extends State<PushSettingsPage> {
  late final _actions = widget.actions;
  final _serverUrl = TextEditingController();
  PushSettings? _settings;
  String? _directory;
  String? _status;
  var _quarantinedWatches = 0;
  var _enabled = false;
  var _busy = false;
  var _authorized = false;
  var _invalid = false;
  var _allowPop = false;

  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current =>
      mounted &&
      !_invalid &&
      identical(_actions, widget.actions) &&
      (!_authorized || _actions.authorized);
  bool get _dirty =>
      _settings != null &&
      (_enabled != _settings!.enabled ||
          _serverUrl.text != _settings!.serverUrl);
  bool get _writeCurrent => _current && _authorized && _actions.authorized;
  bool get _ready => _writeCurrent && !_busy;
  bool get _showGmailBeta =>
      widget.gmailBetaSupported ??
      (const bool.fromEnvironment('PEBBLE_GMAIL_INVITE_BETA') &&
          Platform.isIOS);

  @override
  void initState() {
    super.initState();
    _actions.addListener(_sessionChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _actions.authorized) _load();
    });
  }

  @override
  void dispose() {
    _actions.removeListener(_sessionChanged);
    _serverUrl.dispose();
    super.dispose();
  }

  void _sessionChanged() {
    if (!mounted || _invalid || !_authorized || _actions.authorized) return;
    setState(() {
      _authorized = false;
      _settings = null;
      _quarantinedWatches = 0;
      _enabled = false;
      _serverUrl.clear();
      _status = null;
    });
  }

  Future<void> _openGmailBeta() async {
    if (!mounted || _busy || _dirty) return;
    try {
      final expected = await _actions.loadDirectory();
      if (!mounted || _busy || _dirty || !identical(_actions, widget.actions)) {
        return;
      }
      await Navigator.of(context).push<void>(
        CupertinoPageRoute(
          builder: (_) => GmailBetaPage(
            directory: expected,
            loadAccounts: widget.loadGmailAccounts,
          ),
        ),
      );
    } catch (_) {
      if (mounted) {
        setState(
          () => _status = _zh
              ? '暂时无法读取当前资料库。'
              : 'The current library could not be read.',
        );
      }
    }
  }

  Future<void> _load({bool userRequested = false}) async {
    if (!_current || _busy || (!userRequested && !_actions.authorized)) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final directory = await _actions.loadDirectory();
      if (!mounted || !_current) return;
      if (_directory != null && directory != _directory) {
        setState(() => _invalid = true);
        return;
      }
      _directory = directory;
      if (userRequested) {
        if (!await allowProfileChanges(
          context: context,
          actions: _actions,
          directory: directory,
          isCurrent: () => _current,
          onUnavailable: () => setState(
            () => _status = _zh ? '编辑权限未能建立；未更改普通推送设置。' : 'Editing could not start. Ordinary push settings were not changed.',
          ),
        )) {
          return;
        }
      } else if (!_actions.authorized) {
        return;
      }
      if (!mounted || !_current || !_actions.authorized) return;
      _authorized = true;
      final settings = await _actions.pushSettings(
        directory: directory,
        isCurrent: () => _writeCurrent,
      );
      if (!mounted || !_writeCurrent) return;
      var quarantined = 0;
      try {
        quarantined = await _actions.pushQuarantinedWatchCount(
          directory: directory,
          isCurrent: () => _writeCurrent,
        );
      } catch (_) {
        // The count is advisory; settings stay usable without it.
      }
      if (!mounted || !_writeCurrent) return;
      setState(() {
        _settings = settings;
        _quarantinedWatches = quarantined;
        _serverUrl.text = settings.serverUrl;
        _enabled = settings.enabled;
      });
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh ? '无法读取推送设置，请检查资料库权限后重试。' : 'Push settings could not be loaded. Check profile access and retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    final expected = _settings;
    if (!_ready || expected == null || !_dirty) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final saved = await _actions.savePushSettings(
        directory: _directory!,
        expected: expected,
        enabled: _enabled,
        serverUrl: _serverUrl.text,
        isCurrent: () => _writeCurrent,
      );
      if (!mounted || !_writeCurrent) return;
      setState(() {
        _settings = saved;
        _serverUrl.text = saved.serverUrl;
        _enabled = saved.enabled;
        _status = _zh ? '推送设置已保存。' : 'Push settings saved.';
      });
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh ? '推送设置未保存；请检查 HTTPS 地址或重新加载后重试。' : 'Push settings were not saved. Check the HTTPS URL or reload and retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _close() async {
    if (_busy || _allowPop) return;
    if (_dirty) {
      final discard = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(_zh ? '放弃未保存的设置？' : 'Discard unsaved settings?'),
          content: Text(
            _zh
                ? '推送服务器地址和启用状态尚未保存。'
                : 'The push server URL and enabled state have not been saved.',
          ),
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
      if (discard != true || !_current) return;
    }
    if (mounted) {
      setState(() => _allowPop = true);
      Navigator.pop(context);
    }
  }

  Future<void> _operate(_PushOperation operation) async {
    final expected = _settings;
    if (!_ready || _dirty || expected == null) return;
    final title = switch (operation) {
      _PushOperation.register => _zh ? '注册此设备？' : 'Register this device?',
      _PushOperation.watches => _zh ? '同步邮箱监听？' : 'Sync mailbox watches?',
      _PushOperation.unregister =>
        _zh ? '移除此设备的推送注册？' : 'Remove this device registration?',
      _PushOperation.forgetQuarantine =>
        _zh ? '不再跟踪无法处理的监听？' : 'Stop tracking unmanageable watches?',
    };
    final explanation = switch (operation) {
      _PushOperation.register =>
        _zh
            ? '将向下方服务器发送系统设备令牌、设备标识和应用标识。仅注册设备不会授权上传邮箱登录凭据；已确认的邮箱监听会在授权会话中继续更新。'
            : 'Send the OS device token, device ID and app ID to the server below. Device registration alone does not authorize mailbox credential uploads; previously confirmed watches can continue updating in an authorized session.',
      _PushOperation.watches =>
        _zh
            ? '将向下方服务器发送此资料库内所有邮箱的地址及监听信息。Outlook、IMAP 和 POP3 邮箱还会发送登录令牌或密码，以便服务器监听新邮件。确认后，新增邮箱及凭据变更也会在授权会话中自动上传，并定期更新监听。关闭推送、更换服务器或移除注册会停止自动上传；重新开启后需再次确认同步。若中继支持清单接口，还会分页检查本设备的监听标识，并排队移除此资料库中已不存在的监听；扫描可在授权会话中继续。仅在信任此服务器时继续。'
            : 'Send all mailbox addresses and watch information in this profile to the server below. Outlook, IMAP and POP3 also send login tokens or passwords so the relay can watch for mail. After confirmation, new mailboxes and changed credentials also upload automatically in an authorized session, with periodic watch updates. Disabling push, changing servers or removing registration stops automatic uploads; re-enabling requires another confirmed sync. If supported by the relay, also list watch IDs for this device and queue removal of watches absent from this profile. This scan can continue in an authorized session. Continue only if you trust this server.',
      _PushOperation.unregister =>
        _zh ? '服务器确认删除后，将移除此设备及其邮箱监听，并清除本机推送注册。邮箱和邮件会保留。连接失败时会保留注册信息供重试。' : 'After the server confirms deletion, remove this device and its watches and clear local push registration. Keep accounts and mail. Connection failures retain the registration for retry.',
      _PushOperation.forgetQuarantine =>
        _zh
            ? '这些监听标识由旧版客户端创建，格式无法被当前版本安全处理，因此不能自动删除。本机将不再跟踪它们；服务器上的记录仍绑定此设备注册，移除设备注册时会一并结束。'
            : 'These watch IDs were created by an older client in a format this version cannot address safely, so they cannot be removed automatically. This device stops tracking them; the server records stay bound to this device registration and end when it is removed.',
    };
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final confirmed = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(title),
          content: Column(
            children: [
              Text(explanation),
              const SizedBox(height: 12),
              Text(expected.serverUrl, textDirection: TextDirection.ltr),
            ],
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(_zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              isDestructiveAction: operation == _PushOperation.unregister,
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(_zh ? '继续' : 'Continue'),
            ),
          ],
        ),
      );
      if (confirmed != true || !_writeCurrent) return;
      final PushSettings saved;
      final String status;
      switch (operation) {
        case _PushOperation.register:
          saved = await _actions.registerPushDevice(
            directory: _directory!,
            expected: expected,
            isCurrent: () => _writeCurrent,
          );
          status = _zh ? '设备已注册；可继续同步邮箱监听。' : 'Device registered. Sync mailbox watches to connect your accounts.';
        case _PushOperation.watches:
          final result = await _actions.syncPushWatches(
            directory: _directory!,
            expected: expected,
            isCurrent: () => _writeCurrent,
          );
          if (!mounted || !_writeCurrent) return;
          saved = await _actions.pushSettings(
            directory: _directory!,
            isCurrent: () => _writeCurrent,
          );
          status = _zh
              ? '已同步 ${result.syncedCount} 个邮箱；${result.failedCount} 个失败。'
              : '${result.syncedCount} mailbox watches synced; ${result.failedCount} failed.';
        case _PushOperation.unregister:
          saved = await _actions.unregisterPushDevice(
            directory: _directory!,
            expected: expected,
            isCurrent: () => _writeCurrent,
          );
          status = _zh ? '设备推送注册已移除。' : 'Device push registration removed.';
        case _PushOperation.forgetQuarantine:
          await _actions.forgetQuarantinedPushWatches(
            directory: _directory!,
            isCurrent: () => _writeCurrent,
          );
          if (!mounted || !_writeCurrent) return;
          saved = await _actions.pushSettings(
            directory: _directory!,
            isCurrent: () => _writeCurrent,
          );
          status = _zh
              ? '已停止跟踪无法处理的监听。'
              : 'Unmanageable watches are no longer tracked.';
      }
      if (!mounted || !_writeCurrent) return;
      setState(() {
        _settings = saved;
        if (operation == _PushOperation.forgetQuarantine) {
          _quarantinedWatches = 0;
        }
        _enabled = saved.enabled;
        _serverUrl.text = saved.serverUrl;
        _status = status;
      });
    } catch (_) {
      if (_current) {
        setState(
          () => _status = switch (operation) {
            _PushOperation.register => _zh ? '设备注册未完成，请检查系统权限并重新加载后重试。' : 'Registration did not finish. Check OS permission, reload and retry.',
            _PushOperation.watches => _zh ? '监听同步未完成，部分邮箱可能已同步；请重新加载后重试。' : 'Watch sync did not finish. Some watches may have been saved; reload and retry.',
            _PushOperation.unregister => _zh ? '未确认设备删除，已保留注册信息供重试。' : 'Device removal was not confirmed. Registration was retained for retry.',
            _PushOperation.forgetQuarantine =>
              _zh
                  ? '未能停止跟踪，请重新加载后重试。'
                  : 'Tracking could not be cleared. Reload and retry.',
          },
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _allowPop || (!_busy && !_dirty),
    onPopInvokedWithResult: (popped, _) {
      if (!popped) _close();
    },
    child: PebbleWorkspacePage(
      area: PebbleArea.device,
      navigationBar: CupertinoNavigationBar(
        middle: Text(_zh ? '推送设置' : 'Push settings'),
        trailing: CupertinoButton(
          foregroundColor: CupertinoTheme.of(context).primaryColor,
          padding: EdgeInsets.zero,
          onPressed: _busy ? null : _close,
          child: Text(
            _zh ? '完成' : 'Done',
            style: TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
      ),
      child: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ToolTitle(
                      _zh ? '后台新邮件提醒' : 'Background mail alerts',
                      _zh ? '先保存中继地址，再注册此设备并同步邮箱监听。仅新来信触发提醒。' : 'Save the relay, register this device, then sync its mailbox watches. Only incoming mail triggers alerts.',
                      icon: CupertinoIcons.bell,
                    ),
                    if (_showGmailBeta)
                      CupertinoListTile(
                        leading: const Icon(CupertinoIcons.bell),
                        title: Text(_zh ? 'Gmail 锁屏提醒试用' : 'Gmail alerts beta'),
                        subtitle: Text(
                          _zh ? '独立于普通推送，不需要打开资料库编辑权限。' : 'Independent of ordinary push. No library editing required.',
                        ),
                        trailing: const Icon(CupertinoIcons.chevron_forward),
                        key: const ValueKey('open-gmail-invite-beta'),
                        onTap: _busy || _dirty ? null : _openGmailBeta,
                      ),
                    if (_settings == null && !_busy)
                      pebblePrimaryButton(
                        context,
                        key: const ValueKey('manage-ordinary-push'),
                        onPressed: _invalid
                            ? null
                            : () => _load(userRequested: true),
                        child: Text(_zh ? '管理普通推送' : 'Manage ordinary push'),
                      ),
                    if (_settings != null) ...[
                      PebbleSectionCaption(
                        _zh ? '连接中继' : 'Connect the relay',
                      ),
                      CupertinoListTile.notched(
                        title: Text(_zh ? '启用推送' : 'Enable push'),
                        trailing: CupertinoSwitch(
                          key: const ValueKey('push-enabled'),
                          value: _enabled,
                          onChanged: _ready
                              ? (value) => setState(() => _enabled = value)
                              : null,
                        ),
                      ),
                      PebbleFormField(
                        fieldKey: const ValueKey('push-server-url'),
                        controller: _serverUrl,
                        label: _zh ? '推送服务器 HTTPS 地址' : 'Push server HTTPS URL',
                        placeholder: 'https://push.example.com',
                        enabled: _ready,
                        keyboardType: TextInputType.url,
                        textDirection: TextDirection.ltr,
                        onChanged: (_) => setState(() => _status = null),
                      ),
                      const SizedBox(height: 12),
                      SettingsDisclosure(
                        label: _zh
                            ? '更换服务器或停用时会怎样？'
                            : 'What happens when the relay changes?',
                        summary: null,
                        children: [
                          Text(
                            _zh
                                ? '服务器地址更改会清除旧注册凭据，并取消尚未完成的清单扫描；已记录的清理任务仍使用原中继。保存设置后，单独注册设备并同步邮箱监听。关闭此开关只停止新的监听同步；要移除服务器上的设备及监听，请使用移除注册。'
                                : 'Changing the server clears its saved registration secret and cancels unfinished inventory discovery; recorded removals keep their original relay. After saving, register the device and sync mailbox watches separately. Disabling stops new watch syncs; use Remove registration to delete the device and watches on the server.',
                          ),
                        ],
                      ),
                      if (_settings != null) ...[
                        PebbleSectionCaption(
                          _zh ? '设备注册' : 'Device registration',
                        ),
                        CupertinoListSection.insetGrouped(
                  backgroundColor: CupertinoColors.transparent,
                  decoration:BoxDecoration(color:PebbleColors.card.resolveFrom(context),borderRadius:BorderRadius.circular(PebbleRadius.card)),
                          header: Text(_zh ? '设备状态' : 'Device status'),
                          children: [
                            CupertinoListTile.notched(
                              title: Text(
                                _zh ? '服务器注册' : 'Server registration',
                              ),
                              additionalInfo: Text(
                                _settings!.registered
                                    ? (_zh ? '已注册' : 'Registered')
                                    : (_zh ? '未注册' : 'Not registered'),
                              ),
                            ),
                            CupertinoListTile.notched(
                              title: Text(_zh ? '系统令牌' : 'System token'),
                              additionalInfo: Text(
                                _settings!.hasPushToken
                                    ? (_zh ? '已保存' : 'Saved')
                                    : (_zh ? '未保存' : 'Not saved'),
                              ),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 12),
                      pebblePrimaryButton(
                        context,
                        key: const ValueKey('save-push-settings'),
                        onPressed: _ready && _dirty ? _save : null,
                        child: Text(_zh ? '保存推送设置' : 'Save push settings'),
                      ),
                      if (_settings != null) ...[
                        const SizedBox(height: 12),
                        if (_actions.pushRegistrationSupported)
                          CupertinoButton(
                            key: const ValueKey('register-push-device'),
                            onPressed: _ready && !_dirty && _settings!.enabled
                                ? () => _operate(_PushOperation.register)
                                : null,
                            child: Text(
                              _zh
                                  ? '注册或更新此设备'
                                  : 'Register or update this device',
                            ),
                          )
                        else
                          Text(
                            _zh ? '当前设备尚不支持原生推送令牌注册；iOS 和 Android 已接通。' : 'Native token registration is currently connected on iOS and Android.',
                          ),
                        PebbleSectionCaption(
                          _zh ? '邮箱监听' : 'Mailbox watches',
                        ),
                        CupertinoButton(
                          key: const ValueKey('sync-push-watches'),
                          onPressed:
                              _ready &&
                                  !_dirty &&
                                  _settings!.enabled &&
                                  _settings!.registered
                              ? () => _operate(_PushOperation.watches)
                              : null,
                          child: Text(_zh ? '同步邮箱监听' : 'Sync mailbox watches'),
                        ),
                        CupertinoButton(
                          key: const ValueKey('unregister-push-device'),
                          onPressed:
                              _ready &&
                                  !_dirty &&
                                  (_settings!.registered ||
                                      _settings!.hasPushToken)
                              ? () => _operate(_PushOperation.unregister)
                              : null,
                          child: Text(
                            _zh ? '移除设备推送注册' : 'Remove push registration',
                          ),
                        ),
                        if (_quarantinedWatches > 0) ...[
                          const SizedBox(height: 12),
                          Text(
                            _zh
                                ? '有 $_quarantinedWatches 个旧版监听标识无法自动处理；它们不会再阻塞监听检查。'
                                : '$_quarantinedWatches legacy watch IDs cannot be managed automatically. They no longer block watch checks.',
                          ),
                          CupertinoButton(
                            key: const ValueKey('forget-quarantined-watches'),
                            onPressed: _ready && !_dirty
                                ? () =>
                                      _operate(_PushOperation.forgetQuarantine)
                                : null,
                            child: Text(
                              _zh ? '不再跟踪这些监听' : 'Stop tracking these watches',
                            ),
                          ),
                        ],
                        CupertinoButton(
                          key: const ValueKey('reload-push-settings'),
                          onPressed: _ready && !_dirty ? _load : null,
                          child: Text(_zh ? '重新加载状态' : 'Reload status'),
                        ),
                      ],
                    ],
                    if (_busy) ...[
                      const SizedBox(height: 12),
                      CupertinoActivityIndicator(
                        animating: ModalRoute.isCurrentOf(context) ?? true,
                      ),
                    ],
                    if (_status != null) ...[
                      const SizedBox(height: 12),
                      Semantics(liveRegion: true, child: Text(_status!)),
                    ],
                    if (_invalid)
                      Text(
                        _zh ? '资料库已更换，请重新打开普通推送设置。' : 'The library changed. Reopen ordinary push settings.',
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
