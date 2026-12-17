import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_touch.dart';
import 'pebble_tokens.dart';
import 'message_reading_theme.dart';
import 'rust_api.dart';

String messageSenderInitials(String name, String address) {
  final source = name.trim().isNotEmpty
      ? name.trim()
      : address.split('@').first.trim();
  final words = source
      .split(RegExp(r'[\s._+\-]+'))
      .where((word) => word.isNotEmpty)
      .toList();
  if (words.isEmpty) return '?';
  final head = words.first.characters.first;
  if (RegExp(r'[\u3400-\u9fff\uf900-\ufaff\u3040-\u30ff\uac00-\ud7af]')
      .hasMatch(head)) {
    return head;
  }
  return (words.length > 1
          ? '$head${words[1].characters.first}'
          : words.first.characters.take(2).join())
      .toUpperCase();
}

enum MessageHeaderSection { complete, subject, identity }

List<EmailRecipient> _uniqueRecipients(List<EmailRecipient> recipients) {
  final seen = <String>{};
  return recipients.where((recipient) {
    final address = recipient.address.trim().toLowerCase();
    return address.isNotEmpty && seen.add(address);
  }).toList();
}

class MessageHeader extends StatelessWidget {
  const MessageHeader({
    super.key,
    required this.detail,
    required this.chinese,
    required this.readingTheme,
    required this.recipientsExpanded,
    required this.onToggleRecipients,
    required this.onShowAddresses,
    this.addressActionStatus,
    this.section = MessageHeaderSection.complete,
  });

  final MessageDetail detail;
  final bool chinese;
  final MessageReadingTheme readingTheme;
  final bool recipientsExpanded;
  final VoidCallback onToggleRecipients;
  final void Function(String, List<EmailRecipient>) onShowAddresses;
  final String? addressActionStatus;
  final MessageHeaderSection section;

