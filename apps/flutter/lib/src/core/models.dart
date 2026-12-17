/// Read-side model types for the Dart core. Field shapes mirror the FRB DTOs
/// in lib/src/rust/api.dart (see API_INVENTORY.md); when a phase wires the
/// UI to the Dart core, the UI-facing types are the generated DTO classes
/// and these stay internal to the core.
class AccountSummary {
  const AccountSummary({
    required this.id,
    required this.email,
    required this.displayName,
    required this.provider,
    this.accountLabel,
    this.color,
    this.needsReconnectAfterRestore = false,
    this.needsFirstSyncAfterRestore = false,
  });

  final String id;
  final String email;
  final String displayName;
  final String provider;
  final String? accountLabel;
  final String? color;
  final bool needsReconnectAfterRestore;
  final bool needsFirstSyncAfterRestore;
}

class FolderSummary {
  const FolderSummary({
    required this.id,
    required this.accountId,
    required this.name,
    this.role,
    this.folderType = 'folder',
  });

  final String id;
  final String accountId;
  final String name;
  final String? role;
  final String folderType;
}

class MessagePreview {
  const MessagePreview({
    required this.id,
    required this.accountId,
    this.readerFolderId,
    required this.subject,
    required this.snippet,
    required this.fromAddress,
    required this.fromName,
    required this.dateSeconds,
    this.snoozedUntilSeconds,
    required this.isRead,
    required this.isStarred,
    required this.hasAttachments,
  });

  final String id;
  final String accountId;
  final String? readerFolderId;
  final String subject;
  final String snippet;
  final String fromAddress;
  final String fromName;
  final int dateSeconds;
  final int? snoozedUntilSeconds;
  final bool isRead;
  final bool isStarred;
  final bool hasAttachments;
}

class MessagePage {
  const MessagePage({required this.messages, required this.hasMore});

  final List<MessagePreview> messages;
  final bool hasMore;
}

class MailboxUnreadCounts {
  const MailboxUnreadCounts({
    this.accountId,
    required this.accounts,
    required this.folders,
  });

  final String? accountId;
  final Map<String, int> accounts;
  final Map<String, int> folders;
}

class MessageAttachment {
  const MessageAttachment({
    required this.id,
    required this.filename,
    required this.mimeType,
    required this.size,
    this.localPath,
    this.contentId,
    required this.isInline,
  });

  final String id;
  final String filename;
  final String mimeType;
  final int size;
  final String? localPath;
  final String? contentId;
  final bool isInline;
}

/// One address in a recipient list. JSON shape matches the Rust
/// EmailAddress serde form stored in messages.to_list/cc_list/bcc_list:
/// {"name": <string|null>, "address": <string>}.
class EmailAddress {
  const EmailAddress({this.name, required this.address});

  final String? name;
  final String address;

  Map<String, dynamic> toJson() => {'name': name, 'address': address};

  factory EmailAddress.fromJson(Map<String, dynamic> json) => EmailAddress(
    name: json['name'] as String?,
    address: json['address'] as String? ?? '',
  );
}

/// The full stored message, mirroring pebble-core's Message (all 26
/// messages-table columns). Sync engines build these; the store write
/// layer persists them verbatim.
class MailMessage {
  const MailMessage({
    required this.id,
    required this.accountId,
    required this.remoteId,
    this.messageIdHeader,
    this.inReplyTo,
    this.referencesHeader,
    this.threadId,
    required this.subject,
    required this.snippet,
    required this.fromAddress,
    required this.fromName,
    this.toList = const [],
    this.ccList = const [],
    this.bccList = const [],
    required this.bodyText,
    required this.bodyHtmlRaw,
    required this.hasAttachments,
    required this.isRead,
    required this.isStarred,
    required this.isDraft,
    required this.date,
    this.remoteVersion,
    required this.isDeleted,
    this.deletedAt,
    required this.createdAt,
    required this.updatedAt,
  });

  MailMessage copyWith({
    String? id,
    String? threadId,
    int? createdAt,
    bool? isRead,
    bool? isStarred,
  }) => MailMessage(
    id: id ?? this.id,
    accountId: accountId,
    remoteId: remoteId,
    messageIdHeader: messageIdHeader,
    inReplyTo: inReplyTo,
    referencesHeader: referencesHeader,
    threadId: threadId ?? this.threadId,
    subject: subject,
    snippet: snippet,
    fromAddress: fromAddress,
    fromName: fromName,
    toList: toList,
    ccList: ccList,
    bccList: bccList,
    bodyText: bodyText,
    bodyHtmlRaw: bodyHtmlRaw,
    hasAttachments: hasAttachments,
    isRead: isRead ?? this.isRead,
    isStarred: isStarred ?? this.isStarred,
    isDraft: isDraft,
    date: date,
    remoteVersion: remoteVersion,
    isDeleted: isDeleted,
    deletedAt: deletedAt,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt,
  );

