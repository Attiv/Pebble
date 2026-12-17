/// Conversions between Dart-core models and the facade DTOs the UI
/// consumes. The facade DTO shapes are the former FRB shapes, carried
/// over unchanged.
library;

import '../core/account_admin.dart' as core_admin;
import '../core/imap_provider.dart';
import '../core/models.dart' as core_models;
import '../core/network_proxy.dart';
import '../core/profile_queries.dart';
import '../core/store_write.dart' as core_store_write;
import 'api.dart';
import 'api/organizing.dart';

extension AccountSummaryMapping on core_models.AccountSummary {
  AccountSummary toFacade() => AccountSummary(
    id: id,
    email: email,
    displayName: displayName,
    provider: provider,
    needsReconnectAfterRestore: needsReconnectAfterRestore,
    needsFirstSyncAfterRestore: needsFirstSyncAfterRestore,
    accountLabel: accountLabel,
    color: color,
  );
}

extension FullAccountMapping on core_store_write.FullAccountRecord {
  AccountSummary toFacade() => AccountSummary(
    id: id,
    email: email,
    displayName: displayName,
    provider: provider,
    accountLabel: accountLabel,
    color: color,
  );
}

extension FolderSummaryMapping on core_models.FolderSummary {
  FolderSummary toFacade() =>
      FolderSummary(id: id, accountId: accountId, name: name, role: role);
}

extension SummaryRowMapping on MessageSummaryRow {
  MessagePreview toFacade(String? readerFolderId) => MessagePreview(
    id: id,
    accountId: accountId,
    readerFolderId: readerFolderId,
    subject: subject,
    snippet: snippet,
    fromAddress: fromAddress,
    fromName: fromName,
    dateSeconds: date,
    snoozedUntilSeconds: snoozedUntil,
    isRead: isRead,
    isStarred: isStarred,
    hasAttachments: hasAttachments,
  );
}

extension RecipientMapping on core_models.EmailAddress {
  EmailRecipient toFacade() => EmailRecipient(name: name, address: address);
}

/// 'todo' | 'waiting' | 'done' for a facade board column.
String boardColumnName(BoardColumn column) => switch (column) {
  BoardColumn.todo => 'todo',
  BoardColumn.waiting => 'waiting',
  BoardColumn.done => 'done',
};

BoardColumn boardColumnFromName(String name) => switch (name) {
  'waiting' => BoardColumn.waiting,
  'done' => BoardColumn.done,
  _ => BoardColumn.todo,
};

ImapSecurity imapSecurityOf(DraftConnectionSecurity security) =>
    switch (security) {
      DraftConnectionSecurity.tls => ImapSecurity.tls,
      DraftConnectionSecurity.startTls => ImapSecurity.startTls,
    };

DraftConnectionSecurity draftSecurityOf(ImapSecurity security) =>
    switch (security) {
      ImapSecurity.tls => DraftConnectionSecurity.tls,
      ImapSecurity.startTls => DraftConnectionSecurity.startTls,
      ImapSecurity.plain => DraftConnectionSecurity.tls,
    };

/// The facade proxy policy mirrors the core AccountProxyMode 1:1.
AccountProxyPolicy proxyPolicyOf(AccountProxyMode mode) => switch (mode) {
  AccountProxyMode.inherit => AccountProxyPolicy.inherit,
  AccountProxyMode.disabled => AccountProxyPolicy.disabled,
  AccountProxyMode.custom => AccountProxyPolicy.custom,
};

AccountProxyMode proxyModeOf(AccountProxyPolicy policy) => switch (policy) {
  AccountProxyPolicy.inherit => AccountProxyMode.inherit,
  AccountProxyPolicy.disabled => AccountProxyMode.disabled,
  AccountProxyPolicy.custom => AccountProxyMode.custom,
};

extension LabelRecordMapping on core_store_write.LabelRecord {
  MailLabel toFacade() =>
      MailLabel(id: id, name: name, color: color, isSystem: isSystem);
}
