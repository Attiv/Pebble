import 'dart:typed_data';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:file_selector/file_selector.dart' show XTypeGroup;

import 'pebble_secondary.dart';
import 'document_files.dart';
import 'deep_settings_layout.dart';
import 'account_names_page.dart';
import 'mail_actions.dart';
import 'profile_editing_consent.dart';
import 'pebble_form.dart';
import 'rust_api.dart';

class BackupPage extends StatefulWidget {
  const BackupPage({
    super.key,
    required this.actions,
    this.pickBackup = pickDocument,
    this.saveBackup = saveDocument,
  });
  final Future<bool> Function({
    required String name,
    required Uint8List bytes,
    required String directory,
    required ProfileMailActions actions,
    required bool Function() isCurrent,
  })
  saveBackup;
  final Future<({String name, Uint8List bytes})?> Function({
    required int maximumBytes,
    List<XTypeGroup> types,
  })
  pickBackup;
  final ProfileMailActions actions;
  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  BackupAccountReadiness? _restoredAccounts;
  String _tab = 'local';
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
      _restoredAccounts = null;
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
      _restoredAccounts = null;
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
          () => _status = !_authorized
              ? (_zh
                    ? '未能打开可编辑的资料库。请确认已创建本机资料库、设备已解锁，且没有其他客户端正在编辑，然后重试。'
                    : 'Could not open the profile for editing. Make sure it exists, the device is unlocked and no other client is editing it, then retry.')
              : (_zh
                    ? '已允许编辑，但无法读取保存的备份配置。可先重试，现有配置未更改。'
                    : 'Could not read backup settings after editing was allowed. Retry first; the saved settings have not been changed.'),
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
    } on NoMailboxLoginToExport {
      if (_current)
        setState(
          () => _status = _zh
              ? '这个设备没有可导出的邮箱登录配置。请在能收发邮件的原设备导出换机备份，或关闭加密凭据选项仅备份设置。'
              : 'No mailbox sign-ins are stored on this device. Export on the signed-in device, or disable credentials for a settings-only backup.',
        );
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
        var coverage = '';
        if (_includeCredentials) {
          final exported = (await _actions.previewSettingsBackup(
            directory: _directory!,
            data: file.bytes,
            isCurrent: () => _current,
          )).summary;
          if (!await _sameProfile()) return;
          final n = exported.secretAccountCount, total = exported.accountCount;
          coverage = _zh
              ? ' $total 个邮箱中，$n 个包含加密登录配置。'
              : ' $n of $total mailboxes include encrypted sign-in settings.';
          if (n < BigInt.from(total) &&
              !await _confirm(
                _zh ? '部分邮箱没有登录配置' : 'Some mailboxes lack sign-in settings',
                coverage +
                    (_zh
                        ? ' 缺少的邮箱仍需在新设备登录。要保存此文件吗？'
                        : ' The rest will need sign-in on the new device. Save this file?'),
              ))
            return;
          if (!await _sameProfile()) return;
        }
        final saved = await widget.saveBackup(
          name: file.filename,
          bytes: file.bytes,
          directory: _directory!,
          actions: _actions,
          isCurrent: () => _current,
        );
        if (_current) {
          setState(() {
            _status = saved
                ? ((_zh ? '设置备份已保存。' : 'Settings backup saved.') + coverage)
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
      final selected = await widget.pickBackup(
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
          _restoredAccounts = null;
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
          _restoredAccounts = null;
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
        final readiness = await _actions.restoreSettingsBackup(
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
            _restoredAccounts = readiness;
            final ready = readiness.configuredAccountIds.length,
                missing = readiness.needsSignIn;
            _status = _zh
                ? '设置已恢复。$ready 个邮箱在本机有登录配置，$missing 个需要登录。邮件正文需从服务器下载。'
                : 'Settings restored. $ready mailboxes have local sign-in settings; $missing need sign-in. Download messages from the mail server.';
          });
        }
      },
      _zh ? '恢复未完成。请检查密码及邮箱身份，重新预览后再确认。' : 'Restore did not complete. Check the password and mailbox identities, then preview and confirm again.',
    );
  }

  Future<void> _downloadRestored() async {
    final selected = _restoredAccounts;
    if (selected == null || selected.configuredAccountIds.isEmpty) return;
    await _run(() async {
      var requested = 0, failed = 0;
      for (final id in selected.configuredAccountIds) {
        if (!identical(selected, _restoredAccounts) || !await _sameProfile())
          return;
        try {
          await _actions.syncAccount(
            profileDirectory: _directory!,
            accountId: id,
          );
          requested++;
        } catch (_) {
          failed++;
        }
      }
      if (_current)
        setState(
          () => _status = _zh
              ? '已请求同步 $requested 个邮箱；$failed 个未能同步。若授权已过期，请按提供商提示重新登录。'
              : 'Requested sync for $requested mailboxes; $failed did not sync. Expired provider authorizations may need sign-in.',
        );
    }, _zh ? '同步未完成，请在收件箱重试。' : 'Sync did not finish. Retry in the inbox.');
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

  String _t(String cn, String en) => _zh ? cn : en;
  Widget _field(
    String label,
    String id,
    TextEditingController controller, {
    bool secret = false,
    bool connection = false,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: PebbleFormField(
      fieldKey: ValueKey(id),
      controller: controller,
      label: label,
      secret: secret,
      enabled: _ready,
      maxLength: secret ? 65536 : 4096,
      textDirection: TextDirection.ltr,
      onChanged: connection
          ? _connectionChanged
          : (_) => setState(() => _status = null),
    ),
  );
  Widget _toggle(
    String label,
    bool value,
    ValueChanged<bool>? onChanged, {
    String? hint,
  }) => PebbleFormSwitchRow(
    label: label,
    subtitle: hint,
    value: value,
    onChanged: onChanged,
  );
  Widget _button(
    String id,
    String title,
    IconData icon,
    VoidCallback f, {
    bool primary = false,
    bool destructive = false,
  }) => ToolCommand(
    id,
    title,
    icon,
    _ready ? f : null,
    primary: primary,
    destructive: destructive,
  );
  Widget _encryption() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _toggle(
        _t('包含加密登录配置', 'Include encrypted sign-ins'),
        _includeCredentials,
        _ready ? (v) => setState(() => _includeCredentials = v) : null,
        hint: _t(
          '换机时开启，带上邮箱登录配置和已保存的翻译密钥。',
          'Enable when moving devices to include mailbox sign-ins and any saved translation key.',
        ),
      ),
      if (_includeCredentials) ...[
        const SizedBox(height: 8),
        _field(
          _t('备份加密密码', 'Backup encryption password'),
          'backup-passphrase',
          _passphrase,
          secret: true,
        ),
        ToolHint(
          _t(
            '新设备需输入此密码。只有登录配置和翻译密钥加密，其余设置仍为 JSON。',
            'The new device needs this password. Only sign-ins and translation keys are encrypted; other settings remain JSON.',
          ),
        ),
      ],
    ],
  );
  List<Widget> _local() => [
    ToolTitle(
      _t('本机文件', 'Local files'),
      _t(
        '换手机时选「包含加密登录配置」；只保留偏好则直接导出。',
        'Moving devices? Include encrypted sign-ins. For preferences alone, export settings only.',
      ),
      icon: CupertinoIcons.archivebox,
    ),
    ToolSection(_t('导出备份', 'Export a backup'), [
      _encryption(),
      const SizedBox(height: 10),
      _button(
        'export-settings-backup',
        _includeCredentials
            ? _t('导出加密换机备份…', 'Export encrypted migration backup…')
            : _t('仅导出设置…', 'Export settings only…'),
        CupertinoIcons.square_arrow_up,
        _export,
        primary: true,
      ),
    ]),
    ToolSection(_t('从文件恢复', 'Restore from a file'), [
      _button(
        'pick-settings-backup',
        _t('选择备份文件…', 'Choose backup file…'),
        CupertinoIcons.folder,
        _pickPreview,
      ),
      ToolHint(
        _t(
          '先预览，再决定是否恢复。支持不超过 16 MiB 的 Pebble JSON 文件。',
          'Review before restoring. Choose a Pebble JSON file up to 16 MiB.',
        ),
      ),
    ]),
    ToolHint(
      _t(
        '备份不含邮件正文或附件。恢复登录配置后，可从服务器下载邮件。',
        'Backups exclude messages and attachments. After restoring sign-ins, download mail from the server.',
      ),
    ),
  ];
  List<Widget> _cloud() => [
    ToolTitle(
      'WebDAV',
      _t(
        '通过自己的 HTTPS 目录存取备份。',
        'Use your own HTTPS directory to store backups.',
      ),
      icon: CupertinoIcons.cloud,
    ),
    ToolSection(_t('服务器连接', 'Server connection'), [
      _field(
        _t('HTTPS 目录地址', 'HTTPS directory'),
        'backup-webdav-url',
        _url,
        connection: true,
      ),
      _field(
        _t('用户名', 'Username'),
        'backup-webdav-username',
        _username,
        connection: true,
      ),
      _field(
        _t('WebDAV 密码', 'WebDAV password'),
        'backup-webdav-password',
        _password,
        secret: true,
        connection: true,
      ),
      ToolHint(
        _t(
          '同一目录和用户名可留空以沿用已保存密码。不使用代理或跟随重定向。',
          'Leave the password blank for the same saved directory and user. No proxy or redirects.',
        ),
      ),
      _button(
        'test-webdav-connection',
        _t('检查连接', 'Check connection'),
        CupertinoIcons.link,
        _testWebdav,
      ),
    ]),
    ToolSection(_t('云端副本', 'Remote copy'), [
      _encryption(),
      const SizedBox(height: 8),
      _button(
        'upload-webdav-backup',
        _t('上传并替换备份…', 'Upload and replace backup…'),
        CupertinoIcons.cloud_upload,
        _upload,
        primary: true,
      ),
      _button(
        'preview-webdav-backup',
        _t('下载并预览…', 'Download and preview…'),
        CupertinoIcons.cloud_download,
        _previewWebdav,
      ),
    ]),
  ];
  String _intervalLabel(int n) {
    if (n < 60) return _t('$n 分钟', '$n min');
    final h = n ~/ 60;
    return _t('$h 小时', '$h h');
  }

  List<Widget> _plan() => [
    ToolTitle(
      _t('定时备份', 'Backup schedule'),
      _t(
        '保存到 WebDAV，运行时机由你决定。',
        'Save a WebDAV plan and control when it runs.',
      ),
      icon: CupertinoIcons.clock,
    ),
    ToolSection(_t('备份计划', 'Saved plan'), [
      ToolFact(
        _t('目的地', 'Destination'),
        _url.text.trim().isEmpty
            ? _t('尚未设置', 'Not configured')
            : _t('当前 WebDAV 目录', 'Current WebDAV directory'),
      ),
      _button(
        'edit-schedule-destination',
        _t('编辑 WebDAV 连接', 'Edit WebDAV connection'),
        CupertinoIcons.link,
        () => _select('webdav'),
      ),
      _toggle(
        _t('启用计划', 'Enable schedule'),
        _scheduled,
        _ready ? (v) => setState(() => _scheduled = v) : null,
      ),
      const SizedBox(height: 6),
      ToolHint(_t('检查间隔', 'Check interval')),
      Wrap(
        spacing: 5,
        runSpacing: 3,
        children: [
          for (final n in [30, 60, 180, 360, 720, 1440])
            Semantics(
              selected: n == _interval,
              inMutuallyExclusiveGroup: true,
              child: CupertinoButton(
                minimumSize: const Size(44, 44),
                key: ValueKey('backup-interval-$n'),
                padding: const EdgeInsets.symmetric(horizontal: 9),
                color: n == _interval
                    ? CupertinoColors.systemFill.resolveFrom(context)
                    : null,
                onPressed: _ready ? () => setState(() => _interval = n) : null,
                child: Text(
                  _intervalLabel(n),
                  style: TextStyle(
                    fontWeight: n == _interval
                        ? FontWeight.w600
                        : FontWeight.w400,
                    fontSize: 14,
                    color: CupertinoColors.label.resolveFrom(context),
                  ),
                ),
              ),
            ),
        ],
      ),
      _encryption(),
      if (_includeCredentials)
        ToolHint(
          _t(
            '同一目标的计划可留空以沿用已保存的备份密码。',
            'For the same saved destination, a blank password keeps the existing backup password.',
          ),
        ),
      const SizedBox(height: 7),
      _button(
        'save-backup-preferences',
        _t('保存计划', 'Save schedule'),
        CupertinoIcons.check_mark,
        _savePreferences,
        primary: true,
      ),
    ]),
    ToolSection(_t('本次会话', 'This session'), [
      ValueListenableBuilder<({bool enabled, bool running, bool failed})>(
        valueListenable: _actions.backupStatus,
        builder: (c, s, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _toggle(
              _t('在前台运行计划', 'Run while the app is open'),
              s.enabled,
              _ready &&
                      (s.enabled ||
                          (_preferences?.enabled == true && !_preferencesDirty))
                  ? _setSessionBackup
                  : null,
              hint: _t(
                '休眠、退出或撤销编辑权限后停止。已发出的请求可能完成。',
                'Stops on sleep, quit or revoked editing access. In-flight requests may finish.',
              ),
            ),
            if (s.running) ToolHint(_t('正在检查或备份…', 'Checking or backing up…')),
            if (s.failed)
              Semantics(
                liveRegion: true,
                child: ToolHint(
                  _t(
                    '上次未完成，将在前台再次检查。',
                    'Last run did not finish. It will retry in the foreground.',
                  ),
                ),
              ),
          ],
        ),
      ),
      if (_preferences != null)
        _button(
          'forget-backup-preferences',
          _t('移除本机 WebDAV 配置…', 'Remove saved WebDAV settings…'),
          CupertinoIcons.trash,
          _forgetPreferences,
          destructive: true,
        ),
    ]),
  ];
  List<Widget> _receipt(BackupSummary s) => [
    ToolTitle(
      _t('恢复预览', 'Review backup'),
      _t('先对照文件中的邮箱与登录配置。此时尚未更改本机。', 'Review the mailboxes and sign-ins. Nothing on this device has changed yet.'),
      icon: CupertinoIcons.doc_text_search,
    ),
    ToolSection(_t('备份内容', 'File contents'), [
      ToolFact(_t('来源', 'Source'), _previewSource ?? ''),
      ToolFact(
        _t('文件', 'File'),
        'v${s.version} · ${(s.sizeBytes / 1024).toStringAsFixed(1)} KB',
      ),
      ToolFact(_t('邮箱', 'Mailboxes'), '${s.accountCount}'),
      ToolFact(
        _t('联系人 / 规则', 'Contacts / rules'),
        '${s.contactCount} / ${s.ruleCount}',
      ),
      if (s.kanbanCardCount > 0 || s.kanbanNoteCount > 0)
        ToolFact(
          _t('看板卡片 / 备注', 'Board cards / notes'),
          '${s.kanbanCardCount} / ${s.kanbanNoteCount}',
        ),
    ]),
    ToolSection(_t('登录与迁移', 'Mailbox sign-ins'), [
      if (s.accountCount > 0)
        ToolHint(
          !s.hasEncryptedSecrets
              ? _t(
                  '仅有设置，不含收发配置或登录凭据。若旧设备仍可收发，请从旧设备导出加密换机备份。',
                  'Settings only: no mail server settings or sign-ins. Export a credential-inclusive backup from the signed-in device.',
                )
              : _t(
                  '文件声明 ${s.accountCount} 个邮箱中有 ${s.secretAccountCount} 个包含加密登录配置。服务商仍可能要求重新授权。',
                  'The file declares encrypted sign-ins for ${s.secretAccountCount} of ${s.accountCount} mailboxes. The provider may still require authorization.',
                ),
        ),
      if (s.hasEncryptedSecrets) ...[
        const SizedBox(height: 10),
        _field(
          _t('此备份的解密密码', 'This backup’s encryption password'),
          'restore-backup-passphrase',
          _restorePassphrase,
          secret: true,
        ),
      ],
    ]),
    ToolHint(
      _t(
        '恢复使用刚预览的副本，会覆盖规则、看板及文件中的联系人和备注，不会导入或删除邮件。',
        'Restores this exact copy, replacing rules, boards and any included contacts and notes. It does not import or delete mail.',
      ),
    ),
    const SizedBox(height: 8),
    _button(
      'restore-previewed-backup',
      _t('确认恢复…', 'Review and restore…'),
      CupertinoIcons.arrow_counterclockwise,
      _restore,
      primary: true,
    ),
    _button(
      'dismiss-backup-preview',
      _t('返回，不恢复', 'Back without restoring'),
      CupertinoIcons.chevron_back,
      () => _select(_tab),
    ),
  ];
  void _select(String section) {
    if (!_ready) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _tab = section;
      if (_preview != null) {
        _preview = null;
        _previewSource = null;
        _restorePassphrase.clear();
      }
    });
  }

  @override
  Widget build(BuildContext c) {
    final busy = _busy || _confirming, summary = _preview?.summary;
    final items = <ToolDestination>[
      (
        id: 'local',
        label: _t('本机文件', 'Local files'),
        icon: CupertinoIcons.folder,
      ),
      (id: 'webdav', label: 'WebDAV', icon: CupertinoIcons.cloud),
      (
        id: 'schedule',
        label: _t('定时备份', 'Schedule'),
        icon: CupertinoIcons.clock,
      ),
    ];
    return PopScope(
      canPop: _allowPop || (!busy && !_dirty),
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _close();
      },
      child: PebbleWorkspacePage(
        area: PebbleArea.library,
        navigationBar: CupertinoNavigationBar(
          middle: Text(_t('备份与 WebDAV', 'Backups and WebDAV')),
          leading: CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: busy ? null : _close,
            child: Text(_t('关闭', 'Close')),
          ),
        ),
        child: ToolWorkspace(
          items: items,
          selected: _tab,
          contentKey: summary != null ? 'preview' : _tab,
          navLabel: _t('备份与恢复', 'Backup and restore'),
          onSelect: _ready ? _select : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (busy)
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: CupertinoActivityIndicator(animating: ModalRoute.isCurrentOf(context)??true),
                ),
              if (!_current)
                ToolHint(
                  _t(
                    '原资料库或编辑会话已不可用，请关闭后重新打开。',
                    'The original profile or editing session is unavailable. Close and reopen.',
                  ),
                )
              else ...[
                if (_status != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: PebbleFormStatus(_status!),
                  ),
                if (_restoredAccounts?.configuredAccountIds.isNotEmpty ==
                        true &&
                    _ready)
                  _button(
                    'download-restored-mail',
                    _t('下载已配置邮箱的邮件', 'Download mail for configured mailboxes'),
                    CupertinoIcons.cloud_download,
                    _downloadRestored,
                  ),
                if ((_restoredAccounts?.needsSignIn ?? 0) > 0 && _ready)
                  _button(
                    'manage-restored-logins',
                    _t('管理仍需登录的邮箱', 'Manage mailboxes that need sign-in'),
                    CupertinoIcons.person_crop_circle,
                    () {
                      Navigator.of(c).push(
                        CupertinoPageRoute<void>(
                          builder: (_) => AccountNamesPage(actions: _actions),
                        ),
                      );
                    },
                  ),
                if (!_loaded) ...[
                  ToolTitle(
                    _t('备份与恢复', 'Backup and restore'),
                    _t(
                      '请先授权本机资料库。',
                      'Allow editing of this profile to continue.',
                    ),
                    icon: CupertinoIcons.lock,
                  ),
                  ToolCommand(
                    'authorize-backup',
                    _t('授权并读取备份配置', 'Authorize and load backup settings'),
                    CupertinoIcons.lock_open,
                    busy ? null : _load,
                    primary: true,
                  ),
                  if (_authorized && _directory != null)
                    ToolCommand(
                      'forget-unreadable-backup-preferences',
                      _t('清除无法读取的本机配置…', 'Clear unreadable local settings…'),
                      CupertinoIcons.trash,
                      busy ? null : _forgetUnreadablePreferences,
                      destructive: true,
                    ),
                ] else if (summary != null)
                  ..._receipt(summary)
                else if (_tab == 'webdav')
                  ..._cloud()
                else if (_tab == 'schedule')
                  ..._plan()
                else
                  ..._local(),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
