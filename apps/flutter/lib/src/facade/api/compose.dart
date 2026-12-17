// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import '../../core/compose_quote.dart';
import '../platform_types.dart';

export '../../core/compose_quote.dart' show ComposeQuote;

class ComposeDraft {
  final String? draftId;
  final List<String> to;
  final List<String> cc;
  final List<String> bcc;
  final String subject;
  final String bodyText;
  final String? bodyHtml;
  final ComposeQuote? quote;
  final String? inReplyTo;
  final List<ComposeFile> attachments;

  const ComposeDraft({
    this.draftId,
    required this.to,
    required this.cc,
    required this.bcc,
    required this.subject,
    required this.bodyText,
    this.bodyHtml,
    this.quote,
    this.inReplyTo,
    required this.attachments,
  });

  @override
  int get hashCode =>
      draftId.hashCode ^
      to.hashCode ^
      cc.hashCode ^
      bcc.hashCode ^
      subject.hashCode ^
      bodyText.hashCode ^
      bodyHtml.hashCode ^
      quote.hashCode ^
      inReplyTo.hashCode ^
      attachments.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ComposeDraft &&
          runtimeType == other.runtimeType &&
          draftId == other.draftId &&
          to == other.to &&
          cc == other.cc &&
          bcc == other.bcc &&
          subject == other.subject &&
          bodyText == other.bodyText &&
          bodyHtml == other.bodyHtml &&
          quote == other.quote &&
          inReplyTo == other.inReplyTo &&
          attachments == other.attachments;
}

class ComposeFile {
  final String id;
  final String filename;
  final int size;

  const ComposeFile({
    required this.id,
    required this.filename,
    required this.size,
  });

  @override
  int get hashCode => id.hashCode ^ filename.hashCode ^ size.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ComposeFile &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          filename == other.filename &&
          size == other.size;
}

class ComposeRequest {
  final String? draftId;
  final List<String> to;
  final List<String> cc;
  final List<String> bcc;
  final String subject;
  final String bodyText;
  final String? bodyHtml;
  final ComposeQuote? quote;
  final String? inReplyTo;
  final List<String> attachmentIds;

  const ComposeRequest({
    this.draftId,
    required this.to,
    required this.cc,
    required this.bcc,
    required this.subject,
    required this.bodyText,
    this.bodyHtml,
    this.quote,
    this.inReplyTo,
    required this.attachmentIds,
  });

  @override
  int get hashCode =>
      draftId.hashCode ^
      to.hashCode ^
      cc.hashCode ^
      bcc.hashCode ^
      subject.hashCode ^
      bodyText.hashCode ^
      bodyHtml.hashCode ^
      quote.hashCode ^
      inReplyTo.hashCode ^
      attachmentIds.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ComposeRequest &&
          runtimeType == other.runtimeType &&
          draftId == other.draftId &&
          to == other.to &&
          cc == other.cc &&
          bcc == other.bcc &&
          subject == other.subject &&
          bodyText == other.bodyText &&
          bodyHtml == other.bodyHtml &&
          quote == other.quote &&
          inReplyTo == other.inReplyTo &&
          attachmentIds == other.attachmentIds;
}

enum DeliveryStatus { sent, finalizePending, outcomeUnknown }

class RemoteComposePage {
  final List<RemoteComposeSummary> drafts;
  final String? nextPage;

  const RemoteComposePage({required this.drafts, this.nextPage});

  @override
  int get hashCode => drafts.hashCode ^ nextPage.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RemoteComposePage &&
          runtimeType == other.runtimeType &&
          drafts == other.drafts &&
          nextPage == other.nextPage;
}

class RemoteComposeSummary {
  final String id;
  final String subject;
  final List<String> to;

  const RemoteComposeSummary({
    required this.id,
    required this.subject,
    required this.to,
  });

  @override
  int get hashCode => id.hashCode ^ subject.hashCode ^ to.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RemoteComposeSummary &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          subject == other.subject &&
          to == other.to;
}

enum ReplyIntent { reply, replyAll, forward }

class SavedEmailSignature {
  final String bodyText;
  final String? bodyHtml;

  const SavedEmailSignature({required this.bodyText, this.bodyHtml});

  @override
  int get hashCode => bodyText.hashCode ^ bodyHtml.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SavedEmailSignature &&
          runtimeType == other.runtimeType &&
          bodyText == other.bodyText &&
          bodyHtml == other.bodyHtml;
}

class SavedEmailTemplate {
  final String id;
  final String name;
  final String subject;
  final String bodyText;
  final String? bodyHtml;
  final PlatformInt64 createdAt;

  const SavedEmailTemplate({
    required this.id,
    required this.name,
    required this.subject,
    required this.bodyText,
    this.bodyHtml,
    required this.createdAt,
  });

  @override
  int get hashCode =>
      id.hashCode ^
      name.hashCode ^
      subject.hashCode ^
      bodyText.hashCode ^
      bodyHtml.hashCode ^
      createdAt.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SavedEmailTemplate &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          name == other.name &&
          subject == other.subject &&
          bodyText == other.bodyText &&
          bodyHtml == other.bodyHtml &&
          createdAt == other.createdAt;
}
