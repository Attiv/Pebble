# Pebble 桥接接口清单（Dart 重写 P0 资产）

来源：2026-12-05 生成代码实测统计（`lib/src/rust/api.dart` + `lib/src/rust/api/` 18 个模块文件）。UI 侧调用面共 **152 个函数、约 92 个 DTO 类型**，与基线 158 个 handler 的差额为 trait/stream 辅助项。重写策略：DTO 类定义原样保留为纯 Dart 模型（去掉 FRB 注解与 wire 引用），152 个函数逐一改由 Dart 服务实现，签名不变，UI 不改。

## 自由函数（34）

### api.dart（19）— 只读资料访问与打开
`openWritableMailProfile`（返回 WritableMailProfile）、`initialize`、`resolveProfileDirectory`、`getProfileStorageNamespace`、`listAccountsFromProfile`、`getMailboxUnreadCountsFromProfile`、`listFoldersFromProfile`、`listMessagesFromProfile`、`listStarredMessagesFromProfile`、`listSnoozedMessagesFromProfile`、`searchMessagesFromProfile`、`advancedSearchFromProfile`、`listBoardMessagesFromProfile`、`getMessageDetailFromProfile`、`listContactsFromProfile`、`getMessageContactFromProfile`、`saveDocumentFromProfile`、`readAttachmentFromProfile`（+1 个重载变体）。

### 模块文件（15）
- calendar：`getCachedMeetingInvitationFromProfile`、`readCachedCalendarInvitationFromProfile`、`openCalendarInvitationOnDesktop`
- threads：`listThreadsFromProfile`、`listThreadMessagesFromProfile`、`listFullThreadMessagesFromProfile`
- organizing：`getMessageLabelsBatchFromProfile`
- maintenance：`runUnattendedMaintenance`
- appearance：`importBackgroundImageFromProfile`、`deleteBackgroundImageFromProfile`
- health：`flutterSourceVersion`、`checkProfileHealth`、`checkFlutterUpdate`
- diagnostics：`pruneExpiredTemporaryExports`、`readAppLog`

## WritableMailProfile 方法（118）

账户与连接：`addManualAccount`、`applyOauthIdentity`、`previewOauthIdentity`、`beginOauthSignIn`、`finishOauthSignIn`、`deleteAccount`、`updateAccountColor`、`updateAccountNames`、`getManualIncomingSettings`、`updateManualIncomingSettings`、`getManualSmtpSettings`、`updateManualSmtpSettings`、`replaceManualPassword`、`testManualIncomingSettings`、`testManualSmtpSettings`、`testDraftIncomingConnection`、`testDraftSmtpConnection`、`testAccountConnection`、`getXoauth2Status`、`setXoauth2Refresh`、`getAccountProxySetting`、`updateAccountProxySetting`、`updateGlobalProxy`、`getImapSyncFolders`、`updateImapSyncFolders`。

同步运行时：`startSync`、`stopSync`、`triggerSync`、`networkOnline`、`windowFocus`、`recoverMobileForeground`、`suspendProfileEditing`、`resumeProfileEditing`。

邮件写操作：`updateMessageFlags`、`retryMessageFlags`、`archiveOrRestoreMessage`、`restoreMessage`、`deleteMessage`、`moveToFolder`、`changeMessageLabel`、`markAllRead`、`setMessageSnooze`、`wakeDueSnoozes`、`batchMail`、`prepareEmptyTrash`、`emptyTrash`、`dismissFailedOperations`、`messageOrganization`、`trustMessageSender`、`removeSenderTrust`。

写作与草稿：`prepareReply`、`listRemoteCompose`、`recoverRemoteCompose`、`saveCompose`、`sendCompose`、`deleteCompose`、`stageComposeFile`、`cleanupComposeFile`、`getEmailSignature`、`setEmailSignature`、`migrateEmailSignatureIfAbsent`、`saveEmailTemplate`、`updateEmailTemplate`、`deleteEmailTemplate`、`importEmailTemplate`、`assistCompose`。

组织：`moveToKanban`、`removeFromKanban`、`moveExistingKanbanCard`、`reorderKanbanCards`、`updateKanbanPosition`、`getKanbanCardPosition`、`kanbanReorderSnapshot`、`getKanbanContextNote`、`setKanbanContextNote`、`mergeKanbanContextNote`、`saveMailRule`、`deleteMailRule`。

联系人：`contactForEditing`、`saveContact`、`deleteContact`、`setContactFavorite`、`suppressContactSuggestion`、`importContactsVcard`、`exportContactsVcard`。

智能：`intelligenceSettings`、`saveIntelligenceSettings`、`deleteIntelligenceSettings`、`testIntelligenceSettings`、`readerIntelligence`。

日历：`checkMeetingInvitation`、`calendarInvitationFile`。

设置与备份：`profileSettings`、`exportSettingsBackup`、`previewSettingsBackup`、`restoreSettingsBackup`、`exportDocument`、`saveBackupPreferences`、`backupPreferences`、`deleteBackupPreferences`、`backupToWebdav`、`previewWebdavBackup`、`testWebdavConnection`、`runDueAutoBackup`。

推送：`pushSettings`、`savePushSettings`、`registerPushDevice`、`unregisterPushDevice`、`syncPushWatches`、`providerPush`、`quarantinedPushWatchCount`、`forgetQuarantinedPushWatches`。

搜索：`rebuildSearchIndex`。

## 阶段映射

- P1（只读）：api.dart 19 个自由函数中的读取类 + threads/calendar/organizing 自由函数 + `openWritableMailProfile`。
- P2（同步）：同步运行时组 + 账户连接测试组 + `providerPush` 的 watch 底层。
- P3（写路径）：邮件写操作、写作与草稿、组织、联系人、设置与备份、日历、账户管理组。
- P4：`rebuildSearchIndex`、`searchMessagesFromProfile`、`advancedSearchFromProfile`、智能组、翻译相关（readerIntelligence 内）。
- P5：推送组、maintenance、health、diagnostics、appearance。
