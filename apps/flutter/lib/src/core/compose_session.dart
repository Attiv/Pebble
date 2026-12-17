/// The compose session face; port of
/// crates/pebble-mail/src/session/compose.rs and
/// session/compose/remote_drafts.rs. Deviations: the Rust
/// ComposeUploadLease uses an OS file lock — dart:io has no
/// portable flock, so the lease here is an in-process marker
/// (cross-process exclusion is host wiring, P5); lettre's
/// address parser is approximated by a strict single-@ check
/// for the sending path.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'attachments.dart';
import 'compose.dart';
import 'compose_quote.dart';
import 'connector.dart';
import 'credentials.dart';
import 'drafts.dart';
import 'flags.dart';
import 'gmail_provider.dart';
import 'imap_provider.dart';
import 'imap_remote_drafts.dart';
import 'mime_parser.dart' show decodeMailSubject;
import 'models.dart';
import 'oauth.dart';
import 'outlook_provider.dart';
import 'raw_message.dart';
import 'remote_drafts.dart';
import 'smtp.dart';
import 'snippet.dart';
import 'store_write.dart';
import 'sync_common.dart';
import 'thread.dart';

const maxComposeAttachmentBytes = 25 * 1024 * 1024;
const maxComposeTotalBytes = 100 * 1024 * 1024;
const maxComposeUploads = 50;

MailValidationError composeInvalid() =>
    MailValidationError('The compose request is unavailable or invalid');

/// attachments_root (manual_sync.rs): the profile's attachments
/// directory must be a real directory, never a symlink.
String attachmentsRoot(String profileDir) {
  final root = Directory('$profileDir/attachments');
  final type = FileSystemEntity.typeSync(root.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    try {
      root.createSync();
    } catch (e) {
      throw StateError('Could not create attachments root: $e');
    }
  } else if (type != FileSystemEntityType.directory) {
    throw StateError('Unsafe attachments root');
  }
  return root.path;
}

class ComposeAttachment {
  const ComposeAttachment({
    required this.id,
    required this.filename,
    required this.size,
  });

  final String id;
  final String filename;
  final int size;
}

class ComposeContent {
  const ComposeContent({
    required this.draftId,
    required this.to,
    required this.cc,
    required this.bcc,
    required this.subject,
    required this.bodyText,
    required this.bodyHtml,
    this.quote,
    required this.inReplyTo,
    required this.attachments,
  });

  final String? draftId;
  final List<String> to;
  final List<String> cc;
  final List<String> bcc;
  final String subject;
  final String bodyText;
  final String? bodyHtml;
  final ComposeQuote? quote;
  final String? inReplyTo;
  final List<ComposeAttachment> attachments;
}

class ComposeInput {
  const ComposeInput({
    this.draftId,
    this.to = const [],
    this.cc = const [],
    this.bcc = const [],
    this.subject = '',
    this.bodyText = '',
    this.bodyHtml,
    this.quote,
    this.inReplyTo,
    this.attachmentIds = const [],
  });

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

  ComposeInput copyWith({String? draftId, bool clearDraftId = false}) =>
      ComposeInput(
        draftId: clearDraftId ? null : (draftId ?? this.draftId),
        to: to,
        cc: cc,
        bcc: bcc,
        subject: subject,
        bodyText: bodyText,
        bodyHtml: bodyHtml,
        quote: quote,
        inReplyTo: inReplyTo,
        attachmentIds: attachmentIds,
      );
}

enum ComposeIntent { reply, replyAll, forward }

bool _isControlRune(int r) => r < 0x20 || r == 0x7f;

List<EmailAddress> _addresses(List<String> values, bool sending) {
  final result = <EmailAddress>[];
  for (final raw in values) {
    final address = raw.trim();
    if (address.isEmpty) continue;
    if (address.runes.any(_isControlRune)) throw composeInvalid();
    if (sending &&
        !RegExp(r'^[^@\s<>]+@[^@\s<>]+$').hasMatch(address)) {
      throw composeInvalid();
    }
    result.add(EmailAddress(name: null, address: address));
  }
  return result;
}

