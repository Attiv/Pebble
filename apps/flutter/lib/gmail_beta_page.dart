import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_form.dart';
import 'pebble_secondary.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'gmail_beta_client.dart';
import 'pebble_touch.dart';
import 'pebble_tokens.dart';
import 'gmail_beta_pending.dart';
import 'profile_accounts.dart';
import 'rust_api.dart';

class GmailBetaPage extends StatefulWidget {
  const GmailBetaPage({
    super.key,
    required this.directory,
    this.loadAccounts = loadProfileSyncAccounts,
    this.createClient,
    this.launchBrowser,
    this.pending = const NativeGmailBetaPending(),
    this.alertPreference,
  });

  final String directory;
  final LoadSyncAccounts loadAccounts;
  final GmailBetaClient Function()? createClient;
  final Future<bool> Function(Uri)? launchBrowser;
  final GmailBetaPending pending;
  final Future<bool> Function(String operation, String slot, bool? value)?
  alertPreference;

  @override
  State<GmailBetaPage> createState() => _GmailBetaPageState();
}

class _GmailBetaPageState extends State<GmailBetaPage> {
  late final _client = widget.createClient?.call() ?? GmailBetaClient();
  late final _accounts = _load();
  final _invite = TextEditingController();
  final _response = TextEditingController();
  AccountSummary? _account;
  bool _waiting = false;
  bool _enabled = false;
  bool _needsInvite = true;
  bool _alertPreview = false;
  bool _previewSaving = false;
  String? _flow;

  static const _alertChannel = MethodChannel(
    'com.vitta.pebble/gmail-invite-beta',
  );

