import 'package:cupertino_ui/cupertino_ui.dart';
import 'pebble_tokens.dart';

import 'login_items.dart';

class LoginItemsSettings extends StatefulWidget {
  const LoginItemsSettings({super.key, this.settings = const LoginItems()});

  final LoginItems settings;

  @override
  State<LoginItemsSettings> createState() => _LoginItemsSettingsState();
}

class _LoginItemsSettingsState extends State<LoginItemsSettings>
    with WidgetsBindingObserver {
  LoginItemStatus? _status;
  bool _busy = false;
  bool _confirming = false;
  bool _failed = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void didUpdateWidget(LoginItemsSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.settings, widget.settings)) {
      _generation++;
      _busy = false;
      _confirming = false;
      _failed = false;
      _status = null;
      _refresh();
    }
  }

  @override
  void dispose() {
    _generation++;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_busy && !_confirming) {
      _refresh();
    }
  }

  Future<void> _refresh() async {
    if (!widget.settings.supported) return;
    final source = widget.settings;
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final status = await source.read();
      if (mounted &&
          generation == _generation &&
          identical(source, widget.settings)) {
        setState(() => _status = status);
      }
    } catch (_) {
      if (mounted &&
          generation == _generation &&
          identical(source, widget.settings)) {
        setState(() {
          _status = null;
          _failed = true;
        });
      }
    } finally {
      if (mounted &&
          generation == _generation &&
          identical(source, widget.settings)) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _change(bool enabled, bool chinese) async {
    if (_busy || _confirming || _status?.canChange != true) return;
    final source = widget.settings;
    final generation = ++_generation;
    bool current() =>
        mounted &&
        generation == _generation &&
        identical(source, widget.settings);
    if (enabled) {
      setState(() => _confirming = true);
      final allow = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(chinese ? '登录时启动此客户端？' : 'Start this client at login?'),
          content: Text(
            chinese
                ? '此设置针对当前安装的 Pebble 客户端，系统可能需要批准。请另行检查原客户端的登录启动设置，并先在原客户端关闭该选项，避免同时运行。'
                : 'This applies to this installed Pebble client and may need system approval. Check the original client’s login setting separately and turn it off there first to avoid running both.',
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(chinese ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              isDefaultAction: true,
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(chinese ? '启用' : 'Enable'),
            ),
          ],
        ),
      );
      if (!current()) return;
      setState(() => _confirming = false);
      if (allow != true) return;
    }
    if (!current()) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final status = await source.setEnabled(enabled);
      if (current()) {
        setState(() {
          _status = status;
          _failed = !status.canChange || status.requested != enabled;
        });
      }
    } catch (_) {
      if (current()) {
        setState(() {
          _status = null;
          _failed = true;
        });
      }
    } finally {
      if (current()) setState(() => _busy = false);
    }
  }

  Future<void> _openSettings() async {
    if (_busy ||
        _confirming ||
        !widget.settings.supportsSystemSettings ||
        (_status != LoginItemStatus.requiresApproval &&
            _status != LoginItemStatus.registered)) {
      return;
    }
    final source = widget.settings;
    final generation = ++_generation;
    bool current() =>
        mounted &&
        generation == _generation &&
        identical(source, widget.settings);
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      await source.openSettings();
    } catch (_) {
      if (current()) setState(() => _failed = true);
    } finally {
      if (current()) setState(() => _busy = false);
    }
  }

  String _statusText(bool chinese) => switch (_status) {
    LoginItemStatus.enabled =>
      chinese
          ? '已启用。此客户端会在登录时启动。'
          : 'Enabled. This client will start at login.',
    LoginItemStatus.registered => chinese ? '已为此安装登记登录启动；系统或桌面会话仍可能禁用此项目。' : 'Registered for this installation. System or desktop-session settings may still disable it.',
    LoginItemStatus.requiresApproval =>
      chinese
          ? '已申请，但尚未启用。请在系统“登录项”中批准。'
          : 'Requested, but not enabled. Approve it in system Login Items.',
    LoginItemStatus.notRegistered =>
      chinese ? '未注册登录时启动。' : 'Not registered to start at login.',
    LoginItemStatus.unsupported =>
      chinese
          ? '当前系统或应用暂不支持此登录项功能。'
          : 'Login items are unavailable for this system or app.',
    LoginItemStatus.notFound => chinese ? '当前安装的登录项不可用，请检查应用安装。' : 'The login item for this installation is unavailable. Check the app installation.',
    _ =>
      _busy
          ? (chinese ? '正在读取系统状态…' : 'Reading system status…')
          : (chinese
                ? '登录项状态未知，请刷新后重试。'
                : 'Login item status is unavailable. Refresh and retry.'),
  };

  @override
  Widget build(BuildContext context) {
    if (!widget.settings.supported) return const SizedBox.shrink();
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    return Padding(
      padding: const EdgeInsets.only(bottom: PebbleSpace.groupGap),
      child: CupertinoListSection.insetGrouped(
        margin: EdgeInsets.zero,
                  backgroundColor: CupertinoColors.transparent,
                  decoration:BoxDecoration(color:PebbleColors.card.resolveFrom(context),borderRadius:BorderRadius.circular(PebbleRadius.xxl)),
        header: Text(chinese ? '登录项' : 'Login items', style:TextStyle(fontSize:15, fontWeight:FontWeight.w600,color:PebbleColors.text.resolveFrom(context))),
        footer: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(liveRegion: true, child: Text(_statusText(chinese))),
            const SizedBox(height: 4),
            Text(
              chinese ? '这是系统级应用设置，不随邮件资料库切换。' : 'This is an application setting and does not change with the mail profile.',
            ),
            if (_failed)
              Semantics(
                liveRegion: true,
                child: Text(
                  chinese ? '无法完成登录项操作。请刷新读取系统实际状态后重试。' : 'The login item action could not be completed. Refresh the actual system status before retrying.',
                ),
              ),
            if (widget.settings.supportsSystemSettings &&
                (_status == LoginItemStatus.requiresApproval ||
                    _status == LoginItemStatus.registered))
              CupertinoButton(
                key: const ValueKey('open-login-items-settings'),
                padding: EdgeInsets.zero,
                alignment: AlignmentDirectional.centerStart,
                foregroundColor: CupertinoColors.label.resolveFrom(context),
                onPressed: _busy || _confirming ? null : _openSettings,
                child: Text(
                  _status == LoginItemStatus.requiresApproval
                      ? (chinese ? '打开系统登录项设置' : 'Open system Login Items')
                      : (chinese
                            ? '打开系统启动应用设置'
                            : 'Open system startup settings'),
                ),
              ),
            CupertinoButton(
              key: const ValueKey('refresh-login-items'),
              padding: EdgeInsets.zero,
              alignment: AlignmentDirectional.centerStart,
              foregroundColor: CupertinoColors.label.resolveFrom(context),
              onPressed: _busy || _confirming ? null : _refresh,
              child: Text(chinese ? '刷新登录项状态' : 'Refresh login item status'),
            ),
          ],
        ),
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: MergeSemantics(
              child: Row(
                children: [
                  Expanded(child: Text(chinese ? '登录时启动' : 'Start at login')),
                  const SizedBox(width: 12),
                  CupertinoSwitch(
                    key: const ValueKey('toggle-login-item'),
                    applyTheme: true,
                    value: _status?.requested ?? false,
                    onChanged:
                        _busy || _confirming || _status?.canChange != true
                        ? null
                        : (value) => _change(value, chinese),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