class _GmailSendTransport implements PreparedSendTransport {
  _GmailSendTransport(this.provider);
  final GmailProvider provider;
  @override
  Future<void> send(OutgoingMessage outgoing) => provider.sendMessage(outgoing);
}

class _OutlookSendTransport implements PreparedSendTransport {
  _OutlookSendTransport(this.provider);
  final OutlookProvider provider;
  @override
  Future<void> send(OutgoingMessage outgoing) => provider.sendMessage(outgoing);
}

class ComposeSessionService {
  ComposeSessionService({
    required this.store,
    required this.connector,
    required this.profileDir,
  }) : attachmentsDir = attachmentsRoot(profileDir) {
    drafts = DraftService(
      store: store,
      attachmentsDir: attachmentsDir,
      prepareOAuthTransport: _prepareOAuthDraftTransport,
    );
  }

  final PebbleStoreWriter store;
  final PebbleMailConnector connector;
  final String profileDir;
  final String attachmentsDir;
  late final DraftService drafts;

  /// Session-owned staged uploads: id → (accountId, path).
  final Map<String, (String, String)> _uploads = {};

  FullAccountRecord _composeAccount(String accountId) {
    final account = store.getFullAccount(accountId);
    if (account == null) throw composeInvalid();
    return account;
  }

  AccountSummary _summary(FullAccountRecord account) => AccountSummary(
        id: account.id,
        email: account.email,
        displayName: account.displayName,
        provider: account.provider,
        accountLabel: account.accountLabel,
        color: account.color,
      );

  AccountRecord _record(FullAccountRecord account) => AccountRecord(
        id: account.id,
        email: account.email,
        displayName: account.displayName,
        provider: account.provider,
        providerDisplayName: account.providerDisplayName,
      );

  // -------------------------------------------------------------------------
  // Transport preparation (compose.rs prepare_send_transport)

  Future<(GmailProvider, EmailAddress)> _gmailChannel(
    FullAccountRecord account,
  ) async {
    var from = account.senderIdentity();
    senderMailboxParts(from);
    final auth = await connector.oauth
        .ensureAuth(account.id, () => connector.configFor('gmail'));
    final identity = await fetchMailboxIdentity('gmail', auth);
    store.applyVerifiedOAuthIdentity(
      account.id,
      account.email,
      OAuthIdentityRecord(
        subject: identity.subject,
        email: identity.email,
        displayName: identity.displayName,
      ),
      false,
    );
    from = EmailAddress(name: from.name, address: identity.email);
    return (GmailProvider(auth.tokens.accessToken), from);
  }

  Future<(OutlookProvider, EmailAddress)> _outlookChannel(
    FullAccountRecord account,
  ) async {
    final from = account.senderIdentity();
    senderMailboxParts(from);
    final auth = await connector.oauth
        .ensureAuth(account.id, () => connector.configFor('outlook'));
    final identity = await fetchMailboxIdentity('outlook', auth);
    store.applyVerifiedOAuthIdentity(
      account.id,
      account.email,
      OAuthIdentityRecord(
        subject: identity.subject,
        email: identity.email,
        displayName: identity.displayName,
      ),
      false,
    );
    final verified = EmailAddress(
      name: identity.displayName,
      address: identity.email,
    );
    return (OutlookProvider(auth.tokens.accessToken, account.id), verified);
  }

  Future<(PreparedSendTransport, EmailAddress)> _prepareSendTransport(
    FullAccountRecord account,
  ) async {
    switch (account.provider) {
      case 'gmail':
        final (provider, from) = await _gmailChannel(account);
        return (_GmailSendTransport(provider), from);
      case 'outlook':
        final (provider, from) = await _outlookChannel(account);
        return (_OutlookSendTransport(provider), from);
      default:
        final from = account.senderIdentity();
        senderMailboxParts(from);
        final config = await loadSmtpConfig(connector.creds, account.id);
        return (SmtpTransport(SmtpSender(config)), from);
    }
  }

  Future<(RemoteDraftOperations, EmailAddress)> _prepareOAuthDraftTransport(
    AccountRecord account,
  ) async {
    final full = _composeAccount(account.id);
    switch (account.provider) {
      case 'gmail':
        final (provider, from) = await _gmailChannel(full);
        return (GmailDraftOperations(provider), from);
      case 'outlook':
        final (provider, from) = await _outlookChannel(full);
        return (OutlookDraftOperations(provider), from);
      default:
        throw StateError('Remote drafts require OAuth');
    }
  }