  final String id;
  final String accountId;
  final String remoteId;
  final String? messageIdHeader;
  final String? inReplyTo;
  final String? referencesHeader;
  final String? threadId;
  final String subject;
  final String snippet;
  final String fromAddress;
  final String fromName;
  final List<EmailAddress> toList;
  final List<EmailAddress> ccList;
  final List<EmailAddress> bccList;
  final String bodyText;
  final String bodyHtmlRaw;
  final bool hasAttachments;
  final bool isRead;
  final bool isStarred;
  final bool isDraft;
  final int date;
  final String? remoteVersion;
  final bool isDeleted;
  final int? deletedAt;
  final int createdAt;
  final int updatedAt;
}

/// The stored attachment row (pebble-core Attachment).
class MailAttachmentRecord {
  const MailAttachmentRecord({
    required this.id,
    required this.messageId,
    required this.filename,
    required this.mimeType,
    required this.size,
    this.localPath,
    this.contentId,
    required this.isInline,
  });

  final String id;
  final String messageId;
  final String filename;
  final String mimeType;
  final int size;
  final String? localPath;
  final String? contentId;
  final bool isInline;
}

/// pebble-core OutgoingMessage (compose/send payload).
class OutgoingMessage {
  OutgoingMessage({
    required this.from,
    required this.to,
    this.cc = const [],
    this.bcc = const [],
    required this.subject,
    required this.bodyText,
    this.bodyHtml,
    this.inReplyTo,
    this.attachmentPaths = const [],
  });

  EmailAddress from;
  final List<EmailAddress> to;
  final List<EmailAddress> cc;
  final List<EmailAddress> bcc;
  final String subject;
  final String bodyText;
  final String? bodyHtml;
  final String? inReplyTo;
  final List<String> attachmentPaths;
}

/// DraftMessage (pebble-core types.rs): the editor's draft payload.
/// [id] carries the remote draft id when one is known.
class DraftMessage {
  DraftMessage({
    this.localBodyHtml,
    this.from,
    this.id,
    this.to = const [],
    this.cc = const [],
    this.bcc = const [],
    this.subject = '',
    this.bodyText = '',
    this.bodyHtml,
    this.inReplyTo,
    this.attachmentPaths = const [],
  });

  EmailAddress? from;
  String? id;
  List<EmailAddress> to;
  List<EmailAddress> cc;
  List<EmailAddress> bcc;
  String subject;
  String bodyText;
  String? bodyHtml;
  // Editor partition metadata, persisted only in the local draft row.
  final String? localBodyHtml;
  String? inReplyTo;
  List<String> attachmentPaths;

  DraftMessage clone() => DraftMessage(
    from: from,
    id: id,
    to: List.of(to),
    cc: List.of(cc),
    bcc: List.of(bcc),
    subject: subject,
    bodyText: bodyText,
    bodyHtml: bodyHtml,
    localBodyHtml: localBodyHtml,
    inReplyTo: inReplyTo,
    attachmentPaths: List.of(attachmentPaths),
  );
}

/// The account fields the write paths need (accounts row subset).
class AccountRecord {
  const AccountRecord({
    required this.id,
    required this.email,
    required this.displayName,
    required this.provider,
    this.providerDisplayName,
  });

  final String id;
  final String email;
  final String displayName;
  final String provider;
  final String? providerDisplayName;

  /// sender_identity (pebble-core types.rs): Outlook uses the
  /// provider-reported display name; other providers use the local
  /// display name. Blank names become null.
  EmailAddress senderIdentity() {
    final raw = provider == 'outlook' ? providerDisplayName : displayName;
    final trimmed = raw?.trim();
    return EmailAddress(
      name: (trimmed == null || trimmed.isEmpty) ? null : trimmed,
      address: email,
    );
  }
}

/// The full stored folder row (pebble-core Folder).
class FolderRecord {
  const FolderRecord({
    required this.id,
    required this.accountId,
    required this.remoteId,
    required this.name,
    this.folderType = 'folder',
    this.role,
    this.parentId,
    this.color,
    this.isSystem = false,
    this.sortOrder = 0,
  });

  final String id;
  final String accountId;
  final String remoteId;
  final String name;
  final String folderType;
  final String? role;
  final String? parentId;
  final String? color;
  final bool isSystem;
  final int sortOrder;
}

class MessageDetail {
  const MessageDetail({
    required this.id,
    required this.accountId,
    required this.subject,
    required this.fromAddress,
    required this.fromName,
    required this.toList,
    required this.ccList,
    required this.bodyText,
    required this.bodyHtmlRaw,
    required this.dateSeconds,
    required this.isRead,
    required this.isStarred,
    required this.isDraft,
    required this.attachments,
  });

  final String id;
  final String accountId;
  final String subject;
  final String fromAddress;
  final String fromName;
  final List<String> toList;
  final List<String> ccList;
  final String bodyText;
  final String bodyHtmlRaw;
  final int dateSeconds;
  final bool isRead;
  final bool isStarred;
  final bool isDraft;
  final List<MessageAttachment> attachments;
}
