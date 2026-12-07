import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:file_selector/file_selector.dart' show XTypeGroup;

import 'document_files.dart';
import 'mail_actions.dart';
import 'profile_editing_consent.dart';
import 'rust_api.dart';

class BackupPage extends StatefulWidget {
  const BackupPage({super.key, required this.actions});
  final ProfileMailActions actions;
  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  late final _actions = widget.actions;
  final _url = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _passphrase = TextEditingController();
  final _restorePassphrase = TextEditingController();
  String? _directory;
  BackupPreferences? _preferences;
  BackupRestorePreview? _preview;
  String? _previewSource;
  String? _status;
  var _loaded = false;
  var _authorized = false;
  var _invalid = false;
  var _busy = false;
  var _confirming = false;
  var _allowPop = false;
  var _includeCredentials = false;
  var _scheduled = false;
  var _interval = 60;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current =>
      mounted &&
      !_invalid &&
      identical(_actions, widget.actions) &&
      (!_authorized || _actions.authorized);
  bool get _ready =>
      _current && _loaded && _authorized && !_busy && !_confirming;
  bool get _sameDestination =>
      _preferences != null &&
      _url.text.trim().replaceFirst(RegExp(r'/+$'), '') ==
          _preferences!.url.replaceFirst(RegExp(r'/+$'), '') &&
      _username.text == _preferences!.username;
  bool get _preferencesDirty =>
      _url.text != (_preferences?.url ?? '') ||
      _username.text != (_preferences?.username ?? '') ||
      _password.text.isNotEmpty ||
      _passphrase.text.isNotEmpty ||
      _includeCredentials != (_preferences?.includesCredentials ?? false) ||
      _scheduled != (_preferences?.enabled ?? false) ||
      _interval != (_preferences?.intervalMinutes ?? 60);
  bool get _dirty =>
      _loaded && (_preferencesDirty || _restorePassphrase.text.isNotEmpty);