  // -------------------------------------------------------------------------
  // Staged uploads

  Future<ComposeAttachment> stageComposeAttachment(
    String accountId,
    String filename,
    List<int> bytes,
  ) async {
    _composeAccount(accountId);
    return _stageComposeBytes(accountId, filename, bytes);
  }

  ComposeAttachment _stageComposeBytes(
    String accountId,
    String filename,
    List<int> bytes,
  ) {
    if (bytes.length > maxComposeAttachmentBytes) throw composeInvalid();
    var current = 0;
    for (final (_, path) in _uploads.values) {
      try {
        current += File(path).lengthSync();
      } catch (_) {}
    }
    if (_uploads.length >= maxComposeUploads ||
        current + bytes.length > maxComposeTotalBytes) {
      throw composeInvalid();
    }
    final path = stageComposeAttachmentBytes(attachmentsDir, filename, bytes);
    final id = newId();
    _uploads[id] = (accountId, path);
    return ComposeAttachment(
      id: id,
      filename: path.split('/').last,
      size: bytes.length,
    );
  }

  Future<void> cleanupComposeAttachment(String accountId, String id) async {
    _cleanupComposeUpload(accountId, id);
  }

  void _cleanupComposeUpload(String accountId, String id) {
    final entry = _uploads[id];
    if (entry == null || entry.$1 != accountId) throw composeInvalid();
    cleanupStagedComposeAttachmentPath(attachmentsDir, entry.$2);
    _uploads.remove(id);
  }

  /// Drop for the session: staged uploads are cleaned up.
  void dispose() {
    for (final (_, path) in _uploads.values) {
      try {
        cleanupStagedComposeAttachmentPath(attachmentsDir, path);
      } catch (_) {}
    }
    _uploads.clear();
  }

  /// prune_abandoned_compose_uploads: remove staging directories
  /// left behind by dead sessions. The caller must hold the
  /// compose lease (startup), as in Rust.
  void pruneAbandonedComposeUploads() {
    final staging = Directory('$attachmentsDir/compose_staging');
    for (final root in [Directory(attachmentsDir), staging]) {
      final type = FileSystemEntity.typeSync(root.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return;
      if (type != FileSystemEntityType.directory) throw composeInvalid();
    }
    final uuidPattern = RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    );
    for (final entry in staging.listSync()) {
      final name = entry.path.split('/').last;
      if (!uuidPattern.hasMatch(name)) continue;
      if (FileSystemEntity.typeSync(entry.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        continue;
      }
      final files = Directory(entry.path).listSync();
      if (files.length > 1) continue;
      if (files.isEmpty) {
        try {
          Directory(entry.path).deleteSync();
        } catch (e) {
          throw AttachmentIoError('Compose attachment unavailable: $e');
        }
        continue;
      }
      final file = files.first;
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        continue;
      }
      if (store.isAttachmentLocalPathReferenced(file.path)) continue;
      cleanupStagedComposeAttachmentPath(attachmentsDir, file.path);
    }
  }

  // -------------------------------------------------------------------------
  // Draft construction

