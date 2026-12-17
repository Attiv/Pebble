import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_form.dart';
import 'pebble_secondary.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'profile_accounts.dart';
import 'mail_actions.dart';
import 'rust_api.dart';

/// Non-secret pilot selector, not a device token, email or Google confirmation code.
Future<String> gmailPilotBinding(String d, String a) async {
  final bytes = (await Sha256().hash(
    utf8.encode('pebble-pilot-v1\u0000$d\u0000$a'),
  )).bytes;
  return bytes.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
}

/// Invite mode binds one selection to its exact device, local account and Gmail identity.
/// This opaque identifier never contains the email, device token or authorization code.
Future<String> gmailInviteBinding(
  String device,
  String account,
  String email,
) async {
  final bytes = (await Sha256().hash(
    utf8.encode(
      'pebble-invite-v2\u0000$device\u0000$account\u0000${email.trim().toLowerCase()}',
    ),
  )).bytes;
  return bytes.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
}

class GmailRelayPairingPage extends StatefulWidget {
  const GmailRelayPairingPage({
    super.key,
    required this.directory,
    required this.actions,
    required this.expected,
    this.loadAccounts = loadProfileSyncAccounts,
    this.openAuthorization,
  });
  final LoadSyncAccounts loadAccounts;
  final Future<bool> Function(Uri)? openAuthorization;
  final String directory;
  final ProfileMailActions actions;
  final PushSettings expected;
  @override
  State<GmailRelayPairingPage> createState() => _GState();
}

class _GState extends State<GmailRelayPairingPage> {
  String? selected, flow;
  bool busy = false;
  bool? connected;
  String message = '';
  late final accounts = _load();
  final code = TextEditingController();
  bool get zh => Localizations.localeOf(context).languageCode == 'zh';
  Future<List<AccountSummary>> _load() async {
    final data = await widget.loadAccounts();
    if (data.directory != widget.directory) throw StateError('Profile changed');
    return data.accounts.where((a) => a.provider == 'gmail').toList();
  }

  @override
  void dispose() {
    code.dispose();
    super.dispose();
  }

  Future<void> op(String id, String cmd) async {
    if (busy) return;
    setState(() {
      busy = true;
      message = '';
      if (selected != id) {
        selected = id;
        connected = null;
        flow = null;
        code.clear();
      }
    });
    try {
      final result = await widget.actions.gmailRelayConnection(
        directory: widget.directory,
        expected: widget.expected,
        accountId: id,
        operation: cmd,
        flow: cmd == 'finish' ? flow : null,
        code: cmd == 'finish' ? code.text.trim() : null,
        isCurrent: () => mounted && selected == id,
      );
      if (!mounted || selected != id) return;
      if (cmd == 'start') {
        flow = result['flow'];
        code.clear();
        final url = Uri.parse(result['url']!);
        if (!await (widget.openAuthorization?.call(url) ??
            launchUrl(url, mode: LaunchMode.externalApplication)))
          throw StateError('Browser unavailable');
      } else {
        connected = result['enabled'] == 'true';
        if (cmd != 'status') {
          flow = null;
          code.clear();
        }
      }
    } catch (_) {
      if (mounted) message = zh ? '未能完成。请确认此设备已注册且中继已开通；确认码失效时请重新授权。' : 'Could not finish. Check your device registration and whether the relay supports Gmail. For an expired code, authorize again.';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PebbleWorkspacePage(area: PebbleArea.device,
    navigationBar: CupertinoNavigationBar(
      middle: Text(zh ? 'Gmail 锁屏提醒' : 'Gmail lock-screen alerts'),
    ),
    child: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Text(
                zh
                    ? '允许中继在手机锁屏时检查新到收件箱的邮件。配对只向中继发送你选择的 Gmail 地址，再由 Google 单独授权读取邮件变更标识和标签。不上传其他邮箱、手机凭据，也不读取正文、附件或发送邮件。'
                    : 'Allow the relay to detect incoming mail while your phone is locked. Pairing sends only your selected Gmail address to the relay. Google grants separate metadata-only permission. No other account credentials, bodies, attachments or sending.',
              ),
              FutureBuilder<List<AccountSummary>>(
                future: accounts,
                builder: (c, s) {
                  if (s.hasError)
                    return Text(zh ? '资料库不可用' : 'Library unavailable');
                  if (!s.hasData) return const CupertinoActivityIndicator();
                  if (s.data!.isEmpty)
                    return Text(zh ? '没有 Gmail 账户' : 'No Gmail accounts');
                  return Column(
                    children: [
                      for (final a in s.data!)
                        CupertinoListTile(
                          title: Text(a.email, overflow: TextOverflow.ellipsis),
                          trailing: selected == a.id
                              ? const Icon(CupertinoIcons.check_mark)
                              : const Icon(CupertinoIcons.chevron_forward),
                          onTap: busy ? null : () => op(a.id, 'status'),
                        ),
                    ],
                  );
                },
              ),
              if (selected != null) ...[
                CupertinoButton(
                  onPressed: busy
                      ? null
                      : () async {
                          final id = selected!;
                          final binding =
                              const bool.fromEnvironment(
                                'PEBBLE_GMAIL_INVITE_BETA',
                              )
                              ? await gmailInviteBinding(
                                  widget.expected.deviceId,
                                  id,
                                  (await accounts)
                                      .firstWhere((account) => account.id == id)
                                      .email,
                                )
                              : await gmailPilotBinding(
                                  widget.expected.deviceId,
                                  id,
                                );
                          if (!mounted || selected != id) return;
                          await Clipboard.setData(ClipboardData(text: binding));
                          if (mounted)
                            setState(
                              () => message = zh
                                  ? '已复制试用设备与邮箱的配对编号（不是 Google 确认码）。'
                                  : 'Copied pilot identifier for this device and mailbox (not the Google confirmation code).',
                            );
                        },
                  child: Text(zh ? '复制试用配对编号' : 'Copy pilot identifier'),
                ),
                const SizedBox(height: 16),
                if (connected != null)
                  Text(
                    connected!
                        ? (zh ? '此设备已连接' : 'Connected for this device')
                        : (zh ? '此设备尚未授权' : 'Not authorized for this device'),
                  ),
                if (connected != true)
                  pebblePrimaryButton(
                    context,
                    onPressed: busy ? null : () => op(selected!, 'start'),
                    child: Text(zh ? '在 Google 授权' : 'Authorize at Google'),
                  ),
                if (flow != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    zh ? '把浏览器显示的 8 位确认码填在这里。不要发给任何人。' : 'Enter the eight-digit code from your browser here. Do not share it.',
                  ),
                  CupertinoTextField(
                    controller: code,
                    keyboardType: TextInputType.number,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(8),
                    ],
                    placeholder: zh ? '8 位确认码' : '8-digit code',
                    onChanged: (_) => setState(() {}),
                  ),
                  CupertinoButton(
                    onPressed: busy || code.text.length != 8
                        ? null
                        : () => op(selected!, 'finish'),
                    child: Text(zh ? '完成连接' : 'Finish connecting'),
                  ),
                ],
                if (connected == true)
                  CupertinoButton(
                    onPressed: busy ? null : () => op(selected!, 'remove'),
                    child: Text(
                      zh
                          ? '停止此设备的 Gmail 提醒'
                          : 'Stop Gmail alerts on this device',
                    ),
                  ),
              ],
              if (busy) const CupertinoActivityIndicator(),
              if (message.isNotEmpty)
                Semantics(liveRegion: true, child: Text(message)),
            ],
          ),
        ),
      ),
    ),
  );
}
