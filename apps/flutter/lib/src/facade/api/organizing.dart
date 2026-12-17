// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import 'dart:async';
import '../ios_profile_read.dart';

import '../platform_types.dart';
import '../../core/profile_queries.dart';
import '../../core/store_write.dart' show LabelRecord;
import '../mapping.dart';
import 'batch.dart';

Future<List<MessageLabels>> getMessageLabelsBatchFromProfile({
  required String profileDir,
  required List<MailSelection> selection,
}) => runProfileRead(profileDir, () async {
  if (selection.length > 100) {
    throw 'At most 100 messages can be read at once';
  }
  final queries = ProfileQueries.openReadOnly(profileDir);
  try {
    final Map<String, List<LabelRecord>> labels;
    try {
      labels = queries.visibleMessageLabelsBatch([
        for (final item in selection)
          (
            accountId: item.accountId,
            folderId: item.folderId,
            messageId: item.messageId,
          ),
      ]);
    } catch (_) {
      throw 'Message labels could not be read. Refresh and retry.';
    }
    return [
      for (final item in selection)
        if (labels[item.messageId] != null)
          MessageLabels(
            accountId: item.accountId,
            folderId: item.folderId,
            messageId: item.messageId,
            labels: [
              for (final label in labels[item.messageId]!) label.toFacade(),
            ],
          ),
    ];
  } finally {
    queries.close();
  }
});

class MailLabel {
  final String id;
  final String name;
  final String color;
  final bool isSystem;

  const MailLabel({
    required this.id,
    required this.name,
    required this.color,
    required this.isSystem,
  });

  @override
  int get hashCode =>
      id.hashCode ^ name.hashCode ^ color.hashCode ^ isSystem.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MailLabel &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          name == other.name &&
          color == other.color &&
          isSystem == other.isSystem;
}

class MessageLabels {
  final String accountId;
  final String? folderId;
  final String messageId;
  final List<MailLabel> labels;

  const MessageLabels({
    required this.accountId,
    this.folderId,
    required this.messageId,
    required this.labels,
  });

  @override
  int get hashCode =>
      accountId.hashCode ^
      folderId.hashCode ^
      messageId.hashCode ^
      labels.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MessageLabels &&
          runtimeType == other.runtimeType &&
          accountId == other.accountId &&
          folderId == other.folderId &&
          messageId == other.messageId &&
          labels == other.labels;
}

class MessageOrganization {
  final List<MailLabel> labels;
  final List<MailLabel> availableLabels;
  final PlatformInt64? snoozedUntil;
  final SenderTrustLevel? senderTrust;

  const MessageOrganization({
    required this.labels,
    required this.availableLabels,
    this.snoozedUntil,
    this.senderTrust,
  });

  @override
  int get hashCode =>
      labels.hashCode ^
      availableLabels.hashCode ^
      snoozedUntil.hashCode ^
      senderTrust.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MessageOrganization &&
          runtimeType == other.runtimeType &&
          labels == other.labels &&
          availableLabels == other.availableLabels &&
          snoozedUntil == other.snoozedUntil &&
          senderTrust == other.senderTrust;
}

class SenderTrustEntry {
  final String email;
  final SenderTrustLevel level;

  const SenderTrustEntry({required this.email, required this.level});

  @override
  int get hashCode => email.hashCode ^ level.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SenderTrustEntry &&
          runtimeType == other.runtimeType &&
          email == other.email &&
          level == other.level;
}

enum SenderTrustLevel { images, all }
