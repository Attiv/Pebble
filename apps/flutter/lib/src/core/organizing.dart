/// Message organizing surface (labels, snooze, sender trust);
/// port of crates/pebble-mail/src/session/organizing.rs. The
/// export_document entry is not repeated here: attachments.dart's
/// exportDocument already carries it.
library;

import 'flags.dart';
import 'raw_message.dart';
import 'store_write.dart';

class MessageOrganization {
  const MessageOrganization({
    required this.labels,
    required this.availableLabels,
    required this.snoozedUntil,
    required this.senderTrust,
  });

  final List<LabelRecord> labels;
  final List<LabelRecord> availableLabels;
  final int? snoozedUntil;

  /// 'images' | 'all' | null.
  final String? senderTrust;
}

class OrganizingService {
  OrganizingService(this.store);

  final PebbleStoreWriter store;

  MessageOrganization messageOrganization(MessageWriteScope scope) {
    final (message, _, _) = resolveMessageWriteScope(store, scope);
    return MessageOrganization(
      labels: store.getMessageLabels(message.id),
      availableLabels: store.listLabels(),
      snoozedUntil: store.getSnoozedMessage(message.id)?.unsnoozedAt,
      senderTrust: store.trustedSenderType(message.fromAddress),
    );
  }

  void changeMessageLabel(MessageWriteScope scope, String name, bool add) {
    resolveMessageWriteScope(store, scope);
    final trimmed = name.trim();
    if (trimmed.isEmpty ||
        trimmed.runes.length > 128 ||
        trimmed.runes.any((r) => r < 0x20 || r == 0x7f)) {
      throw MailValidationError('Enter a label of at most 128 characters');
    }
    if (add) {
      store.addLabel(scope.messageId, trimmed);
    } else {
      store.removeLabel(scope.messageId, trimmed);
    }
  }

  /// set_message_snooze: [until] is the wake time in epoch seconds,
  /// or null to clear the snooze. The return_to recorded is the
  /// resolved scope folder's id, as in Rust.
  void setMessageSnooze(MessageWriteScope scope, int? until) {
    final (_, folder, _) = resolveMessageWriteScope(store, scope);
    if (until == null) {
      store.unsnoozeMessage(scope.messageId);
      return;
    }
    final now = PebbleStoreWriter.nowSeconds();
    if (until <= now || until > 253402300799) {
      throw MailValidationError('Choose a future reminder time');
    }
    store.snoozeMessage(SnoozedMessageRecord(
      messageId: scope.messageId,
      snoozedAt: now,
      unsnoozedAt: until,
      returnTo: folder.id,
    ));
  }

  /// wake_due_snoozes: clear every due snooze (at most 500 per
  /// pass) and count those whose message is still live.
  int wakeDueSnoozes() {
    final due = store.getDueSnoozed(PebbleStoreWriter.nowSeconds());
    var count = 0;
    for (final snooze in due.take(500)) {
      store.unsnoozeMessage(snooze.messageId);
      final message = store.getMessage(snooze.messageId);
      if (message != null && !message.isDeleted) count++;
    }
    return count;
  }

  /// trust_message_sender: [trustType] is 'images' | 'all', or null
  /// to remove the trust for the sender's address.
  void trustMessageSender(MessageWriteScope scope, String? trustType) {
    final (message, _, _) = resolveMessageWriteScope(store, scope);
    if (message.fromAddress.trim().isEmpty) {
      throw MailValidationError('The sender address is unavailable');
    }
    if (trustType == null) {
      store.removeTrustedSender(message.fromAddress);
    } else {
      store.trustSender(TrustedSenderRecord(
        accountId: message.accountId,
        email: message.fromAddress,
        trustType: trustType,
        createdAt: PebbleStoreWriter.nowSeconds(),
      ));
    }
  }

  List<TrustedSenderRecord> trustedSenders() => store.listTrustedSenders();

  void removeSenderTrust(String email) {
    if (email.length > 1024 || email.runes.any((r) => r < 0x20 || r == 0x7f)) {
      throw MailValidationError('Invalid sender address');
    }
    store.removeTrustedSender(email);
  }
}