  Future<bool> _localAlert(
    String op,
    AccountSummary account, [
    bool? value,
  ]) async {
    try {
      final custom = widget.alertPreference;
      if (custom != null)
        return await custom(op, await _client.accountLabel(account.id), value);
      if (!Platform.isIOS) return false;
      return await _alertChannel.invokeMethod<bool>(op, {
            'directory': widget.directory,
            'accountLabel': await _client.accountLabel(account.id),
            if (value != null) 'value': value,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _changeAlertPreview(bool value) async {
    final account = _account;
    if (account == null || _waiting || _previewSaving) return;
    setState(() => _previewSaving = true);
    final saved = await _localAlert('setAlertPreview', account, value);
    if (!mounted || account != _account) return;
    setState(() {
      _previewSaving = false;
      if (saved)
        _alertPreview = value;
      else
        _feedback = _t(
          '未能保存此 iPhone 的预览设置。',
          'Could not save preview settings on this iPhone.',
        );
    });
  }

  String? _feedback;

  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  String _t(String zh, String en) => _zh ? zh : en;

  Future<List<AccountSummary>> _load() async {
    final p = await widget.loadAccounts();
    if (p.directory != widget.directory) {
      throw StateError('Library changed');
    }
    return p.accounts.where((a) => a.provider == 'gmail').toList();
  }

  @override
  void dispose() {
    _client.close();
    _invite.dispose();
    _response.dispose();
    super.dispose();
  }

  Future<void> _select(AccountSummary account) async {
    setState(() {
      _account = account;
      _waiting = true;
      _enabled = false;
      _needsInvite = true;
      _alertPreview = false;
      _previewSaving = false;
      _flow = null;
      _feedback = null;
      _invite.clear();
      _response.clear();
    });
    try {
      final allowed = await _localAlert('alertPreview', account);
      if (!mounted || _account != account) return;
      setState(() => _alertPreview = allowed);
      final tag = await _client.accountLabel(account.id);
      final flow = await widget.pending.load(widget.directory, tag);
      if (flow == null || !mounted || _account != account) return;
      // No Google browser action repeats. A signed read can clear a stale local
      // reference after successful enrollment or when the relay has lost it.
      Map<String, dynamic>? state;
      try {
        state = await _client.send(
          operation: 'status',
          account: account.id,
          email: account.email,
        );
      } catch (_) {}
      if (!mounted || _account != account) return;
      if (state?['enabled'] == true || state?['needs_invite'] == true) {
        await _clearPending(account);
        if (mounted && _account == account)
          setState(() {
            _enabled = state?['enabled'] == true;
            _needsInvite = state?['needs_invite'] != false;
          });
      } else {
        setState(() {
          _flow = flow;
          _needsInvite = false;
          _feedback = _t(
            '已恢复此邮箱的授权进度。请输入浏览器的 8 位完成码。',
            'Authorization resumed. Enter the eight-digit code from your browser.',
          );
        });
      }
    } catch (_) {
      // A missing/locked local reference is never treated as permission.
    } finally {
      if (mounted && _account == account) setState(() => _waiting = false);
    }
  }

  Future<void> _clearPending(AccountSummary account) async {
    try {
      await widget.pending.clear(
        widget.directory,
        await _client.accountLabel(account.id),
      );
    } catch (_) {}
  }

  Future<void> _startAgain() async {
    final account = _account;
    if (account == null || _waiting) return;
    setState(() => _waiting = true);
    await _clearPending(account);
    if (!mounted || _account != account) return;
    setState(() {
      _flow = null;
      _response.clear();
      _waiting = false;
    });
    await _run('status');
  }

  Future<void> _copy() async {
    final account = _account;
    if (account == null) return;
    try {
      final code = await _client.publicPairId(account.id);
      if (!mounted || _account != account) return;
      await Clipboard.setData(ClipboardData(text: code));
      if (mounted) {
        setState(
          () => _feedback = _t(
            '已复制设备配对编号。它不是邀请码。',
            'Pairing identifier copied. It is not an invitation.',
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _feedback = _t(
            '无法读取设备配对编号。',
            'The device pairing identifier is unavailable.',
          ),
        );
      }
    }
  }

  Future<void> _run(String op) async {
    final account = _account;
    if (_waiting || account == null) return;
    if (op == 'start') {
      final accepted = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(_t('连接 Gmail 锁屏试用？', 'Connect Gmail alerts beta?')),
          content: Text(
            _t(
              '只向独立试用服务发送所选 Gmail 地址和此设备的 Apple 推送令牌；不会上传其他邮箱或现有推送凭据。Google 还会单独询问是否允许读取邮件变更标识。',
              'Only the selected Gmail address and this device’s Apple push token go to the beta relay. No other accounts or existing relay credentials are sent. Google will separately ask for permission to read change metadata.',
            ),
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.of(dialog).pop(false),
              child: Text(_t('取消', 'Cancel')),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.of(dialog).pop(true),
              child: Text(_t('继续', 'Continue')),
            ),
          ],
        ),
      );
      if (!mounted || _account != account || accepted != true) return;
    }
    setState(() {
      _waiting = true;
      _feedback = null;
    });
    try {
      final current = await _load();
      if (!mounted ||
          _account != account ||
          !current.any((x) => x.id == account.id && x.email == account.email)) {
        throw const GmailBetaFailure(GmailBetaIssue.invalid);
      }
      final result = await _client.send(
        operation: op,
        account: account.id,
        email: account.email,
        invite: op == 'start' ? _invite.text.trim() : null,
        flow: op == 'finish' ? _flow : null,
        code: op == 'finish' ? _response.text.trim() : null,
      );
      if (!mounted || _account != account) return;
      if (op == 'start') {
        final flow = result['flow'];
        final url = result['url'];
        if (flow is! String || url is! String) {
          throw const GmailBetaFailure(GmailBetaIssue.invalid);
        }
        final check = verifyBetaGoogleUrl(url, gmailBetaOrigin);
        final tag = await _client.accountLabel(account.id);
        var stored = false;
        try {
          stored = await widget.pending.save(widget.directory, tag, flow);
        } catch (_) {}
        if (!mounted || _account != account) return;
        if (!stored) {
          setState(
            () => _feedback = _t(
              '未能安全保存授权进度，未打开 Google。请在 Pebble 前台重试。',
              'Could not safely save the authorization. Google was not opened.',
            ),
          );
          return;
        }
        setState(() {
          _flow = flow;
          _invite.clear();
          _response.clear();
        });
        final opened =
            await (widget.launchBrowser?.call(check) ??
                launchUrl(check, mode: LaunchMode.externalApplication));
        if (!opened) throw const GmailBetaFailure(GmailBetaIssue.browser);
      } else {
        if (result['enabled'] is! bool || result['needs_invite'] is! bool) {
          throw const GmailBetaFailure(GmailBetaIssue.invalid);
        }
        final completed =
            op == 'finish' ||
            op == 'remove' ||
            result['enabled'] == true ||
            (op == 'status' && result['needs_invite'] == true);
        if (completed) await _clearPending(account);
        if (!mounted || _account != account) return;
        if (op == 'remove' || result['enabled'] == true) {
          await _localAlert(
            'noteAlertEnrollment',
            account,
            result['enabled'] == true,
          );
        }
        if (!mounted || _account != account) return;
        setState(() {
          _enabled = result['enabled'] == true;
          _needsInvite = result['needs_invite'] != false;
          if (op != 'status' || completed) {
            _flow = null;
            _response.clear();
          }
          if (op == 'finish') {
            _feedback = _t(
              '此设备已连上 Gmail 锁屏提醒。',
              'Gmail alerts are connected for this device.',
            );
          }
          if (op == 'status') {
            final mailboxStatus = _enabled
                ? _t(
                    '已连接，Gmail 锁屏提醒已启用。',
                    'Connected. Gmail lock-screen alerts are enabled.',
                  )
                : _flow != null
                ? _t(
                    '授权待完成。回到 Pebble 输入浏览器的 8 位确认码。',
                    'Authorization pending. Enter the eight-digit code.',
                  )
                : _needsInvite
                ? _t(
                    '试用中继可连接，此 Gmail 尚未连接；需要邀请码。',
                    'Beta relay reachable. This Gmail needs an invitation.',
                  )
                : _t(
                    '试用中继可连接，此 Gmail 尚未连接；可继续授权。',
                    'Beta relay reachable. This Gmail can continue authorization.',
                  );
            _feedback = '${account.email}\n$mailboxStatus';
          }
          if (op == 'remove') {
            _feedback = _t(
              '已停止此设备的 Gmail 试用提醒。',
              'Gmail beta alerts stopped for this device.',
            );
          }
        });
      }
    } on GmailBetaFailure catch (e) {
      if (mounted) {
        setState(() {
          final reason = switch (e.issue) {
            GmailBetaIssue.denied => _t(
              '该设备或邮箱未获邀请，或邀请码已用过、已过期。',
              'This device or mailbox is not invited, or the invite was used or expired.',
            ),
            GmailBetaIssue.unavailable => _t(
              '未找到试用中继入口。现有推送不受影响。',
              'The beta relay endpoint was not found. Existing alerts are unchanged.',
            ),
            GmailBetaIssue.temporary => switch (op) {
              'finish' => _t(
                '试用中继已收到确认，但暂未启用 Gmail 提醒。已保留本次进度，稍后点「完成连接」再试。',
                'Confirmation reached the relay, but Gmail alerts could not be enabled. Progress was kept; try Finish connecting again later.',
              ),
              'status' => _t(
                '暂时无法确认此邮箱的试用状态。现有推送不受影响。',
                'This mailbox’s beta state could not be confirmed. Existing alerts are unchanged.',
              ),
              _ => _t(
                '试用中继暂时无法完成这一步。稍后再试。',
                'The beta relay could not complete this step. Try again later.',
              ),
            },
            GmailBetaIssue.browser => _t(
              '未能打开有效的 Google 授权页面。',
              'A valid Google authorization page could not be opened.',
            ),
            GmailBetaIssue.invalid => _t(
              '未能完成。请检查确认码，或重新授权。',
              'Could not finish. Check your confirmation code or start again.',
            ),
          };
          _feedback = '${account.email}\n$reason';
        });
      }
    } on PlatformException catch (e) {
      if (mounted) {
        setState(
          () => _feedback = e.code == 'beta_notifications_denied'
              ? _t(
                  '系统通知已关闭，请在 iPhone 设置中允许 Pebble 通知。',
                  'Enable Pebble notifications in iPhone Settings.',
                )
              : _t(
                  '无法取得设备的通知令牌。现有推送不受影响。',
                  'The device notification token is unavailable. Existing alerts are unchanged.',
                ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _feedback = _t(
            '暂时无法连接试用中继，请稍后重试。',
            'Could not reach the beta relay. Try again.',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _waiting = false);
    }
  }

  Widget _step(int n, String title) => Padding(
    padding: const EdgeInsetsDirectional.fromSTEB(0, 12, 0, 7),
    child: Semantics(
      header: true,
      child: Row(
        children: [
          ExcludeSemantics(
            child: Container(
              width: 26,
              height: 26,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: PebbleTouch.wash(
                  context,
                  PebbleColors.accent.resolveFrom(context),
                ),
              ),
              child: Text(
                '$n',
                textScaler: TextScaler.noScaling,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: PebbleTouch.ink(
                    PebbleColors.accent.resolveFrom(context),
                    PebbleColors.card.resolveFrom(context),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w600,
                color: PebbleColors.text.resolveFrom(context),
              ),
            ),
          ),
        ],
      ),
    ),
  );
  @override
  Widget build(BuildContext context) => PebbleWorkspacePage(area: PebbleArea.device,
    backgroundColor: PebbleColors.sidebar.resolveFrom(context),
    navigationBar: CupertinoNavigationBar(
      middle: Text(_t('Gmail 锁屏提醒试用', 'Gmail alerts beta')),
    ),
    child: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Semantics(
                header: true,
                child: Text(
                  _t('锁屏时接收新邮件', 'New mail on your lock screen'),
                  style: TextStyle(
                    color: PebbleColors.text.resolveFrom(context),
                    fontWeight: FontWeight.w700,
                    fontSize: 21,
                    height: 1.2,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                style: TextStyle(
                  fontSize: 14,
                  height: 1.4,
                  color: PebbleColors.textSecondary.resolveFrom(context),
                ),
                _t(
                  '参加邀请试用，不改变原有收发和 163 通知。只授权所选 Gmail 的新邮件变更，不读取正文或附件。',
                  'Invitation only. Existing mail and other notifications stay unchanged. Only allow Gmail change metadata, not bodies or attachments.',
                ),
              ),
              _step(1, _t('选择邮箱', 'Choose a mailbox')),
              FutureBuilder<List<AccountSummary>>(
                future: _accounts,
                builder: (context, data) {
                  if (data.hasError) {
                    return Text(
                      _t(
                        '无法读取当前资料库。',
                        'The current library could not be read.',
                      ),
                    );
                  }
                  if (!data.hasData) return const CupertinoActivityIndicator();
                  if (data.data!.isEmpty) {
                    return Text(
                      _t(
                        '此资料库没有 Gmail。',
                        'There are no Gmail accounts in this library.',
                      ),
                    );
                  }
                  return Column(
                    children: [
                      for (final entry in data.data!)
                        CupertinoListTile(
                          backgroundColor: PebbleColors.card.resolveFrom(
                            context,
                          ),
                          leading: ExcludeSemantics(
                            child: Icon(
                              CupertinoIcons.envelope,
                              size: 18,
                              color: PebbleColors.textSecondary.resolveFrom(
                                context,
                              ),
                            ),
                          ),
                          title: Text(
                            entry.email,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Icon(
                            _account == entry
                                ? CupertinoIcons.check_mark
                                : CupertinoIcons.chevron_forward,
                          ),
                          onTap: _waiting ? null : () => _select(entry),
                        ),
                    ],
                  );
                },
              ),
              if (_account != null) ...[
                _step(
                  2,
                  _enabled
                      ? _t('管理提醒', 'Manage alerts')
                      : _flow == null
                      ? _t('连接 Google', 'Connect Google')
                      : _t('返回 Pebble 完成连接', 'Return to Pebble to finish'),
                ),
                if (!_enabled && _flow == null) ...[
                  if (_needsInvite)
                    CupertinoTextField(
                      key: const ValueKey('gmail-beta-invite'),
                      controller: _invite,
                      obscureText: true,
                      autocorrect: false,
                      enableSuggestions: false,
                      placeholder: _t('一次性邀请码', 'One-time invitation'),
                      onChanged: (_) => setState(() {}),
                    ),
                  pebblePrimaryButton(
                    context,
                    onPressed:
                        _waiting ||
                            (_needsInvite && _invite.text.trim().length != 43)
                        ? null
                        : () => _run('start'),
                    child: Text(_t('去 Google 授权', 'Authorize with Google')),
                  ),
                ],
                if (_flow != null) ...[
                  Text(
                    _t(
                      '返回后输入浏览器显示的 8 位确认码。不要分享。',
                      'Enter the eight-digit code shown in your browser. Do not share it.',
                    ),
                  ),
                  CupertinoTextField(
                    key: const ValueKey('gmail-beta-browser-code'),
                    controller: _response,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 15,
                      vertical: 12,
                    ),
                    placeholder: '00000000',
                    style: TextStyle(
                      fontSize: 22,
                      letterSpacing: 3,
                      fontWeight: FontWeight.w600,
                      color: PebbleColors.text.resolveFrom(context),
                    ),
                    keyboardType: TextInputType.number,
                    autocorrect: false,
                    enableSuggestions: false,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(8),
                    ],
                    onChanged: (_) => setState(() {}),
                  ),
                  pebblePrimaryButton(
                    context,
                    onPressed: _waiting || _response.text.length != 8
                        ? null
                        : () => _run('finish'),
                    child: Text(_t('完成连接', 'Finish connecting')),
                  ),
                  CupertinoButton(
                    onPressed: _waiting ? null : _startAgain,
                    child: Text(_t('重来', 'Start again')),
                  ),
                ],
                if (_enabled)
                  CupertinoListTile(
                    title: Text(_t('预览发件人与主题', 'Preview sender and subject')),
                    subtitle: Text(
                      _t(
                        '仅在 iPhone 上读取。不显示正文，并遵循系统通知预览设置。',
                        'Fetched only on this iPhone. Never shows the body; follows iOS notification previews.',
                      ),
                    ),
                    trailing: CupertinoSwitch(
                      value: _alertPreview,
                      onChanged: _waiting || _previewSaving
                          ? null
                          : _changeAlertPreview,
                    ),
                  ),
                if (_enabled)
                  CupertinoButton(
                    onPressed: _waiting ? null : () => _run('remove'),
                    child: Text(
                      _t('停止此设备的试用提醒', 'Stop beta alerts on this device'),
                    ),
                  ),
                CupertinoButton(
                  onPressed: _waiting ? null : _copy,
                  child: Text(_t('复制设备配对编号', 'Copy device pairing identifier')),
                ),
                CupertinoButton(
                  onPressed: _waiting ? null : () => _run('status'),
                  child: Text(_t('检查试用状态', 'Check beta status')),
                ),
              ],
              if (_waiting) const CupertinoActivityIndicator(),
              if (_feedback != null)
                Semantics(
                  liveRegion: true,
                  child: Container(
                    margin: const EdgeInsets.only(top: 9),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: PebbleColors.card.resolveFrom(context),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Text(
                      _feedback!,
                      style: TextStyle(
                        fontSize: 15,
                        height: 1.45,
                        color: PebbleColors.text.resolveFrom(context),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}