  String _date(BuildContext context) {
    final seconds = detail.dateSeconds.toInt();
    final unavailable = chinese ? '日期不可用' : 'Date unavailable';
    if (seconds < -8640000000000 || seconds > 8640000000000) {
      return unavailable;
    }
    try {
      final date = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
      final localizations = CupertinoLocalizations.of(context);
      final day = localizations.datePickerMediumDate(date);
      final year = localizations.datePickerYear(date.year);
      final fullDate = switch (localizations.datePickerDateOrder) {
        DatePickerDateOrder.dmy || DatePickerDateOrder.mdy => '$day $year',
        DatePickerDateOrder.ymd || DatePickerDateOrder.ydm => '$year $day',
      };
      return '$fullDate ${localizations.datePickerHour(date.hour)}:${localizations.datePickerMinute(date.minute)}';
    } on RangeError {
      return unavailable;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = readingTheme;
    final dark = CupertinoTheme.brightnessOf(context) == Brightness.dark;
    Color hex(String value) =>
        Color(int.parse('ff${value.substring(1)}', radix: 16));
    final page = hex(dark ? theme.darkPage : theme.lightPage);
    final surface = switch (theme) {
      MessageReadingTheme.card || MessageReadingTheme.mailbox =>
        CupertinoColors.systemBackground.resolveFrom(context),
      MessageReadingTheme.console => const Color(0xff12151b),
      MessageReadingTheme.wechat => dark ? const Color(0xff1e1e1e) : page,
      MessageReadingTheme.telegram =>
        dark ? const Color(0xff17212b) : CupertinoColors.white,
      MessageReadingTheme.imessage => dark ? const Color(0xff1c1c1e) : page,
      _ => page,
    };
    final ink = switch (theme) {
      MessageReadingTheme.letter => hex(dark ? '#ece5d8' : '#35302a'),
      MessageReadingTheme.console => const Color(0xffeef2f7),
      MessageReadingTheme.claude => hex(dark ? '#eee9e0' : '#2b2a26'),
      MessageReadingTheme.wechat => hex(dark ? '#e8e8e8' : '#191919'),
      MessageReadingTheme.telegram => hex(dark ? '#e8eef5' : '#212121'),
      _ => CupertinoColors.label.resolveFrom(context),
    };
    final (avatarBackground, avatarForeground) = switch (theme) {
      MessageReadingTheme.letter => (
        hex(dark ? '#2f2a23' : '#e8dcc6'),
        hex(dark ? '#d08a5a' : '#6b4c2a'),
      ),
      MessageReadingTheme.console => (
        const Color(0xff1e2d40),
        const Color(0xff8ec5ff),
      ),
      MessageReadingTheme.claude => (
        hex(dark ? '#332f2b' : '#f1e7db'),
        hex(dark ? '#e08b6e' : '#99452d'),
      ),
      MessageReadingTheme.wechat => (
        hex(dark ? '#333333' : '#e6e6e6'),
        hex(dark ? '#a9bdd5' : '#465b79'),
      ),
      MessageReadingTheme.telegram => (
        hex(dark ? '#22303f' : '#e7f0fd'),
        hex(dark ? '#5eb5f7' : '#1763a0'),
      ),
      MessageReadingTheme.imessage => (
        hex(dark ? '#2c2c2e' : '#e4e4ea'),
        hex(dark ? '#c4c4cc' : '#4c4d54'),
      ),
      _ => (
        PebbleTouch.wash(context, PebbleColors.accent.resolveFrom(context), .09),
        PebbleTouch.ink(PebbleColors.accent.resolveFrom(context), PebbleTouch.wash(context, PebbleColors.accent.resolveFrom(context),.09)),
      ),
    };
    final centered = theme == MessageReadingTheme.letter;
    final card = theme == MessageReadingTheme.card;
    final inset = card || centered || theme == MessageReadingTheme.claude;
    final avatarSize = switch (theme) {
      MessageReadingTheme.letter => 56.0,
      MessageReadingTheme.card => PebbleTouch.enabled ? 42.0 : 36.0,
      MessageReadingTheme.mailbox => 32.0,
      MessageReadingTheme.claude => 38.0,
      MessageReadingTheme.console || MessageReadingTheme.wechat => 40.0,
      _ => 44.0,
    };
    final avatarRadius = switch (theme) {
      MessageReadingTheme.card => avatarSize / 2,
      MessageReadingTheme.console => 10.0,
      MessageReadingTheme.claude => 12.0,
      MessageReadingTheme.wechat => 6.0,
      _ => avatarSize / 2,
    };
    final textTheme = CupertinoTheme.of(context).textTheme;
    final recipientGroups = [
      (chinese ? '收件人' : 'To', _uniqueRecipients(detail.toList)),
      (chinese ? '抄送' : 'Cc', _uniqueRecipients(detail.ccList)),
      (chinese ? '密送' : 'Bcc', _uniqueRecipients(detail.bccList)),
    ];
    final recipientCount = recipientGroups.fold(
      0,
      (count, group) => count + group.$2.length,
    );
    var remaining = recipientsExpanded ? recipientCount : 3;
    final visibleGroups = <(String, List<EmailRecipient>)>[];
    for (final (label, recipients) in recipientGroups) {
      final visible = recipients.take(remaining).toList();
      remaining -= visible.length;
      visibleGroups.add((label, visible));
    }
    final avatar = ExcludeSemantics(
      child: Container(
        key: const ValueKey('message-sender-avatar'),
        width: avatarSize,
        height: avatarSize,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: avatarBackground,
          borderRadius: BorderRadius.circular(avatarRadius),
        ),
        child: Text(
          messageSenderInitials(detail.fromName, detail.fromAddress),
          textScaler: TextScaler.noScaling,
          style: textTheme.textStyle.copyWith(
            color: avatarForeground,
            fontSize: centered ? 20 : 14,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
    final subject = Semantics(
      header: true,
      child: Text(
        key: const ValueKey('message-subject'),
        detail.subject.trim().isEmpty
            ? (chinese ? '（无主题）' : '(No subject)')
            : detail.subject,
        textAlign: centered ? TextAlign.center : TextAlign.start,
        style: textTheme.navLargeTitleTextStyle.copyWith(
          color: ink,
          fontSize: PebbleTouch.enabled ? (card ? theme.titleSize + 5 : theme.titleSize + 2) : theme.titleSize,
          height: card ? 1.24 : null,
          fontWeight: card ? FontWeight.w600 : textTheme.navLargeTitleTextStyle.fontWeight,
          letterSpacing: PebbleTouch.enabled && card ? -.4 : null,
          fontFamily: switch (theme) {
            MessageReadingTheme.letter => 'Georgia',
            MessageReadingTheme.claude => 'Iowan Old Style',
            _ => null,
          },
          fontFamilyFallback: centered || theme == MessageReadingTheme.claude
              ? const ['Songti SC', 'Times New Roman', 'serif']
              : null,
        ),
      ),
    );
    final identity = Column(
      crossAxisAlignment: centered
          ? CrossAxisAlignment.center
          : CrossAxisAlignment.stretch,
      children: [
        Semantics(
          container: true,
          hint: chinese ? '显示地址操作' : 'Show address actions',
          child: CupertinoButton(
            key: const ValueKey('message-sender-address'),
            padding: EdgeInsets.zero,
            alignment: centered
                ? Alignment.center
                : AlignmentDirectional.centerStart,
            onPressed: detail.fromAddress.trim().isEmpty
                ? null
                : () => onShowAddresses(chinese ? '发件人' : 'From', [
                    EmailRecipient(
                      name: detail.fromName,
                      address: detail.fromAddress,
                    ),
                  ]),
            child: Text(
              detail.fromName.trim().isEmpty
                  ? detail.fromAddress
                  : '${detail.fromName} <${detail.fromAddress}>',
              textAlign: centered ? TextAlign.center : TextAlign.start,
              style: textTheme.textStyle.copyWith(
                color: ink,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          key: const ValueKey('message-date'),
          _date(context),
          textAlign: centered ? TextAlign.center : TextAlign.start,
        ),
        for (final (label, recipients) in visibleGroups)
          if (recipients.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Semantics(
                container: true,
                hint: chinese ? '显示地址操作' : 'Show address actions',
                child: CupertinoButton(
                  padding: EdgeInsets.zero,
                  alignment: centered
                      ? Alignment.center
                      : AlignmentDirectional.centerStart,
                  onPressed: () => onShowAddresses(label, recipients),
                  child: Text(
                    '$label: ${recipients.map((recipient) => recipient.name?.trim().isNotEmpty == true ? '${recipient.name!.trim()} <${recipient.address.trim()}>' : recipient.address.trim()).join(', ')}',
                    textAlign: centered ? TextAlign.center : TextAlign.start,
                    style: textTheme.textStyle.copyWith(
                      color: ink.withValues(alpha: 0.75),
                    ),
                  ),
                ),
              ),
            ),
        if (recipientCount > 3)
          Semantics(
            expanded: recipientsExpanded,
            child: CupertinoButton(
              key: const ValueKey('message-toggle-recipients'),
              padding: EdgeInsets.zero,
              alignment: centered
                  ? Alignment.center
                  : AlignmentDirectional.centerStart,
              onPressed: onToggleRecipients,
              child: Text(
                recipientsExpanded
                    ? (chinese ? '收起收件人' : 'Show fewer recipients')
                    : (chinese
                          ? '展开其余 ${recipientCount - 3} 位收件人'
                          : 'Show ${recipientCount - 3} more recipients'),
                textAlign: centered ? TextAlign.center : TextAlign.start,
                style: textTheme.textStyle.copyWith(
                  color: ink,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        if (addressActionStatus case final status?)
          Semantics(liveRegion: true, child: Text(status)),
      ],
    );
    return ColoredBox(
      color: page,
      child: Padding(
        padding: card
            ? EdgeInsets.zero
            : inset
            ? const EdgeInsets.all(16)
            : EdgeInsets.zero,
        child: Align(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: section == MessageHeaderSection.complete
                  ? (theme.width?.toDouble() ?? double.infinity)
                  : double.infinity,
            ),
            child: Container(
              key: ValueKey('message-header-${theme.name}'),
              width: double.infinity,
              padding: EdgeInsets.symmetric(horizontal:PebbleTouch.enabled ? 16 : 24,vertical:18),
              decoration: BoxDecoration(
                color: surface,
                border: card || inset
                    ? null
                    : Border(
                        bottom: BorderSide(
                          color: ink.withValues(alpha: 0.15),
                          width: 0.5,
                        ),
                      ),
              ),
              child: DefaultTextStyle(
                style: textTheme.textStyle.copyWith(
                  color: ink.withValues(alpha: 0.75),
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final stacked =
                        centered ||
                        constraints.maxWidth < 280 ||
                        MediaQuery.textScalerOf(context).scale(17) > 25.5;
                    return Column(
                      crossAxisAlignment: centered
                          ? CrossAxisAlignment.center
                          : CrossAxisAlignment.stretch,
                      children: [
                        if (centered &&
                            section != MessageHeaderSection.subject) ...[
                          avatar,
                          const SizedBox(height: 16),
                        ],
                        if (section != MessageHeaderSection.identity) subject,
                        if (section == MessageHeaderSection.complete)
                          const SizedBox(height: 16),
                        if (section != MessageHeaderSection.subject)
                          if (stacked) ...[
                            if (!centered) ...[
                              Align(
                                alignment: AlignmentDirectional.centerStart,
                                child: avatar,
                              ),
                              const SizedBox(height: 12),
                            ],
                            identity,
                          ] else
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                avatar,
                                const SizedBox(width: 12),
                                Expanded(child: identity),
                              ],
                            ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
