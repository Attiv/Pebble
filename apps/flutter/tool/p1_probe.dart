import 'dart:convert';
import 'dart:io';

import 'package:pebble/src/core/pebble_crypto.dart';
import 'package:pebble/src/core/profile.dart';
import 'package:pebble/src/core/store.dart';

/// P1 Dart probe: prints the Dart core's read results for a profile
/// directory in the same line format as the Rust p1_probe example so the
/// two outputs can be diffed. Also verifies, per account, that auth_data
/// decrypts with the profile DEK (pass PEBBLE_P1_DEK as hex in the
/// environment); only the outcome and plaintext length are printed, never
/// the plaintext itself.
///
/// Usage: dart run tool/p1_probe.dart <profile_dir>
Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln('usage: p1_probe <profile_dir>');
    exitCode = 64;
    return;
  }
  final profileDir = args[0];
  final sep = Platform.pathSeparator;

  final idFile = File('$profileDir${sep}profile-id');
  final profileId = idFile.readAsStringSync().trim();
  stdout.writeln('namespace=${profileStorageNamespace(profileId)}');

  final store = PebbleStore.openReadOnly('$profileDir${sep}db${sep}pebble.db');
  final accounts = store.listAccounts();
  for (final account in accounts) {
    stdout.writeln('account=${account.id}|${account.email}|${account.provider}');
  }

  final byAccount = store.unreadCountsByAccount();
  final accountIds = byAccount.keys.toList()..sort();
  for (final id in accountIds) {
    stdout.writeln('unread_account=$id=${byAccount[id]}');
  }

  if (accounts.isNotEmpty) {
    final first = accounts.first;
    for (final folder in store.listFolders(first.id)) {
      stdout.writeln('folder=${folder.id}|${folder.name}');
    }
    final folderCounts = store.folderUnreadCounts(first.id);
    // Mirror the Rust API: folder counts are retained only for folders
    // that exist in the folder list.
    final known = store.listFolders(first.id).map((f) => f.id).toSet();
    final folderIds = folderCounts.keys.where(known.contains).toList()..sort();
    for (final id in folderIds) {
      stdout.writeln('unread_folder=$id=${folderCounts[id]}');
    }
  }

  final page = store.listMessages(limit: 20, offset: 0);
  stdout.writeln('page_has_more=${page.hasMore}');
  for (final message in page.messages) {
    stdout.writeln(
      'message=${message.id}|${message.dateSeconds}|${message.subject}',
    );
  }

  if (page.messages.isNotEmpty) {
    final first = page.messages.first;
    final detail = store.getMessageDetail(first.id);
    if (detail != null) {
      stdout.writeln('detail=${detail.id}|${detail.dateSeconds}|${detail.subject}');
    }
  }

  final dekHex = Platform.environment['PEBBLE_P1_DEK'];
  if (dekHex != null && dekHex.isNotEmpty) {
    final crypto = PebbleCrypto.fromKeyHex(dekHex);
    for (final account in accounts) {
      final cipher = store.accountAuthData(account.id);
      if (cipher == null) {
        stdout.writeln('auth=${account.id}|none');
        continue;
      }
      try {
        final result = await crypto.decryptFor(
          'accounts.auth_data',
          account.id,
          cipher,
        );
        var jsonOk = false;
        try {
          jsonDecode(utf8.decode(result.plaintext));
          jsonOk = true;
        } catch (_) {}
        stdout.writeln(
          'auth=${account.id}|ok|len=${result.plaintext.length}|json=$jsonOk|legacy=${result.needsMigration}',
        );
      } catch (e) {
        stdout.writeln('auth=${account.id}|FAIL|$e');
      }
    }
  }

  store.close();
}
