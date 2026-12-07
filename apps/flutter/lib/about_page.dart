import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'profile_accounts.dart';
import 'rust_api.dart';

Future<String> loadFlutterVersion() async {
  return flutterSourceVersion();
}

Future<String> loadProfileHealth() async {
  final directory = await loadProfileDirectory();
  final result = await checkProfileHealth(profileDir: directory);
  if (await loadProfileDirectory() != directory) {
    throw StateError('Profile changed');
  }
  return result;
}

Future<ReleaseUpdate> loadFlutterUpdate() async {
  return checkFlutterUpdate();
}

Future<bool> openReleasePage(Uri uri) async {
  return launchUrl(uri, mode: LaunchMode.externalApplication);
}

Future<AppLogSnapshot> loadAppLog() async {
  return readAppLog(
    profileDir: await loadProfileDirectory(),
    maxBytes: BigInt.from(64 * 1024),
  );
}

class AboutPage extends StatefulWidget {
  const AboutPage({
    super.key,
    this.loadVersion = loadFlutterVersion,
    this.checkHealth = loadProfileHealth,
    this.checkUpdate = loadFlutterUpdate,
    this.openRelease = openReleasePage,
    this.loadLog = loadAppLog,
  });

  final Future<String> Function() loadVersion;
  final Future<String> Function() checkHealth;
  final Future<ReleaseUpdate> Function() checkUpdate;
  final Future<bool> Function(Uri) openRelease;
  final Future<AppLogSnapshot> Function() loadLog;

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  String? _version;
  String? _health;
  ReleaseUpdate? _update;
  bool _healthBusy = false;
  bool _updateBusy = false;
  bool _opening = false;
  bool _healthFailed = false;
  bool _updateFailed = false;
  bool _openFailed = false;
  AppLogSnapshot? _log;
  bool _logBusy = false;
  bool _logFailed = false;
  int _generation = 0;

  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool _current(int generation) => mounted && generation == _generation;

  @override
  void initState() {
    super.initState();
    _loadVersion();
  }

