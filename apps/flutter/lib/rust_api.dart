// Public API surface for the mail core. Since the Dart-core switch
// (DART_CORE_PLAN P6) this barrel is backed entirely by the pure-Dart
// core in lib/src/core through the facade in lib/src/facade; the file
// name is kept so existing imports across the UI keep working.

export 'src/core/backup.dart' show NoMailboxLoginToExport;
export 'src/facade/api.dart'
    show
        AccountSummary,
        AccountIdentityPreview,
        AdvancedMailSearch,
        advancedSearchFromProfile,
        AccountSmtpSettings,
        AccountIncomingSettings,
        AccountProxyPolicy,
        AccountProxyPreferences,
        AttachmentExport,
        BlockedTracker,
        BoardCardPosition,
        BoardColumn,
        BoardReorderCard,
        BoardReorderSnapshot,
        DraftConnectionSecurity,
        DraftConnectionSettings,
        DraftIncomingProtocol,
        EmailRecipient,
        FolderSummary,
        MessageAttachment,
        MessageDetail,
        MessagePage,
        MessagePreview,
        MessagePrivacyMode,
        MailArchiveUpdate,
        MailLifecycleUpdate,
        MailFlagUpdate,
        MailRetryUpdate,
        MailboxSyncEvent,
        MailboxSyncPhase,
        MailboxUnreadCounts,
        ManualAccountRequest,
        ManualPasswordSlot,
        WritableMailProfile,
        SavedContact,
        SavedContactEmail,
        SavedContactPage,
        getMessageContactFromProfile,
        getMessageDetailFromProfile,
        getMailboxUnreadCountsFromProfile,
        initialize,
        listAccounts,
        listAccountsFromProfile,
        listBoardMessagesFromProfile,
        listContactsFromProfile,
        listFoldersFromProfile,
        listMessagesFromProfile,
        listSnoozedMessagesFromProfile,
        listStarredMessagesFromProfile,
        openWritableMailProfile,
        readAttachmentFromProfile,
        saveDocumentFromProfile,
        resolveProfileDirectory,
        getProfileStorageNamespace,
        searchMessagesFromProfile;
export 'src/facade/api/health.dart'
    show
        ReleaseUpdate,
        flutterSourceVersion,
        checkProfileHealth,
        checkFlutterUpdate;
export 'src/facade/api/diagnostics.dart'
    show AppLogSnapshot, readAppLog, pruneExpiredTemporaryExports;
export 'src/facade/api/appearance.dart'
    show
        ImportedBackgroundImage,
        importBackgroundImageFromProfile,
        deleteBackgroundImageFromProfile;
export 'src/facade/api/push.dart' show PushSettings, PushWatchSync;
export 'src/facade/api/sync_runtime.dart'
    show MailSyncWorker, MailSyncPhase, MailSyncEvent;
export 'src/facade/api/oauth_sign_in.dart'
    show OAuthProvider, OAuthSignInLaunch, OAuthSignInTicket;
export 'src/facade/api/compose.dart'
    show
        ComposeDraft,
        ComposeFile,
        ComposeQuote,
        ComposeRequest,
        RemoteComposeSummary,
        RemoteComposePage,
        ReplyIntent,
        DeliveryStatus,
        SavedEmailTemplate,
        SavedEmailSignature;
export 'src/facade/api/contacts.dart'
    show
        ContactSnapshot,
        ContactAddress,
        ContactAddressLabel,
        ContactSaveRequest,
        RecipientSuggestion,
        ContactImportResult;
export 'src/facade/api/organizing.dart'
    show
        MailLabel,
        MessageLabels,
        MessageOrganization,
        SenderTrustEntry,
        SenderTrustLevel,
        getMessageLabelsBatchFromProfile;
export 'src/facade/api/settings.dart'
    show ProfileSettings, MailRule, PendingOperation;
export 'src/facade/api/intelligence.dart'
    show
        ServiceConfiguration,
        IntelligenceSettings,
        AssistantAction,
        AssistantTone,
        AssistantLength,
        ComposeAssistantRequest,
        AssistantResult,
        BilingualText;
export 'src/facade/api/batch.dart'
    show MailSelection, MailBatchAction, MailBatchResult;
export 'src/facade/api/account_controls.dart'
    show AccountSyncFolders, ImapSyncFolder, AccountXOAuth2Status;
export 'src/facade/api/threads.dart'
    show
        MailThread,
        MailThreadPage,
        listThreadsFromProfile,
        listThreadMessagesFromProfile,
        listFullThreadMessagesFromProfile;
export 'src/facade/api/calendar.dart'
    show
        MeetingInvitation,
        InvitationTime,
        MeetingInvitationCheck,
        InvitationEventTiming,
        getCachedMeetingInvitationFromProfile,
        readCachedCalendarInvitationFromProfile,
        openCalendarInvitationOnDesktop;
export 'src/facade/api/trash.dart'
    show TrashCleanupPreview, TrashCleanupSnapshot, TrashCleanupResult;
export 'src/facade/api/maintenance.dart'
    show UnattendedMaintenanceReport, runUnattendedMaintenance;
export 'src/facade/api/backup.dart'
    show
        WebDavRequest,
        BackupPreferences,
        BackupSummary,
        BackupRestorePreview,
        BackupAccountReadiness,
        BackupRestoreSnapshot;

/// Kept for call-site compatibility: the Dart core needs no native
/// library initialization.
Future<void> initializeRustBridge() async {}

