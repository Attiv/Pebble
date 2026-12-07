/// IMAP remote drafts; port of
/// crates/pebble-mail/src/imap/remote_drafts.rs. References and
/// cursors are opaque base64url JSON scoped to one mailbox
/// generation (UIDVALIDITY), so a stale reference can never act
/// on a different generation's messages. Deviations from the Rust
/// raw-session implementation, all imposed by enough_mail:
/// mailboxes are SELECTed rather than EXAMINEd for fetches,
/// header fetches are not partial, FETCH validation is
/// best-effort (no tagged-response checking, no duplicate-UID
/// detection), and APPEND goes through a text API (draft MIME
/// produced by Pebble's own builder is valid UTF-8).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'imap_provider.dart';
import 'mime_parser.dart';
import 'models.dart';
import 'remote_drafts.dart';
import 'thread.dart';

class _Scope {
  _Scope({
    required this.version,
    required this.account,
    required this.folder,
    required this.mailbox,
    required this.validity,
  });

  final int version;
  final String account;
  final String folder;
  final String mailbox;
  final int validity;

  bool matches(FolderRecord folder) =>
      version == 1 &&
      validity > 0 &&
      account == folder.accountId &&
      this.folder == folder.id &&
      mailbox == folder.remoteId;

  Map<String, dynamic> toJson() => {
        'version': version,
        'account': account,
        'folder': folder,
        'mailbox': mailbox,
        'validity': validity,
      };

  static _Scope fromJson(Map<String, dynamic> json) {
    _requireKeys(json, const {'version', 'account', 'folder', 'mailbox', 'validity'});
    final version = json['version'];
    final account = json['account'];
    final folder = json['folder'];
    final mailbox = json['mailbox'];
    final validity = json['validity'];
    if (version is! int ||
        account is! String ||
        folder is! String ||
        mailbox is! String ||
        validity is! int) {
      invalidRemoteDraft();
    }
    return _Scope(
      version: version,
      account: account,
      folder: folder,
      mailbox: mailbox,
      validity: validity,
    );
  }
}

void _requireKeys(Map<String, dynamic> json, Set<String> keys) {
  if (json.length != keys.length || !json.keys.every(keys.contains)) {
    invalidRemoteDraft();
  }
}

class _Reference {
  _Reference({required this.scope, required this.uid});
  final _Scope scope;
  final int uid;

  Map<String, dynamic> toJson() => {'scope': scope.toJson(), 'uid': uid};

  static _Reference fromJson(Map<String, dynamic> json) {
    _requireKeys(json, const {'scope', 'uid'});
    final scope = json['scope'];
    final uid = json['uid'];
    if (scope is! Map<String, dynamic> || uid is! int) invalidRemoteDraft();
    return _Reference(scope: _Scope.fromJson(scope), uid: uid);
  }
}

class _Cursor {
  _Cursor({
    required this.scope,
    required this.count,
    required this.uidNext,
    required this.before,
  });
  final _Scope scope;
  final int count;
  final int uidNext;
  final int before;

  Map<String, dynamic> toJson() => {
        'scope': scope.toJson(),
        'count': count,
        'uid_next': uidNext,
        'before': before,
      };

  static _Cursor fromJson(Map<String, dynamic> json) {
    _requireKeys(json, const {'scope', 'count', 'uid_next', 'before'});
    final scope = json['scope'];
    final count = json['count'];
    final uidNext = json['uid_next'];
    final before = json['before'];
    if (scope is! Map<String, dynamic> ||
        count is! int ||
        uidNext is! int ||
        before is! int) {
      invalidRemoteDraft();
    }
    return _Cursor(
      scope: _Scope.fromJson(scope),
      count: count,
      uidNext: uidNext,
      before: before,
    );
  }
}

String _encode(Map<String, dynamic> value) =>
    base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');

Map<String, dynamic> _decode(String value) {
  validatePageToken(value);
  final bytes = decodeDraftBase64url(value);
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(bytes));
  } catch (_) {
    invalidRemoteDraft();
  }
  if (decoded is Map<String, dynamic>) return decoded;
  invalidRemoteDraft();
}

void _validateFolder(FolderRecord folder) {
  if (folder.role != 'drafts' ||
      folder.accountId.isEmpty ||
      folder.id.isEmpty ||
      folder.remoteId.isEmpty ||
      folder.remoteId.length > 512 ||
      folder.remoteId.runes.any((r) => r < 0x20 || r == 0x7f)) {
    invalidRemoteDraft();
  }
}

class ImapRemoteDrafts {
  ImapRemoteDrafts(this.provider);

  final ImapProvider provider;

  (int, int, int) _stateOf(int? validity, int exists, int? next) {
    if (validity != null && next != null && validity > 0 && next > 0) {
      return (validity, exists, next);
    }
    invalidRemoteDraft();
  }

  Future<(int, int, int)> _examine(FolderRecord folder) async {
    final box = await provider.examineDraftsMailbox(folder.remoteId);
    return _stateOf(box.uidValidity, box.messagesExists, box.uidNext);
  }