  @override
  void didUpdateWidget(AboutPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.loadVersion != widget.loadVersion ||
        oldWidget.checkHealth != widget.checkHealth ||
        oldWidget.checkUpdate != widget.checkUpdate ||
        oldWidget.openRelease != widget.openRelease ||
        oldWidget.loadLog != widget.loadLog) {
      _generation++;
      _version = null;
      _health = null;
      _update = null;
      _healthBusy = _updateBusy = _opening = false;
      _healthFailed = _updateFailed = _openFailed = false;
      _log = null;
      _logBusy = _logFailed = false;
      _loadVersion();
    }
  }

  Future<void> _loadVersion() async {
    final generation = _generation;
    try {
      final version = await widget.loadVersion();
      if (_current(generation)) setState(() => _version = version);
    } catch (_) {
      // The actions below provide explicit retry with redacted errors.
    }
  }

  Future<void> _checkHealth() async {
    if (_healthBusy) return;
    final generation = _generation;
    setState(() {
      _healthBusy = true;
      _healthFailed = false;
      _health = null;
    });
    try {
      final result = await widget.checkHealth();
      if (_current(generation)) setState(() => _health = result);
    } catch (_) {
      if (_current(generation)) setState(() => _healthFailed = true);
    } finally {
      if (_current(generation)) setState(() => _healthBusy = false);
    }
  }

  Future<void> _checkUpdate() async {
    if (_updateBusy || _opening) return;
    final generation = _generation;
    setState(() {
      _updateBusy = true;
      _updateFailed = false;
      _openFailed = false;
      _update = null;
    });
    try {
      final version = await widget.loadVersion();
      if (!_current(generation)) return;
      final result = await widget.checkUpdate();
      if (_current(generation)) {
        setState(() {
          _version = version;
          _update = result;
        });
      }
    } catch (_) {
      if (_current(generation)) setState(() => _updateFailed = true);
    } finally {
      if (_current(generation)) setState(() => _updateBusy = false);
    }
  }

  Future<void> _openRelease() async {
    final update = _update;
    if (_opening || update == null || !update.isNewer) return;
    final generation = _generation;
    setState(() {
      _opening = true;
      _openFailed = false;
    });
    try {
      final uri = Uri.parse(update.releaseUrl);
      if (uri.scheme != 'https' ||
          uri.host != 'github.com' ||
          uri.userInfo.isNotEmpty ||
          uri.hasPort ||
          uri.hasQuery ||
          uri.hasFragment ||
          !(uri.path == '/QingJ01/Pebble/releases' ||
              uri.path.startsWith('/QingJ01/Pebble/releases/'))) {
        throw StateError('Invalid release destination');
      }
      final confirmed = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(_zh ? '打开发布页？' : 'Open release page?'),
          content: Text(uri.toString(), textDirection: TextDirection.ltr),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(_zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, true),
              child: Text(_zh ? '打开' : 'Open'),
            ),
          ],
        ),
      );
      if (confirmed != true || !_current(generation)) return;
      final opened = await widget.openRelease(uri);
      if (_current(generation) && !opened) setState(() => _openFailed = true);
    } catch (_) {
      if (_current(generation)) setState(() => _openFailed = true);
    } finally {
      if (_current(generation)) setState(() => _opening = false);
    }
  }

  Future<void> _readLog() async {
    if (_logBusy) return;
    final generation = _generation;
    setState(() {
      _logBusy = true;
      _logFailed = false;
    });
    try {
      final log = await widget.loadLog();
      if (_current(generation)) setState(() => _log = log);
    } catch (_) {
      if (_current(generation)) setState(() => _logFailed = true);
    } finally {
      if (_current(generation)) setState(() => _logBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final update = _update;
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        middle: Text(_zh ? '关于与检查' : 'About and checks'),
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
                    Text(
                      'Pebble',
                      style: CupertinoTheme.of(context)
                          .textTheme
                          .navLargeTitleTextStyle,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _version == null
                          ? (_zh
                                ? '版本信息暂不可用，请重试检查。'
                                : 'Version unavailable. Retry the check.')
                          : '${_zh ? '源代码版本' : 'Source version'}: $_version',
                    ),
                    const SizedBox(height: 20),
                    Text(
                      _zh ? '健康检查只读取当前资料库中的账户列表，不验证邮箱连接，也不会更改邮件。' : 'Health checks only read accounts in the current profile. They do not test mailbox connections or change mail.',
                    ),
                    CupertinoButton(
                      key: const ValueKey('check-profile-health'),
                      onPressed: _healthBusy ? null : _checkHealth,
                      child: Text(_zh ? '检查资料库' : 'Check profile health'),
                    ),
                    if (_healthBusy)
                      CupertinoActivityIndicator(
                        animating: ModalRoute.isCurrentOf(context) ?? true,
                      ),
                    if (_health != null)
                      Semantics(liveRegion: true, child: Text(_health!)),
                    if (_healthFailed)
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          _zh ? '无法读取当前资料库，请检查访问权限后重试。' : 'The current profile could not be read. Check access and retry.',
                        ),
                      ),
                    const SizedBox(height: 28),
                    Text(
                      _zh ? '检查更新会连接 GitHub，仅比较版本；不会自动下载或安装。商店版本请在相应商店更新。' : 'Checking connects to GitHub and compares versions only. Nothing is downloaded or installed automatically. Update store editions through their store.',
                    ),
                    CupertinoButton(
                      key: const ValueKey('check-app-update'),
                      onPressed: _updateBusy || _opening ? null : _checkUpdate,
                      child: Text(_zh ? '检查更新' : 'Check for updates'),
                    ),
                    if (_updateBusy)
                      CupertinoActivityIndicator(
                        animating: ModalRoute.isCurrentOf(context) ?? true,
                      ),
                    if (update != null)
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          update.isNewer
                              ? '${_zh ? '有新版本' : 'New version available'}: ${update.latestVersion}'
                              : '${_zh ? '没有更新的版本' : 'No newer version'} (${update.latestVersion})',
                        ),
                      ),
                    if (_updateFailed)
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          _zh ? '更新信息暂不可用，请检查连接后重试。' : 'Update information is unavailable. Check the connection and retry.',
                        ),
                      ),
                    if (update?.isNewer == true)
                      CupertinoButton(
                        key: const ValueKey('open-release-page'),
                        onPressed: _opening ? null : _openRelease,
                        child: Text(_zh ? '查看发布页' : 'View release page'),
                      ),
                    if (_openFailed)
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          _zh ? '无法在外部应用打开发布页，请重试。' : 'The release page could not be opened externally. Retry.',
                        ),
                      ),
                    const SizedBox(height: 28),
                    Text(
                      _zh ? '诊断日志只显示最近内容，路径不会暴露给其他应用。' : 'Diagnostics show only the recent log tail and never hand the file to another app.',
                    ),
                    CupertinoButton(
                      key: const ValueKey('read-app-log'),
                      onPressed: _logBusy ? null : _readLog,
                      child: Text(_zh ? '读取诊断日志' : 'Read diagnostic log'),
                    ),
                    if (_logBusy)
                      CupertinoActivityIndicator(
                        animating: ModalRoute.isCurrentOf(context) ?? true,
                      ),
                    if (_log != null)
                      Text(
                        '${_log!.truncated ? (_zh ? '日志已截断' : 'Log truncated') : (_zh ? '完整日志' : 'Full log')}\n${_log!.content}',
                      ),
                    if (_logFailed)
                      Text(
                        _zh ? '无法读取诊断日志，请稍后重试。' : 'The diagnostic log could not be read. Retry later.',
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
