import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'pebble_secondary.dart';
import 'deep_settings_layout.dart';
import 'pebble_form.dart';
import 'pebble_tokens.dart';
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

  String _t(String zh, String en) => _zh ? zh : en;
  void _diagnostics() {
    final generation = _generation;
    Navigator.of(context).push(
      CupertinoPageRoute<void>(
        builder: (_) => _DiagnosticsPanel(
          load: () async {
            if (!_current(generation)) throw StateError('Page changed');
            final result = await widget.loadLog();
            if (!_current(generation)) throw StateError('Page changed');
            return result;
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final update = _update;
    return PebbleWorkspacePage(
      area: PebbleArea.device,
      navigationBar: CupertinoNavigationBar(
        middle: Text(_t('关于与检查', 'About and checks')),
      ),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 20, 24, 30),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ToolTitle(
                'Pebble',
                _version == null
                    ? _t('版本信息暂不可用', 'Version unavailable')
                    : _t('源代码版本：$_version', 'Source version: $_version'),
                icon: CupertinoIcons.envelope,
              ),
              ToolSection(_t('资料库健康检查', 'Profile health'), [
                ToolCommand(
                  'check-profile-health',
                  _t('检查资料库', 'Check profile health'),
                  CupertinoIcons.heart,
                  _healthBusy ? null : _checkHealth,
                ),
                ToolHint(
                  _t(
                    '只检查资料库是否可读，不连接邮箱或更改邮件。',
                    'Checks local readability without connecting to mailboxes or changing mail.',
                  ),
                ),
                if (_healthBusy) const CupertinoActivityIndicator(),
                if (_health != null) PebbleFormStatus(_health!),
                if (_healthFailed)
                  PebbleFormStatus(
                    _t(
                      '无法读取当前资料库，请检查访问权限后重试。',
                      'The current profile could not be read. Check access and retry.',
                    ),
                    error: true,
                  ),
              ]),
              ToolSection(_t('版本更新', 'Updates'), [
                ToolCommand(
                  'check-app-update',
                  _t('检查更新', 'Check for updates'),
                  CupertinoIcons.arrow_down_circle,
                  _updateBusy || _opening ? null : _checkUpdate,
                ),
                ToolHint(
                  _t(
                    '只向 GitHub 查询版本，不会自动安装。商店版请在商店更新。',
                    'Checks GitHub for a newer version without installing it. Store editions update through their store.',
                  ),
                ),
                if (_updateBusy || _opening)
                  CupertinoActivityIndicator(
                    animating: ModalRoute.isCurrentOf(context) ?? true,
                  ),
                if (update != null)
                  PebbleFormStatus(
                    update.isNewer
                        ? '${_t('有新版本', 'New version available')}: ${update.latestVersion}'
                        : '${_t('没有更新的版本', 'No newer version')} (${update.latestVersion})',
                  ),
                if (update?.isNewer == true)
                  ToolCommand(
                    'open-release-page',
                    _t('查看发布页', 'View release page'),
                    CupertinoIcons.arrow_up_right_square,
                    _opening ? null : _openRelease,
                  ),
                if (_updateFailed)
                  PebbleFormStatus(
                    _t(
                      '更新信息暂不可用，请检查连接后重试。',
                      'Update information is unavailable. Check the connection and retry.',
                    ),
                    error: true,
                  ),
                if (_openFailed)
                  PebbleFormStatus(
                    _t(
                      '无法在外部应用打开发布页，请重试。',
                      'The release page could not be opened externally. Retry.',
                    ),
                    error: true,
                  ),
              ]),
              ToolSection(_t('诊断与日志', 'Diagnostics and logs'), [
                ToolCommand(
                  'open-diagnostics',
                  _t('查看诊断日志', 'View diagnostic log'),
                  CupertinoIcons.doc_text_search,
                  _diagnostics,
                ),
              ]),
            ],
          ),
        ),
      ),
    );
  }
}

class _DiagnosticsPanel extends StatefulWidget {
  const _DiagnosticsPanel({required this.load});
  final Future<AppLogSnapshot> Function() load;
  @override
  State<_DiagnosticsPanel> createState() => _DiagnosticsPanelState();
}

class _DiagnosticsPanelState extends State<_DiagnosticsPanel> {
  bool busy = false, failed = false;
  AppLogSnapshot? log;
  Future<void> _load() async {
    if (busy) return;
    setState(() {
      busy = true;
      failed = false;
      log = null;
    });
    try {
      final value = await widget.load();
      if (mounted) setState(() => log = value);
    } catch (_) {
      if (mounted) setState(() => failed = true);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext c) {
    final zh = Localizations.localeOf(c).languageCode == 'zh';
    String t(String a, String b) => zh ? a : b;
    return PebbleWorkspacePage(
      key: const ValueKey('diagnostic-page'),
      area: PebbleArea.device,
      navigationBar: CupertinoNavigationBar(
        previousPageTitle: t('关于', 'About'),
        middle: Text(t('本机诊断', 'Local diagnostics')),
      ),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 22, 24, 30),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ToolTitle(
                t('诊断日志', 'Diagnostic log'),
                t(
                  '仅在本机读取最近的运行记录，不会上传。',
                  'View recent activity on this device. Nothing is uploaded.',
                ),
                icon: CupertinoIcons.doc_text,
              ),
              ToolCommand(
                'read-app-log',
                log == null
                    ? t('读取最近日志', 'Read recent log')
                    : t('刷新日志', 'Refresh log'),
                CupertinoIcons.refresh,
                busy ? null : _load,
                primary: log == null,
              ),
              if (busy) const CupertinoActivityIndicator(),
              if (failed)
                PebbleFormStatus(
                  t(
                    '无法读取诊断日志，请稍后重试。',
                    'The diagnostic log could not be read. Retry later.',
                  ),
                  error: true,
                ),
              if (log != null) ...[
                const SizedBox(height: 16),
                ToolSection(
                  log!.truncated
                      ? t('最近的片段', 'Recent excerpt')
                      : t('完整日志', 'Full log'),
                  [
                    if (log!.content.isEmpty)
                      ToolHint(t('当前没有可显示的记录。', 'No entries to display.'))
                    else
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: PebbleColors.sunken.resolveFrom(c),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          log!.content,
                          textDirection: TextDirection.ltr,
                          style: TextStyle(
                            fontFamily: 'Menlo',
                            fontSize: 13,
                            height: 1.65,
                            color: PebbleColors.text.resolveFrom(c),
                          ),
                        ),
                      ),
                  ],
                ),
              ] else if (!busy && !failed)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: ToolHint(
                    t(
                      '按需读取，最多显示最近 64 KiB。',
                      'Read on demand, up to the latest 64 KiB.',
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