  /// remote_draft_page: newest-first header summaries for one
  /// page of the Drafts mailbox, with a scope-checked cursor.
  Future<RemoteDraftPage> page(FolderRecord folder, String? cursor) async {
    _validateFolder(folder);
    _Cursor? decoded;
    if (cursor != null) {
      decoded = _Cursor.fromJson(_decode(cursor));
      if (!decoded.scope.matches(folder) ||
          decoded.before == 0 ||
          decoded.before >= decoded.count ||
          decoded.uidNext == 0) {
        invalidRemoteDraft();
      }
    }
    try {
      final (validity, count, uidNext) = await _examine(folder);
      if (decoded != null &&
          (decoded.scope.validity != validity ||
              decoded.count != count ||
              decoded.uidNext != uidNext)) {
        invalidRemoteDraft();
      }
      if (count == 0) {
        return const RemoteDraftPage(drafts: [], nextPage: null);
      }
      final before = decoded?.before ?? count;
      var start = before - (remoteDraftPageSize - 1);
      if (start < 1) start = 1;
      final rows = await provider.fetchDraftHeaders(folder.remoteId, start, before);
      if (rows.length > remoteDraftPageSize) invalidRemoteDraft();
      final checked = await _examine(folder);
      if (checked != (validity, count, uidNext)) invalidRemoteDraft();
      final scope = _Scope(
        version: 1,
        account: folder.accountId,
        folder: folder.id,
        mailbox: folder.remoteId,
        validity: validity,
      );
      final sorted = [...rows]..sort((a, b) => b.$1.compareTo(a.$1));
      final drafts = <RemoteDraftSummary>[];
      for (final (_, uid, deleted, message) in sorted) {
        if (deleted) continue;
        if (uid >= uidNext) invalidRemoteDraft();
        final parsed = parseMimeMessage(message);
        final id = _encode(_Reference(scope: scope, uid: uid).toJson());
        validateRemoteId(id);
        drafts.add(remoteSummary(id, parsed.subject, [
          for (final address in parsed.toList) address.address,
        ]));
      }
      String? nextPage;
      if (start > 1) {
        nextPage = _encode(
          _Cursor(scope: scope, count: count, uidNext: uidNext, before: start - 1)
              .toJson(),
        );
        validatePageToken(nextPage);
      }
      return RemoteDraftPage(drafts: drafts, nextPage: nextPage);
    } on ImapMailException {
      invalidRemoteDraft();
    }
  }

  /// remote_draft_snapshot: recover one draft's full MIME.
  Future<RemoteDraftSnapshot> snapshot(FolderRecord folder, String id) async {
    _validateFolder(folder);
    validateRemoteId(id);
    final reference = _Reference.fromJson(_decode(id));
    if (!reference.scope.matches(folder) || reference.uid == 0) {
      invalidRemoteDraft();
    }
    try {
      final (validity, _, uidNext) = await _examine(folder);
      if (validity != reference.scope.validity || reference.uid >= uidNext) {
        invalidRemoteDraft();
      }
      final fetched = await provider.fetchDraftFull(folder.remoteId, reference.uid);
      if (fetched == null) invalidRemoteDraft();
      final (deleted, message) = fetched;
      if (deleted) invalidRemoteDraft();
      final checked = await _examine(folder);
      if (checked.$1 != reference.scope.validity) invalidRemoteDraft();
      return snapshotFromParsed(parseMimeMessage(message));
    } on ImapMailException {
      invalidRemoteDraft();
    }
  }

  /// remote_draft_create: APPEND with a unique marker header,
  /// then find the new UID by searching for the marker (never
  /// trusting APPENDUID or racing other clients).
  Future<String> create(FolderRecord folder, Uint8List mime) async {
    _validateFolder(folder);
    if (mime.isEmpty || mime.length > maxRemoteMimeBytes) {
      invalidRemoteDraft();
    }
    final marker = newId();
    final wire = 'X-Pebble-Draft-Id: $marker\r\n${utf8.decode(mime, allowMalformed: true)}';
    try {
      final status = await provider.getMailboxStatus(folder.remoteId);
      final validity = status.uidValidity;
      if (validity == null || validity <= 0) invalidRemoteDraft();
      await provider.appendDraftMessage(folder.remoteId, wire, const ['\\Seen', '\\Draft']);
      final uids = await provider.uidSearchDraftMarker(folder.remoteId, marker);
      var uid = 0;
      for (final candidate in uids) {
        if (candidate > uid) uid = candidate;
      }
      if (uid == 0) invalidRemoteDraft();
      final scope = _Scope(
        version: 1,
        account: folder.accountId,
        folder: folder.id,
        mailbox: folder.remoteId,
        validity: validity,
      );
      final id = _encode(_Reference(scope: scope, uid: uid).toJson());
      validateRemoteId(id);
      return id;
    } on ImapMailException {
      invalidRemoteDraft();
    }
  }

  /// remote_draft_delete: flag \Deleted and expunge, after
  /// revalidating the reference scope and UIDVALIDITY.
  Future<void> delete(FolderRecord folder, String id) async {
    _validateFolder(folder);
    validateRemoteId(id);
    final reference = _Reference.fromJson(_decode(id));
    if (!reference.scope.matches(folder) || reference.uid == 0) {
      invalidRemoteDraft();
    }
    try {
      final status = await provider.getMailboxStatus(folder.remoteId);
      if (status.uidValidity != reference.scope.validity) {
        invalidRemoteDraft();
      }
      await provider.deleteMessage(folder.remoteId, reference.uid);
    } on ImapMailException {
      invalidRemoteDraft();
    }
  }
}
