import 'dart:io' show Platform;

/// Shared badge and mark-all-read scope. SQL expects messages aliased as m.
const countableMailWhere =
    "m.is_draft = 0 AND m.is_deleted = 0 AND NOT EXISTS ("
    "SELECT 1 FROM message_folders mf JOIN folders f ON f.id = mf.folder_id "
    "WHERE mf.message_id = m.id AND (f.role IN ('trash', 'spam', 'drafts') OR "
    "f.name IN ('Calendar', 'Contacts', 'Tasks', 'Notes', 'Journal', '日历', '联系人', '任务', '日记', '注释', '便笺') "
    "OR f.name LIKE 'Calendar/%' OR f.name LIKE '日历/%'))";

const countableUnreadWhere = 'm.is_read = 0 AND $countableMailWhere';

/// An unfiled legacy cache row has no reachable mailbox action. Keep it in
/// the batch's skipped report without showing it as an actionable badge.
const badgeUnreadWhere =
    '$countableUnreadWhere AND EXISTS ('
    'SELECT 1 FROM message_folders mx JOIN folders fx ON fx.id=mx.folder_id '
    'WHERE mx.message_id=m.id AND fx.account_id=m.account_id)';

/// A sent-only copy is not waiting for its author to read it. Mail also
/// present in the Inbox or another ordinary folder retains its original flag.
const _macFolder =
    ' FROM message_folders mm JOIN folders fm ON fm.id=mm.folder_id '
    'WHERE mm.message_id=m.id AND fm.account_id=m.account_id ';
const _sent =
    "(COALESCE(fm.role,'')='sent' OR upper(fm.remote_id)='SENT' OR fm.remote_id='__local_sent__')";
const _allMail =
    "(COALESCE(fm.role,'') IN ('all','all_mail') OR upper(fm.remote_id) IN ('ALL_MAIL','ALL','[GMAIL]/ALL MAIL'))";
// On iOS use Gmail's Inbox scope, matching labels/INBOX messagesUnread.
const _iosGmailInboxOnly =
    'NOT EXISTS (SELECT 1 FROM accounts ac '
    "WHERE ac.id=m.account_id AND ac.provider='gmail') OR "
    "EXISTS (SELECT 1 $_macFolder AND fm.role='inbox')";

String get platformBadgeUnreadWhere => Platform.isIOS
    ? '$badgeUnreadWhere AND ($_iosGmailInboxOnly)'
    : !Platform.isMacOS
    ? badgeUnreadWhere
    : '$badgeUnreadWhere AND (NOT EXISTS (SELECT 1 $_macFolder AND $_sent) OR '
          'EXISTS (SELECT 1 $_macFolder AND NOT $_sent AND NOT $_allMail))';