  DraftMessage _composeDraft(String accountId, ComposeInput input, bool sending) {
    _composeAccount(accountId);
    final quote = input.quote;
    final bodyText = quote?.appendToText(input.bodyText) ?? input.bodyText;
    final bodyHtml =
        quote?.appendToHtml(input.bodyText, input.bodyHtml) ?? input.bodyHtml;
    if (input.subject.contains('\r') ||
        input.subject.contains('\n') ||
        utf8.encode(input.subject).length > 16384 ||
        utf8.encode(bodyText).length > 10 * 1024 * 1024 ||
        (bodyHtml != null && utf8.encode(bodyHtml).length > 10 * 1024 * 1024) ||
        (input.inReplyTo != null && input.inReplyTo!.runes.any(_isControlRune)) ||
        input.to.length + input.cc.length + input.bcc.length > 1000) {
      throw composeInvalid();
    }
    var localAttachments = const <MailAttachmentRecord>[];
    final draftId = input.draftId;
    if (draftId != null) {
      final existing = store.getMessage(draftId);
      if (existing == null ||
          existing.accountId != accountId ||
          !existing.isDraft ||
          existing.isDeleted) {
        throw composeInvalid();
      }
      final provenance = resolveDraftProvenance(store, accountId, draftId);
      if (provenance.localId != null) {
        localAttachments = store.listAttachmentsByMessage(provenance.localId!);
      }
    }
    final String canonicalRoot;
    try {
      canonicalRoot = Directory(attachmentsDir).resolveSymbolicLinksSync();
    } catch (e) {
      throw AttachmentIoError('Compose attachment unavailable: $e');
    }
    if (input.attachmentIds.length > maxComposeUploads) throw composeInvalid();
    final unique = <String>{};
    var total = 0;
    final paths = <String>[];
    for (final id in input.attachmentIds) {
      if (!unique.add(id)) throw composeInvalid();
      final String path;
      final upload = _uploads[id];
      if (upload != null) {
        if (upload.$1 != accountId) throw composeInvalid();
        path = upload.$2;
      } else {
        final match = localAttachments.where((a) => a.id == id);
        if (match.isEmpty || match.first.localPath == null) {
          throw composeInvalid();
        }
        path = match.first.localPath!;
      }
      final String canonical;
      try {
        canonical = File(path).resolveSymbolicLinksSync();
      } catch (e) {
        throw AttachmentIoError('Compose attachment unavailable: $e');
      }
      if (!canonical.startsWith('$canonicalRoot/') ||
          FileSystemEntity.typeSync(canonical) != FileSystemEntityType.file) {
        throw composeInvalid();
      }
      final size = File(canonical).lengthSync();
      total += size;
      if (size > maxComposeAttachmentBytes || total > maxComposeTotalBytes) {
        throw composeInvalid();
      }
      paths.add(canonical);
    }
    final to = _addresses(input.to, sending);
    final cc = _addresses(input.cc, sending);
    final bcc = _addresses(input.bcc, sending);
    if (sending && to.isEmpty && cc.isEmpty && bcc.isEmpty) {
      throw composeInvalid();
    }
    return DraftMessage(
      id: null,
      from: null,
      to: to,
      cc: cc,
      bcc: bcc,
      subject: input.subject,
      bodyText: bodyText,
      bodyHtml: bodyHtml,
      localBodyHtml: sending || quote == null
          ? null
          : quote.localDraftHtml(input.bodyText, input.bodyHtml),
      inReplyTo: input.inReplyTo,
      attachmentPaths: paths,
    );
  }

  ComposeContent loadComposeDraft(String accountId, String id) {
    final message = store.getMessage(id);
    if (message == null ||
        message.accountId != accountId ||
        !message.isDraft ||
        message.isDeleted) {
      throw composeInvalid();
    }
    return _contentFromMessage(
      message,
      store.listAttachmentsByMessage(message.id),
    );
  }

  ComposeContent _contentFromMessage(
    MailMessage message,
    List<MailAttachmentRecord> attachments,
  ) {
    final parts = ComposeQuote.fromLocalDraft(message.bodyText, message.bodyHtmlRaw);
    return ComposeContent(
      draftId: message.id,
      to: [for (final a in message.toList) a.address],
      cc: [for (final a in message.ccList) a.address],
      bcc: [for (final a in message.bccList) a.address],
      subject: message.inReplyTo == null
          ? message.subject
          : decodeMailSubject(message.subject),
      bodyText: parts?.text ?? (message.bodyText.isEmpty
          ? stripHtmlForSnippet(message.bodyHtmlRaw)
          : message.bodyText),
      bodyHtml: parts != null
          ? parts.html
          : message.bodyHtmlRaw.isEmpty ? null : message.bodyHtmlRaw,
      quote: parts?.quote,
      inReplyTo: message.inReplyTo,
      attachments: [
        for (final a in attachments)
          ComposeAttachment(id: a.id, filename: a.filename, size: a.size),
      ],
    );
  }

  // -------------------------------------------------------------------------
  // Save / delete / send

