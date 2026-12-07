/// The live MailConnector: OAuth-backed Gmail/Outlook providers
/// and credential-backed IMAP; port of the connect_* paths in
/// crates/pebble-mail/src/pending/connections.rs.
library;

import 'credential_store.dart';
import 'credentials.dart';
import 'drafts.dart';
import 'gmail_provider.dart';
import 'imap_provider.dart';
import 'models.dart';
import 'oauth.dart';
import 'outlook_provider.dart';
import 'pending_remote.dart';
import 'xoauth2.dart';

/// The host supplies the OAuth client configuration per provider.
typedef OAuthConfigLoader = OAuthConfig Function(String provider);

class PebbleMailConnector extends MailConnector {
  PebbleMailConnector({
    required this.creds,
    required this.oauth,
    required this.xoauth2,
    required this.configFor,
  });

  final CredentialStore creds;
  final OAuthService oauth;
  final XOAuth2Service xoauth2;
  final OAuthConfigLoader configFor;

  @override
  Future<GmailProvider> connectGmail(String accountId) async {
    final auth = await oauth.ensureAuth(accountId, () => configFor('gmail'));
    return GmailProvider(auth.tokens.accessToken);
  }

  @override
  Future<OutlookProvider> connectOutlook(String accountId) async {
    final auth = await oauth.ensureAuth(accountId, () => configFor('outlook'));
    return OutlookProvider(auth.tokens.accessToken, accountId);
  }

  @override
  Future<ImapWriteProvider> connectImap(String accountId) async {
    final config = await loadImapConfigFresh(accountId);
    final provider = ImapProvider(config);
    await provider.connect();
    return provider;
  }

  @override
  Future<void> releaseImap(ImapWriteProvider provider) async {
    if (provider is ImapProvider) {
      try {
        await provider.disconnect();
      } catch (_) {}
    }
  }

  /// MailSession's ImapConfigLoader: refresh the XOAUTH2 token
  /// first, then read the (possibly rewritten) config.
  Future<ImapConfig> loadImapConfigFresh(String accountId) async {
    await xoauth2.ensureFresh(accountId);
    return loadImapConfig(creds, accountId);
  }

  /// DraftService's OAuthDraftTransportFactory: build the remote
  /// draft operations for an OAuth account together with the
  /// verified sender identity (prepare_send_transport's identity
  /// check; persisting the identity onto the account row lands
  /// with the account-admin wiring).
  Future<(RemoteDraftOperations, EmailAddress)> prepareOAuthDraftTransport(
    AccountRecord account,
  ) async {
    final provider = account.provider;
    if (provider != 'gmail' && provider != 'outlook') {
      throw StateError('Remote drafts require OAuth');
    }
    final auth = await oauth.ensureAuth(account.id, () => configFor(provider));
    final identity = await fetchMailboxIdentity(provider, auth);
    final sender = EmailAddress(
      name: identity.displayName,
      address: identity.email,
    );
    if (provider == 'gmail') {
      return (GmailDraftOperations(GmailProvider(auth.tokens.accessToken)), sender);
    }
    return (
      OutlookDraftOperations(OutlookProvider(auth.tokens.accessToken, account.id)),
      sender,
    );
  }
}
