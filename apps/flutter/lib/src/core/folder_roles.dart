/// Folder role detection shared by the IMAP and Outlook engines; port of
/// pebble-mail/src/imap.rs detect_folder_role and folder_sort_order.
///
/// Roles are the store's string forms: 'inbox', 'sent', 'drafts',
/// 'trash', 'archive', 'spam'.
String? detectFolderRole(String name) {
  final lower = name.toLowerCase();
  // Check last component after hierarchy separator.
  var leaf = lower.split('/').last;
  leaf = leaf.split('.').last;

  if (leaf == 'inbox' || leaf == '收件箱') {
    return 'inbox';
  } else if (leaf.contains('sent') ||
      leaf.contains('已发送') ||
      leaf.contains('已发件')) {
    return 'sent';
  } else if (leaf.contains('draft') || leaf.contains('草稿')) {
    return 'drafts';
  } else if (leaf.contains('trash') ||
      leaf.contains('deleted') ||
      leaf.contains('已删除') ||
      leaf.contains('废纸篓')) {
    return 'trash';
  } else if (leaf.contains('archive') ||
      leaf.contains('归档') ||
      leaf.contains('存档')) {
    return 'archive';
  } else if (leaf.contains('spam') ||
      leaf.contains('junk') ||
      leaf.contains('垃圾') ||
      leaf.contains('病毒') ||
      leaf.contains('广告')) {
    return 'spam';
  }
  return null;
}

/// Sort order for folder roles.
int folderRoleSortOrder(String? role) => switch (role) {
  'inbox' => 0,
  'drafts' => 1,
  'sent' => 2,
  'archive' => 3,
  'spam' => 4,
  'trash' => 5,
  _ => 100,
};