  Future<ComposeContent> saveComposeDraft(String accountId, ComposeInput input) async {
    final account = _composeAccount(accountId);
    var effective = input;
    if (input.draftId != null &&
        await _remoteDraftChanged(accountId, input.draftId!)) {
      // Another client changed the server copy after it was
      // linked; keep both versions by saving this edit as a new
      // draft.
      effective = input.copyWith(clearDraftId: true);
    }
    final draft = _composeDraft(accountId, effective, false);
    final id = await drafts.saveDraftRetainingLocalCopy(
      accountId,
      draft,
      existingDraftId: effective.draftId,
    );
    if (account.provider == 'imap') {
      await _syncImapRemoteDraft(accountId, draft, id);
    }
    return loadComposeDraft(accountId, id);
  }

  Future<void> deleteComposeDraft(String accountId, String id) async {
    final account = _composeAccount(accountId);
    loadComposeDraft(accountId, id);
    if (account.provider == 'imap') {
      await _deleteImapRemoteDraft(accountId, id);
    }
    await drafts.deleteDraft(accountId, id);
  }

  Future<SendReport> sendComposedMessage(String accountId, ComposeInput input) async {
    final draft = _composeDraft(accountId, input, true);
    final account = _composeAccount(accountId);
    final (transport, from) = await _prepareSendTransport(account);
    final outgoing = OutgoingMessage(
      from: from,
      to: draft.to,
      cc: draft.cc,
      bcc: draft.bcc,
      subject: draft.subject,
      bodyText: draft.bodyText,
      bodyHtml: draft.bodyHtml,
      inReplyTo: draft.inReplyTo,
      attachmentPaths: draft.attachmentPaths,
    );
    final report = await sendOutgoingMessage(
      store,
      attachmentsDir,
      _summary(account),
      outgoing,
      transport,
    );
    // A durable outbox copy exists even for an unknown result;
    // never offer the same draft for automatic resend.
    final draftId = input.draftId;
    if (draftId != null) {
      if (account.provider == 'imap') {
        try {
          await _deleteImapRemoteDraft(accountId, draftId);
        } catch (_) {}
      }
      try {
        await drafts.deleteDraft(accountId, draftId);
      } catch (_) {
        try {
          deleteLocalDraft(store, draftId);
        } catch (_) {}
      }
    }
    return report;
  }

  Future<List<ComposeContent>> listComposeDrafts(String accountId) async {
    _composeAccount(accountId);
    return [
      for (final message in store.listLocalDrafts(accountId))
        if (!message.isDeleted) loadComposeDraft(accountId, message.id),
    ];
  }

  // -------------------------------------------------------------------------
  // Reply / forward preparation

  Future<ComposeContent> prepareComposeReply(
    MessageWriteScope scope,
    ComposeIntent intent,
  ) async {
    final (message, _, _) = resolveMessageWriteScope(store, scope);
    final account = _composeAccount(scope.accountId);
    final forwarding = intent == ComposeIntent.forward;
    final prefix = forwarding ? 'Fwd:' : 'Re:';
    final subject = decodeMailSubject(message.subject);
    final seen = <String>{account.email.toLowerCase()};
    final to = <String>[];
    final cc = <String>[];
    if (!forwarding) {
      if (seen.add(message.fromAddress.toLowerCase())) {
        to.add(message.fromAddress);
      }
      if (intent == ComposeIntent.replyAll) {
        for (final address in message.toList) {
          if (seen.add(address.address.toLowerCase())) to.add(address.address);
        }
        for (final address in message.ccList) {
          if (seen.add(address.address.toLowerCase())) cc.add(address.address);
        }
      }
    }
    final quote = ComposeQuote.fromOriginal(
      fromName: message.fromName,
      fromAddress: message.fromAddress,
      bodyText: message.bodyText,
      bodyHtml: message.bodyHtmlRaw,
    );
    final sourceAttachments = forwarding
        ? store.listAttachmentsByMessage(message.id)
        : const <MailAttachmentRecord>[];
    if (sourceAttachments.length > maxComposeUploads) throw composeInvalid();
    var total = 0;
    for (final attachment in sourceAttachments) {
      final path = attachment.localPath;
      if (path == null) throw composeInvalid();
      final size = File(path).lengthSync();
      total += size;
      if (size > maxComposeAttachmentBytes || total > maxComposeTotalBytes) {
        throw composeInvalid();
      }
    }
    // Forward attachments become session-owned tokens; callers
    // never receive local paths.
    final uploaded = <ComposeAttachment>[];
    try {
      final canonicalRoot = Directory(attachmentsDir).resolveSymbolicLinksSync();
      for (final attachment in sourceAttachments) {
        final canonical =
            File(attachment.localPath!).resolveSymbolicLinksSync();
        if (!canonical.startsWith('$canonicalRoot/') ||
            FileSystemEntity.typeSync(canonical) != FileSystemEntityType.file) {
          throw composeInvalid();
        }
        final bytes = File(canonical).readAsBytesSync();
        uploaded.add(_stageComposeBytes(account.id, attachment.filename, bytes));
      }
    } catch (e) {
      for (final attachment in uploaded) {
        try {
          _cleanupComposeUpload(account.id, attachment.id);
        } catch (_) {}
      }
      rethrow;
    }
    return ComposeContent(
      draftId: null,
      to: to,
      cc: cc,
      bcc: const [],
      subject: subject.toLowerCase().startsWith(prefix.toLowerCase())
          ? subject
          : '$prefix $subject',
      bodyText: '',
      bodyHtml: null,
      quote: quote,
      inReplyTo: forwarding ? null : message.messageIdHeader,
      attachments: uploaded,
    );
  }

