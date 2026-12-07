import 'package:pebble/rust_api.dart';

const readerAccount = AccountSummary(
  id: 'work',
  email: 'work@example.invalid',
  displayName: 'Work',
  provider: 'imap',
);

const readerPreview = MessagePreview(
  id: 'message',
  accountId: 'work',
  subject: 'Project update',
  snippet: 'Read the update',
  fromAddress: 'team@example.invalid',
  fromName: 'Project team',
  dateSeconds: 1795680000,
  isRead: false,
  isStarred: false,
  hasAttachments: true,
);

const readerContact = SavedContact(
  id: 'team',
  displayName: '<b>Project team</b>',
  notes: 'Literal <script>notes</script>',
  isFavorite: true,
  emails: [
    SavedContactEmail(
      address: 'team@example.invalid',
      label: 'work',
      isPrimary: true,
    ),
    SavedContactEmail(
      address: 'other@example.invalid',
      label: 'personal',
      isPrimary: false,
    ),
  ],
);

MessageDetail readerDetail({
  String id = 'message',
  String accountId = 'work',
  String? folderId,
  String subject = 'Project update',
  String fromName = 'Project team',
  String fromAddress = 'team@example.invalid',
  List<EmailRecipient> toList = const [
    EmailRecipient(name: 'Reader', address: 'work@example.invalid'),
  ],
  List<EmailRecipient> ccList = const [
    EmailRecipient(address: 'copy@example.invalid'),
  ],
  List<EmailRecipient> bccList = const [],
  String bodyHtml = '<p>A safely rendered local message.</p>',
  int dateSeconds = 1795680000,
  bool isArchived = false,
  bool isTrashed = false,
  bool isRead = false,
  List<MessageAttachment>? attachments,
  List<BlockedTracker> trackersBlocked = const [
    BlockedTracker(domain: 'tracker.example.invalid', trackerType: 'pixel'),
  ],
  int imagesBlocked = 2,
}) => MessageDetail(
  id: id,
  accountId: accountId,
  folderId: folderId,
  isArchived: isArchived,
  isTrashed: isTrashed,
  subject: subject,
  fromAddress: fromAddress,
  fromName: fromName,
  toList: toList,
  ccList: ccList,
  bccList: bccList,
  bodyHtml: bodyHtml,
  dateSeconds: dateSeconds,
  isRead: isRead,
  isStarred: false,
  hasAttachments: true,
  attachments:
      attachments ??
      const [
        MessageAttachment(
          id: 'attachment',
          filename: 'Project plan.pdf',
          mimeType: 'application/pdf',
          size: 1024,
          isInline: false,
        ),
      ],
  trackersBlocked: trackersBlocked,
  imagesBlocked: imagesBlocked,
);