  @override
  void initState() {
    super.initState();
    _actions.addListener(_sessionChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _actions.removeListener(_sessionChanged);
    for (final controller in [
      _url,
      _username,
      _password,
      _passphrase,
      _restorePassphrase,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _sessionChanged() {
    if (!mounted || _invalid || !_authorized || _actions.authorized) return;
    setState(() {
      _invalid = true;
      _preferences = null;
      _preview = null;
      _status = null;
      for (final controller in [
        _url,
        _username,
        _password,
        _passphrase,
        _restorePassphrase,
      ]) {
        controller.clear();
      }
    });
  }

  Future<bool> _sameProfile() async {
    if (!_current) return false;
    final directory = await _actions.loadDirectory();
    if (!_current) return false;
    if (_directory == null || directory == _directory) return true;
    setState(() {
      _invalid = true;
      _preferences = null;
      _preview = null;
      _status = null;
      _password.clear();
      _passphrase.clear();
      _restorePassphrase.clear();
    });
    return false;
  }

  Future<void> _load() async {
    if (_busy || !_current) return;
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
      if (!await allowProfileChanges(
        context: context,
        actions: _actions,
        directory: directory,
        isCurrent: () => _current,
      )) {
        return;
      }
      _authorized = true;
      final preferences = await _actions.backupPreferences(
        directory: directory,
        isCurrent: () => _current,
      );
      if (!await _sameProfile()) return;
      setState(() {
        _preferences = preferences;
        _url.text = preferences?.url ?? '';
        _username.text = preferences?.username ?? '';
        _includeCredentials = preferences?.includesCredentials ?? false;
        _scheduled = preferences?.enabled ?? false;
        _interval = preferences?.intervalMinutes ?? 60;
        _loaded = true;
      });
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh ? '无法读取备份配置，请检查资料库权限后重试。' : 'Could not read backup settings. Check profile access and retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _clearSavedPreferences() {
    _preferences = null;
    _url.clear();
    _username.clear();
    _password.clear();
    _passphrase.clear();
    _scheduled = false;
    _includeCredentials = false;
    _interval = 60;
    _loaded = true;
    _status = _zh
        ? '本机 WebDAV 配置已移除，可重新配置。'
        : 'Saved WebDAV settings removed. You can configure a new plan.';
  }

  Future<void> _forgetUnreadablePreferences() async {
    if (!_current ||
        !_authorized ||
        _directory == null ||
        _busy ||
        _confirming) {
      return;
    }
    setState(() => _busy = true);
    try {
      if (!await _confirm(
            _zh ? '清除无法读取的本机备份配置？' : 'Clear unreadable local backup settings?',
            _zh ? '将移除本机保存的 WebDAV 计划和密码，之后可重新配置。不会删除云端备份。' : 'Removes the locally saved WebDAV plan and passwords so you can configure them again. Remote backups are retained.',
            destructive: true,
          ) ||
          !_current) {
        return;
      }
      await _actions.deleteBackupPreferences(
        directory: _directory!,
        isCurrent: () => _current,
      );
      if (_current) setState(_clearSavedPreferences);
    } catch (_) {
      if (_current) {
        setState(
          () => _status = _zh
              ? '无法清除本机备份配置，请重试。'
              : 'Could not clear local backup settings. Please retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(
    String title,
    String message, {
    bool destructive = false,
  }) async {
    _confirming = true;
    try {
      return await showCupertinoDialog<bool>(
            context: context,
            builder: (context) => CupertinoAlertDialog(
              title: Text(title),
              content: Text(message),
              actions: [
                CupertinoDialogAction(
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(_zh ? '取消' : 'Cancel'),
                ),
                CupertinoDialogAction(
                  isDestructiveAction: destructive,
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(_zh ? '确认' : 'Confirm'),
                ),
              ],
            ),
          ) ??
          false;
    } finally {
      _confirming = false;
    }
  }

  Future<void> _close() async {
    if (_busy || _confirming) return;
    if (_dirty &&
        _current &&
        !await _confirm(
          _zh ? '放弃尚未保存的输入？' : 'Discard unsaved input?',
          _zh ? '尚未保存的 WebDAV 设置和输入的密码将被清除。' : 'Unsaved WebDAV settings and entered passwords will be cleared.',
          destructive: true,
        )) {
      return;
    }
    if (mounted) {
      setState(() => _allowPop = true);
      Navigator.pop(context);
    }
  }

  Future<void> _run(Future<void> Function() action, String failure) async {
    if (!_ready) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      if (await _sameProfile()) await action();
    } catch (_) {
      if (_current) setState(() => _status = failure);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  WebDavRequest _request() => WebDavRequest(
    url: _url.text.trim(),
    username: _username.text,
    password: _password.text.isEmpty && _sameDestination
        ? null
        : _password.text,
  );
  String? _encryptionPassword() =>
      _includeCredentials ? _passphrase.text : null;
  bool _manualEncryptionReady() {
    if (!_includeCredentials || _passphrase.text.trim().isNotEmpty) return true;
    setState(
      () => _status = _zh ? '手动导出或上传包含凭据时，请输入备份加密密码。' : 'Enter the backup encryption password to include credentials in a manual export or upload.',
    );
    return false;
  }

  void _connectionChanged(String _) => setState(() {
    _preview = null;
    _previewSource = null;
    _status = null;
  });

  Future<void> _export() async {
    if (!_ready || !_manualEncryptionReady()) return;
    await _run(
      () async {
        final file = await _actions.exportSettingsBackup(
          directory: _directory!,
          includeCredentials: _includeCredentials,
          passphrase: _encryptionPassword(),
          isCurrent: () => _current,
        );
        if (!await _sameProfile()) return;
        final saved = await saveDocument(
          name: file.filename,
          bytes: file.bytes,
          directory: _directory!,
          actions: _actions,
          isCurrent: () => _current,
        );
        if (_current) {
          setState(() {
            _status = saved
                ? (_zh ? '设置备份已保存。' : 'Settings backup saved.')
                : (_zh ? '已取消文件保存。' : 'File save cancelled.');
            if (saved) _passphrase.clear();
          });
        }
      },
      _zh ? '无法导出设置备份，请检查权限和加密密码。' : 'Could not export the settings backup. Check access and the encryption password.',
    );
  }

  Future<void> _pickPreview() => _run(
    () async {
      final selected = await pickDocument(
        maximumBytes: 16 * 1024 * 1024,
        types: const [
          XTypeGroup(
            label: 'Pebble settings backup',
            extensions: ['json'],
            mimeTypes: ['application/json'],
            uniformTypeIdentifiers: ['public.json'],
          ),
        ],
      );
      if (selected == null || !_current) return;
      final preview = await _actions.previewSettingsBackup(
        directory: _directory!,
        data: selected.bytes,
        isCurrent: () => _current,
      );
      if (_current) {
        setState(() {
          _preview = preview;
          _previewSource = selected.name.replaceAll(
            RegExp(r'[\x00-\x1f\x7f]'),
            '',
          );
          _restorePassphrase.clear();
        });
      }
    },
    _zh
        ? '请选择有效的 Pebble 设置备份，文件上限 16 MiB。'
        : 'Choose a valid Pebble settings backup up to 16 MiB.',
  );
  Future<void> _testWebdav() => _run(
    () async {
      await _actions.testWebdavConnection(
        directory: _directory!,
        request: _request(),
        isCurrent: () => _current,
      );
      if (_current) {
        setState(
          () => _status = _zh ? 'WebDAV 连接成功。' : 'WebDAV connection succeeded.',
        );
      }
    },
    _zh ? 'WebDAV 连接失败，请检查 HTTPS 目录和凭据。' : 'WebDAV connection failed. Check the HTTPS directory and credentials.',
  );
  Future<void> _upload() async {
    if (!_ready || !_manualEncryptionReady()) return;
    await _run(
      () async {
        if (!await _confirm(
              _zh
                  ? '上传并替换云端设置备份？'
                  : 'Upload and replace the remote settings backup?',
              _zh
                  ? '${_url.text.trim()}\n\n将替换该目录中的 pebble-settings-backup.json，邮件正文与附件不会上传。'
                  : '${_url.text.trim()}\n\nReplaces pebble-settings-backup.json in this directory. Mail bodies and attachments are not uploaded.',
            ) ||
            !_current) {
          return;
        }
        await _actions.backupToWebdav(
          directory: _directory!,
          request: _request(),
          includeCredentials: _includeCredentials,
          passphrase: _encryptionPassword(),
          isCurrent: () => _current,
        );
        if (_current) {
          setState(() {
            _status = _zh
                ? 'WebDAV 设置备份上传成功。'
                : 'WebDAV settings backup uploaded.';
            _passphrase.clear();
          });
        }
      },
      _zh ? '上传未完成，请检查 WebDAV 凭据、权限和备份加密密码。' : 'Upload did not complete. Check WebDAV credentials, access and the backup encryption password.',
    );
  }

  Future<void> _previewWebdav() => _run(
    () async {
      final source = _url.text.trim();
      final preview = await _actions.previewWebdavBackup(
        directory: _directory!,
        request: _request(),
        isCurrent: () => _current,
      );
      if (_current) {
        setState(() {
          _preview = preview;
          _previewSource = source;
          _restorePassphrase.clear();
        });
      }
    },
    _zh ? '无法下载并预览云端备份，请检查目录、凭据、格式和 16 MiB 上限。' : 'Could not download and preview the remote backup. Check its directory, credentials, format and 16 MiB limit.',
  );
  Future<void> _restore() async {
    final preview = _preview;
    if (!_ready || preview == null) return;
    final summary = preview.summary;
    if (summary.hasEncryptedSecrets && _restorePassphrase.text.trim().isEmpty) {
      setState(
        () => _status = _zh
            ? '请输入此备份的加密密码。'
            : 'Enter this backup’s encryption password.',
      );
      return;
    }
    await _run(
      () async {
        if (!await _confirm(
              _zh ? '恢复已预览的设置备份？' : 'Restore the previewed settings backup?',
              _zh
                  ? '来源：$_previewSource\n\n账户 ${summary.accountCount}；规则 ${summary.ruleCount}；联系人 ${summary.contactCount}。\n\n规则、看板及备份携带的联系人和备注会覆盖当前数据。现有邮件不会导入或删除，已连接邮箱的身份不能改变。如需保留当前设置，请先导出。'
                  : 'Source: $_previewSource\n\nAccounts ${summary.accountCount}; rules ${summary.ruleCount}; contacts ${summary.contactCount}.\n\nRules, board data and included contacts/notes replace current data. Existing mail is not imported or deleted; connected mailbox identities cannot change. Export current settings first if you need to keep them.',
              destructive: true,
            ) ||
            !_current ||
            !identical(preview, _preview)) {
          return;
        }
        setState(() => _preview = null);
        final restoredCredentials = await _actions.restoreSettingsBackup(
          directory: _directory!,
          snapshot: preview.snapshot,
          passphrase: summary.hasEncryptedSecrets
              ? _restorePassphrase.text
              : null,
          isCurrent: () => _current,
        );
        if (_current) {
          setState(() {
            _restorePassphrase.clear();
            _status = restoredCredentials
                ? (_zh
                      ? '设置已恢复；现有连接身份及邮件保留。请检查账户状态。'
                      : 'Settings restored; existing mailbox identities and mail retained. Review account status.')
                : (_zh
                      ? '设置已恢复；未恢复凭据的账户需要重新连接。'
                      : 'Settings restored. Accounts without restored credentials need reconnecting.');
          });
        }
      },
      _zh ? '恢复未完成。请检查密码及邮箱身份，重新预览后再确认。' : 'Restore did not complete. Check the password and mailbox identities, then preview and confirm again.',
    );
  }

  Future<void> _savePreferences() => _run(
    () async {
      await _actions.saveBackupPreferences(
        directory: _directory!,
        request: _request(),
        includeCredentials: _includeCredentials,
        passphrase: _passphrase.text.isEmpty ? null : _passphrase.text,
        intervalMinutes: _interval,
        enabled: _scheduled,
        isCurrent: () => _current,
      );
      if (!mounted || !_current) return;
      final preferences = await _actions.backupPreferences(
        directory: _directory!,
        isCurrent: () => _current,
      );
      if (!mounted || !_current) return;
      if (!_scheduled || _actions.autoBackupEnabled) {
        await _actions.setAutoBackupEnabled(
          _scheduled && _actions.autoBackupEnabled,
        );
      }
      if (_current) {
        setState(() {
          _preferences = preferences;
          _url.text = preferences?.url ?? '';
          _username.text = preferences?.username ?? '';
          _password.clear();
          _passphrase.clear();
          _status = _zh ? 'WebDAV 计划已保存。本次会话的运行开关单独控制。' : 'WebDAV plan saved. The current session’s run switch is controlled separately.';
        });
      }
    },
    _zh ? '无法保存计划。请检查 HTTPS 目录、凭据、加密密码及间隔。' : 'Could not save the plan. Check the HTTPS directory, credentials, encryption password and interval.',
  );
  Future<void> _forgetPreferences() => _run(() async {
    if (!await _confirm(
          _zh ? '忘记本机 WebDAV 配置？' : 'Forget saved WebDAV settings?',
          _zh ? '本机保存的地址、密码及计划将移除。云端备份不会删除，已经发出的请求可能继续完成。' : 'Removes the saved local destination, passwords and plan. Remote backups are retained; already dispatched requests may finish.',
          destructive: true,
        ) ||
        !_current) {
      return;
    }
    await _actions.deleteBackupPreferences(
      directory: _directory!,
      isCurrent: () => _current,
    );
    if (_current) setState(_clearSavedPreferences);
  }, _zh ? '无法移除本机配置，请重试。' : 'Could not remove saved settings. Please retry.');
  Future<void> _setSessionBackup(bool enabled) => _run(
    () async {
      await _actions.setAutoBackupEnabled(enabled);
      if (_current) {
        setState(
          () => _status = enabled
              ? (_zh
                    ? '本次前台会话已启用计划检查。'
                    : 'Scheduled checks enabled for this foreground session.')
              : (_zh
                    ? '本次会话的计划检查已停止。'
                    : 'Scheduled checks stopped for this session.'),
        );
      }
    },
    _zh
        ? '无法更改会话计划状态，请重新授权后重试。'
        : 'Could not change session scheduling. Authorize again and retry.',
  );

  Widget _heading(String title) => Padding(
    padding: const EdgeInsets.only(top: 24, bottom: 12),
    child: Semantics(
      header: true,
      child: Text(
        title,
        style: CupertinoTheme.of(context).textTheme.navTitleTextStyle,
      ),
    ),
  );
  Widget _field(
    String label,
    String key,
    TextEditingController controller, {
    bool secret = false,
    bool connection = false,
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
            obscureText: secret,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            maxLength: secret ? 65536 : 4096,
            textDirection: TextDirection.ltr,
            padding: const EdgeInsets.all(12),
            onChanged: connection
                ? _connectionChanged
                : (_) => setState(() => _status = null),
          ),
        ),
      ],
    ),
  );
  Widget _toggle(String label, bool value, ValueChanged<bool>? onChanged) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Expanded(child: Text(label)),
            const SizedBox(width: 12),
            CupertinoSwitch(value: value, onChanged: onChanged),
          ],
        ),
      );
  Widget _button(
    String key,
    String title,
    VoidCallback action, {
    bool destructive = false,
  }) => CupertinoButton(
    key: ValueKey(key),
    foregroundColor: destructive
        ? CupertinoColors.destructiveRed.resolveFrom(context)
        : CupertinoColors.label.resolveFrom(context),
    onPressed: _ready ? action : null,
    child: Text(title),
  );

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    final summary = preview?.summary;
    return PopScope(
      canPop: _allowPop || (!_busy && !_confirming && !_dirty),
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _close();
      },
      child: CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          middle: Text(_zh ? '备份与 WebDAV' : 'Backups and WebDAV'),
          leading: CupertinoButton(
            foregroundColor: CupertinoColors.label.resolveFrom(context),
            padding: EdgeInsets.zero,
            onPressed: _busy ? null : _close,
            child: Text(_zh ? '关闭' : 'Close'),
          ),
        ),
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!_current)
                      Text(
                        _zh ? '原资料库或编辑会话已不可用，请关闭后重新打开。' : 'The original profile or editing session is unavailable. Close and reopen.',
                      )
                    else ...[
                      if (_busy)
                        Padding(
                          padding: EdgeInsets.all(16),
                          child: Center(
                            child: CupertinoActivityIndicator(
                              animating:
                                  ModalRoute.isCurrentOf(context) ?? true,
                            ),
                          ),
                        ),
                      if (_status != null)
                        Semantics(liveRegion: true, child: Text(_status!)),
                      if (!_loaded) ...[
                        CupertinoButton(
                          onPressed: _busy ? null : _load,
                          child: Text(
                            _zh
                                ? '授权并读取备份配置'
                                : 'Authorize and load backup settings',
                          ),
                        ),
                        if (_authorized && _directory != null)
                          CupertinoButton(
                            key: const ValueKey(
                              'forget-unreadable-backup-preferences',
                            ),
                            foregroundColor: CupertinoColors.destructiveRed
                                .resolveFrom(context),
                            onPressed: _busy
                                ? null
                                : _forgetUnreadablePreferences,
                            child: Text(
                              _zh
                                  ? '清除无法读取的本机配置…'
                                  : 'Clear unreadable local settings…',
                            ),
                          ),
                      ] else ...[
                        Text(
                          _zh
                              ? '设置备份包含账户元数据、规则、看板、备注和联系人，不含邮件正文或附件。文件上限 16 MiB。'
                              : 'Settings backups include account metadata, rules, board data, notes and contacts. They exclude mail bodies and attachments. Maximum file size: 16 MiB.',
                        ),
                        _heading(
                          _zh ? '备份内容与本机文件' : 'Backup contents and local files',
                        ),
                        _toggle(
                          _zh ? '包含加密的账户凭据和翻译密钥' : 'Include encrypted account credentials and translation keys',
                          _includeCredentials,
                          _ready
                              ? (value) =>
                                    setState(() => _includeCredentials = value)
                              : null,
                        ),
                        Text(
                          _zh ? '只有凭据部分会使用备份密码加密；账户信息、联系人和看板备注仍以普通 JSON 保存。' : 'Only the credential section uses the backup password. Account metadata, contacts and board notes remain ordinary JSON.',
                        ),
                        if (_includeCredentials) ...[
                          const SizedBox(height: 12),
                          _field(
                            _zh ? '备份加密密码' : 'Backup encryption password',
                            'backup-passphrase',
                            _passphrase,
                            secret: true,
                          ),
                          Text(
                            _zh ? '手动导出/上传需输入密码。保存同一目标的计划时，留空可保留已保存的加密密码。' : 'Manual export/upload requires a password. Saving a plan for the same destination can keep its saved encryption password when blank.',
                          ),
                        ],
                        _button(
                          'export-settings-backup',
                          _zh ? '导出设置备份…' : 'Export settings backup…',
                          _export,
                        ),
                        _button(
                          'pick-settings-backup',
                          _zh
                              ? '选择文件并预览恢复…'
                              : 'Choose file and preview restore…',
                          _pickPreview,
                        ),
                        _heading('WebDAV'),
                        Text(
                          _zh ? '使用 HTTPS 备份目录，不使用代理或跟随跳转。手动上传会替换该目录中的固定备份文件。' : 'Use an HTTPS backup directory. Connections use no proxy and do not follow redirects. Manual upload replaces the fixed backup file in that directory.',
                        ),
                        const SizedBox(height: 12),
                        _field(
                          _zh ? 'HTTPS 目录地址' : 'HTTPS directory URL',
                          'backup-webdav-url',
                          _url,
                          connection: true,
                        ),
                        _field(
                          _zh ? '用户名' : 'Username',
                          'backup-webdav-username',
                          _username,
                          connection: true,
                        ),
                        _field(
                          _zh ? 'WebDAV 密码' : 'WebDAV password',
                          'backup-webdav-password',
                          _password,
                          secret: true,
                        ),
                        Text(
                          _zh
                              ? '地址与用户名未变时，密码留空会保留已保存值；新目标使用新输入的密码（可为空）。已保存密码不会显示。'
                              : 'Blank keeps the saved password only for the same URL and username. A new destination uses the newly entered password, which may be empty. Saved passwords are never displayed.',
                        ),
                        _button(
                          'test-webdav-connection',
                          _zh ? '检查 WebDAV 连接' : 'Check WebDAV connection',
                          _testWebdav,
                        ),
                        _button(
                          'upload-webdav-backup',
                          _zh ? '上传设置备份…' : 'Upload settings backup…',
                          _upload,
                        ),
                        _button(
                          'preview-webdav-backup',
                          _zh
                              ? '下载并预览云端备份'
                              : 'Download and preview remote backup',
                          _previewWebdav,
                        ),
                        if (summary != null) ...[
                          _heading(_zh ? '恢复预览' : 'Restore preview'),
                          Text('${_zh ? '来源' : 'Source'}: $_previewSource'),
                          Text(
                            '${_zh ? '版本' : 'Version'} ${summary.version} · ${summary.sizeBytes} bytes',
                          ),
                          Text(
                            _zh
                                ? '账户 ${summary.accountCount}；规则 ${summary.ruleCount}；看板卡片 ${summary.kanbanCardCount}；备注 ${summary.kanbanNoteCount}；联系人 ${summary.contactCount}。'
                                : 'Accounts ${summary.accountCount}; rules ${summary.ruleCount}; board cards ${summary.kanbanCardCount}; notes ${summary.kanbanNoteCount}; contacts ${summary.contactCount}.',
                          ),
                          if (summary.hasEncryptedSecrets) ...[
                            Text(
                              _zh
                                  ? '包含加密凭据，备份声明的账户凭据数：${summary.secretAccountCount}。'
                                  : 'Contains encrypted credentials. Declared credential accounts: ${summary.secretAccountCount}.',
                            ),
                            _field(
                              _zh
                                  ? '此备份的解密密码'
                                  : 'This backup’s encryption password',
                              'restore-backup-passphrase',
                              _restorePassphrase,
                              secret: true,
                            ),
                          ],
                          Text(
                            _zh
                                ? '恢复会使用刚才预览的同一份数据，不会再次从 WebDAV 下载。规则、看板及备份携带的联系人/备注会被覆盖。'
                                : 'Restore uses the exact previewed data without downloading from WebDAV again. Rules, board data and included contacts/notes are replaced.',
                          ),
                          _button(
                            'restore-previewed-backup',
                            _zh ? '恢复已预览的备份…' : 'Restore the previewed backup…',
                            _restore,
                            destructive: true,
                          ),
                        ],
                        _heading(
                          _zh
                              ? '保存计划与前台会话'
                              : 'Saved plan and foreground session',
                        ),
                        _toggle(
                          _zh ? '保存为启用的备份计划' : 'Save an enabled backup plan',
                          _scheduled,
                          _ready
                              ? (value) => setState(() => _scheduled = value)
                              : null,
                        ),
                        Text(_zh ? '间隔（分钟）' : 'Interval (minutes)'),
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          children: [
                            for (final minutes in [30, 60, 180, 360, 720, 1440])
                              Semantics(
                                inMutuallyExclusiveGroup: true,
                                selected: _interval == minutes,
                                child: CupertinoButton(
                                  key: ValueKey('backup-interval-$minutes'),
                                  foregroundColor: CupertinoColors.label
                                      .resolveFrom(context),
                                  onPressed: _ready
                                      ? () =>
                                            setState(() => _interval = minutes)
                                      : null,
                                  child: Text(
                                    '${_interval == minutes ? '✓ ' : ''}$minutes',
                                  ),
                                ),
                              ),
                          ],
                        ),
                        _button(
                          'save-backup-preferences',
                          _zh ? '保存 WebDAV 计划' : 'Save WebDAV plan',
                          _savePreferences,
                        ),
                        if (_preferences != null)
                          _button(
                            'forget-backup-preferences',
                            _zh
                                ? '忘记本机 WebDAV 配置…'
                                : 'Forget saved WebDAV settings…',
                            _forgetPreferences,
                            destructive: true,
                          ),
                        Text(
                          _zh
                              ? '前台运行开关只作用于本次已授权会话，按已保存计划执行。休眠、退出或撤销编辑后停止检查，已经发出的请求可能完成。此处不提供后台上传。'
                              : 'The run switch applies only to this authorized foreground session and uses the saved plan. Checks stop when suspended, closed or editing is revoked; dispatched requests may finish. Background upload is not provided here.',
                        ),
                        ValueListenableBuilder<
                          ({bool enabled, bool running, bool failed})
                        >(
                          valueListenable: _actions.backupStatus,
                          builder: (context, status, _) => Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _toggle(
                                _zh ? '运行本次前台会话的计划备份' : 'Run scheduled backups for this foreground session',
                                status.enabled,
                                _ready &&
                                        (status.enabled ||
                                            (_preferences?.enabled == true &&
                                                !_preferencesDirty))
                                    ? _setSessionBackup
                                    : null,
                              ),
                              if (status.running)
                                Text(
                                  _zh ? '正在检查或执行计划备份…' : 'Checking or running the scheduled backup…',
                                ),
                              if (status.failed)
                                Semantics(
                                  liveRegion: true,
                                  child: Text(
                                    _zh ? '上次计划备份未完成，将在前台再次检查。' : 'The last scheduled backup did not complete. It will be checked again in the foreground.',
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ],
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