  // -------------------------------------------------------------------------
  // Remote drafts (session/compose/remote_drafts.rs)

  FullAccountRecord _remoteComposeAccount(String accountId) {
    final account = _composeAccount(accountId);
    if (account.provider != 'gmail' &&
        account.provider != 'outlook' &&
        account.provider != 'imap') {
      invalidRemoteDraft();
    }
    return account;
  }

  Future<RemoteDraftPage> listRemoteComposeDrafts(
    String accountId,
    String? cursor,
  ) async {
    if (cursor != null) validatePageToken(cursor);
    final account = _remoteComposeAccount(accountId);
    switch (account.provider) {
      case 'imap':
        final folder = store.findFolderByRoleOrNull(accountId, 'drafts');
        if (folder == null) invalidRemoteDraft();
        final provider = await connector.connectImap(accountId) as ImapProvider;
        try {
          return await ImapRemoteDrafts(provider)
              .page(folder!, cursor)
              .timeout(const Duration(seconds: 120), onTimeout: () => invalidRemoteDraft());
        } finally {
          await connector.releaseImap(provider);
        }
      case 'gmail':
        final (provider, _) = await _gmailChannel(account);
        return gmailRemoteDraftPage(provider, cursor).timeout(
          const Duration(seconds: 120),
          onTimeout: () => invalidRemoteDraft(),
        );
      default:
        final (provider, _) = await _outlookChannel(account);
        return outlookRemoteDraftPage(provider, cursor).timeout(
          const Duration(seconds: 120),
          onTimeout: () => invalidRemoteDraft(),
        );
    }
  }

  Future<RemoteDraftSnapshot> _fetchRemoteDraftSnapshot(
    String accountId,
    FullAccountRecord account,
    String remoteId,
  ) async {
    switch (account.provider) {
      case 'imap':
        final folder = store.findFolderByRoleOrNull(accountId, 'drafts');
        if (folder == null) invalidRemoteDraft();
        final provider = await connector.connectImap(accountId) as ImapProvider;
        try {
          return await ImapRemoteDrafts(provider)
              .snapshot(folder!, remoteId)
              .timeout(const Duration(seconds: 180), onTimeout: () => invalidRemoteDraft());
        } finally {
          await connector.releaseImap(provider);
        }
      case 'gmail':
        final (provider, _) = await _gmailChannel(account);
        return gmailRemoteDraftSnapshot(provider, remoteId).timeout(
          const Duration(seconds: 180),
          onTimeout: () => invalidRemoteDraft(),
        );
      default:
        final (provider, _) = await _outlookChannel(account);
        return outlookRemoteDraftSnapshot(provider, remoteId).timeout(
          const Duration(seconds: 180),
          onTimeout: () => invalidRemoteDraft(),
        );
    }
  }

  Future<ComposeContent> recoverRemoteComposeDraft(
    String accountId,
    String remoteId,
  ) async {
    validateRemoteId(remoteId);
    final account = _remoteComposeAccount(accountId);
    final snapshot = await _fetchRemoteDraftSnapshot(accountId, account, remoteId);
    return _saveRemoteComposeCopy(accountId, snapshot, remoteId);
  }

  ComposeContent _saveRemoteComposeCopy(
    String accountId,
    RemoteDraftSnapshot snapshot,
    String remoteId,
  ) {
    final account = _composeAccount(accountId);
    final staged = <String>[];
    try {
      for (final attachment in snapshot.attachments) {
        staged.add(
          _stageComposeBytes(accountId, attachment.meta.filename, attachment.data).id,
        );
      }
      final input = ComposeInput(
        to: [for (final a in snapshot.draft.to) a.address],
        cc: [for (final a in snapshot.draft.cc) a.address],
        bcc: [for (final a in snapshot.draft.bcc) a.address],
        subject: snapshot.draft.subject,
        bodyText: snapshot.draft.bodyText,
        bodyHtml: snapshot.draft.bodyHtml,
        inReplyTo: snapshot.draft.inReplyTo,
        attachmentIds: staged,
      );
      final draft = _composeDraft(accountId, input, false);
      draft.from = account.senderIdentity();
      senderMailboxParts(draft.from!);
      final linkedRemoteId =
          store.hasMessageByRemoteId(accountId, remoteId) ? null : remoteId;
      final id = saveDraftLocally(
        store,
        attachmentsDir,
        accountId,
        draft,
        null,
        linkedRemoteId,
      );
      return loadComposeDraft(accountId, id);
    } finally {
      for (final id in staged) {
        try {
          _cleanupComposeUpload(accountId, id);
        } catch (_) {}
      }
    }
  }

  /// True when the server copy of a linked draft no longer
  /// matches the saved local copy. Unlinked drafts and unreadable
  /// remotes report no conflict, so the local-first save proceeds
  /// exactly as before.
  Future<bool> _remoteDraftChanged(String accountId, String localId) async {
    try {
      final provenance = resolveDraftProvenance(store, accountId, localId);
      final remoteId = provenance.remoteId;
      if (remoteId == null) return false;
      final account = _remoteComposeAccount(accountId);
      final snapshot = await _fetchRemoteDraftSnapshot(accountId, account, remoteId);
      final local = loadComposeDraft(accountId, localId);
      return CanonicalDraft.fromSnapshot(snapshot) != CanonicalDraft.fromLocal(local);
    } catch (_) {
      return false;
    }
  }

  /// Best-effort IMAP counterpart of the OAuth remote save.
  Future<void> _syncImapRemoteDraft(
    String accountId,
    DraftMessage draft,
    String localId,
  ) async {
    try {
      final folder = store.findFolderByRoleOrNull(accountId, 'drafts');
      if (folder == null) invalidRemoteDraft();
      final provenance = resolveDraftProvenance(store, accountId, localId);
      final account = _composeAccount(accountId);
      final working = draft.clone()
        ..from = account.senderIdentity()
        ..attachmentPaths = [
          for (final a in store.listAttachmentsByMessage(localId))
            if (a.localPath != null) a.localPath!,
        ];
      final mime = Uint8List.fromList(buildDraftRaw(working));
      final provider = await connector.connectImap(accountId) as ImapProvider;
      try {
        final remote = ImapRemoteDrafts(provider);
        final newId = await remote
            .create(folder!, mime)
            .timeout(const Duration(seconds: 120), onTimeout: () => invalidRemoteDraft());
        final oldId = provenance.remoteId;
        if (oldId != null && oldId != newId) {
          try {
            await remote.delete(folder, oldId);
          } catch (_) {}
        }
        store.linkLocalDraftToRemote(accountId, localId, newId);
      } finally {
        await connector.releaseImap(provider);
      }
    } catch (_) {
      // The draft is saved locally; the IMAP remote save is
      // unavailable.
    }
  }

  /// Provider-first IMAP draft deletion: a remote failure aborts
  /// the delete so the local copy is never orphaned.
  Future<void> _deleteImapRemoteDraft(String accountId, String localId) async {
    final provenance = resolveDraftProvenance(store, accountId, localId);
    final remoteId = provenance.remoteId;
    if (remoteId == null) return;
    final folder = store.findFolderByRoleOrNull(accountId, 'drafts');
    if (folder == null) invalidRemoteDraft();
    final provider = await connector.connectImap(accountId) as ImapProvider;
    try {
      await ImapRemoteDrafts(provider)
          .delete(folder!, remoteId)
          .timeout(const Duration(seconds: 120), onTimeout: () => invalidRemoteDraft());
    } finally {
      await connector.releaseImap(provider);
    }
  }
}

// ---------------------------------------------------------------------------
// Canonical draft comparison (conflict detection)

List<String> _canonicalAddresses(List<String> addresses) {
  final values = [
    for (final a in addresses)
      if (a.trim().isNotEmpty) a.trim().toLowerCase(),
  ]..sort();
  return values.toSet().toList();
}

String _canonicalText(String text) =>
    text.replaceAll('\r\n', '\n').trimRight();

String? _canonicalHtml(String? html) {
  if (html == null) return null;
  final text = _canonicalText(html);
  return text.isEmpty ? null : text;
}

class CanonicalDraft {
  CanonicalDraft({
    required this.to,
    required this.cc,
    required this.bcc,
    required this.subject,
    required this.bodyText,
    required this.bodyHtml,
    required this.inReplyTo,
    required this.attachments,
  });

  final List<String> to;
  final List<String> cc;
  final List<String> bcc;
  final String subject;
  final String bodyText;
  final String? bodyHtml;
  final String? inReplyTo;
  final List<(String, int)> attachments;

  factory CanonicalDraft.fromSnapshot(RemoteDraftSnapshot snapshot) {
    final draft = snapshot.draft;
    return CanonicalDraft(
      to: _canonicalAddresses([for (final a in draft.to) a.address]),
      cc: _canonicalAddresses([for (final a in draft.cc) a.address]),
      bcc: _canonicalAddresses([for (final a in draft.bcc) a.address]),
      subject: draft.subject.trim(),
      bodyText: _canonicalText(draft.bodyText),
      bodyHtml: _canonicalHtml(draft.bodyHtml),
      inReplyTo: draft.inReplyTo?.trim(),
      attachments: _canonicalAttachments([
        for (final a in snapshot.attachments) (a.meta.filename, a.data.length),
      ]),
    );
  }

  factory CanonicalDraft.fromLocal(ComposeContent content) => CanonicalDraft(
        to: _canonicalAddresses(content.to),
        cc: _canonicalAddresses(content.cc),
        bcc: _canonicalAddresses(content.bcc),
        subject: content.subject.trim(),
        bodyText: _canonicalText(content.quote?.appendToText(content.bodyText) ?? content.bodyText),
        bodyHtml: _canonicalHtml(content.quote?.appendToHtml(content.bodyText, content.bodyHtml) ?? content.bodyHtml),
        inReplyTo: content.inReplyTo?.trim(),
        attachments: _canonicalAttachments([
          for (final a in content.attachments) (a.filename, a.size),
        ]),
      );

  static List<(String, int)> _canonicalAttachments(List<(String, int)> values) {
    final sorted = [...values]..sort((a, b) {
        final byName = a.$1.compareTo(b.$1);
        return byName != 0 ? byName : a.$2.compareTo(b.$2);
      });
    return sorted;
  }

  @override
  bool operator ==(Object other) =>
      other is CanonicalDraft &&
      _listEquals(to, other.to) &&
      _listEquals(cc, other.cc) &&
      _listEquals(bcc, other.bcc) &&
      subject == other.subject &&
      bodyText == other.bodyText &&
      bodyHtml == other.bodyHtml &&
      inReplyTo == other.inReplyTo &&
      _listEquals(attachments, other.attachments);

  @override
  int get hashCode => Object.hash(
        Object.hashAll(to),
        Object.hashAll(cc),
        Object.hashAll(bcc),
        subject,
        bodyText,
        bodyHtml,
        inReplyTo,
        Object.hashAll(attachments),
      );
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
