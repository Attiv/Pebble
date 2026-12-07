/// Meeting-invite card model, handoff validation/staging and
/// the scoped invitation session face; ports of
/// crates/pebble-mail/src/calendar.rs and
/// crates/pebble-mail/src/session/calendar.rs.
///
/// Deviation: the Rust reader fetches the original message
/// bytes over IMAP; enough_mail cannot return unparsed bytes,
/// so the Dart face fetches the parsed message and runs the
/// same payload/diagnostic extraction over its parts.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:enough_mail/enough_mail.dart';

import 'connector.dart';
import 'flags.dart';
import 'ics.dart';
import 'imap_provider.dart';
import 'invitation.dart' as inv;
import 'raw_message.dart';
import 'store_write.dart';
import 'thread.dart';

const maxCalendarBytes = 2 * 1024 * 1024;

class InviteTime {
  const InviteTime({
    required this.utcEpoch,
    required this.tzid,
    required this.local,
    required this.dateOnly,
  });

  factory InviteTime.fromCalendarTime(CalendarTime time) => InviteTime(
        utcEpoch: time.utcEpoch,
        tzid: time.tzid,
        local: time.local,
        dateOnly: time.dateOnly,
      );

  final int? utcEpoch;
  final String? tzid;
  final String local;
  final bool dateOnly;

  Map<String, dynamic> toJson() => {
        'utc_epoch': utcEpoch,
        'tzid': tzid,
        'local': local,
        'date_only': dateOnly,
      };
}

class MeetingInvite {
  const MeetingInvite({
    required this.attachmentId,
    required this.summary,
    required this.location,
    required this.organizerName,
    required this.organizerEmail,
    required this.start,
    required this.end,
    required this.allDay,
    required this.cancelled,
    required this.recurring,
    required this.sequence,
  });

  factory MeetingInvite.fromInvite(String? attachmentId, CalendarInvite invite) =>
      MeetingInvite(
        attachmentId: attachmentId,
        summary: invite.summary,
        location: invite.location,
        organizerName: invite.organizerName,
        organizerEmail: invite.organizerEmail,
        start: invite.start == null
            ? null
            : InviteTime.fromCalendarTime(invite.start!),
        end: invite.end == null
            ? null
            : InviteTime.fromCalendarTime(invite.end!),
        allDay: invite.isAllDay,
        cancelled: invite.isCancelled,
        recurring: invite.recurrence != null,
        sequence: invite.sequence,
      );

  final String? attachmentId;
  final String? summary;
  final String? location;
  final String? organizerName;
  final String? organizerEmail;
  final InviteTime? start;
  final InviteTime? end;
  final bool allDay;
  final bool cancelled;
  final bool recurring;
  final int? sequence;
}

MeetingInvite? parseMeetingInvite(String? attachmentId, List<int> bytes) {
  if (bytes.length > maxCalendarBytes) {
    throw MailValidationError('Calendar invitation exceeds 2 MiB');
  }
  final invite = parseInvite(utf8.decode(bytes, allowMalformed: true));
  if (invite == null) return null;
  return MeetingInvite.fromInvite(attachmentId, invite);
}

void validateCalendarHandoff(List<int> bytes) {
  final invite = parseMeetingInvite(null, bytes);
  if (invite == null) {
    throw MailValidationError('No readable calendar event found');
  }
  if (invite.cancelled) {
    throw MailValidationError('The invitation has been cancelled');
  }
}

/// Stage original bytes privately in the temp directory;
/// callers retain the file until the receiving application
/// can read it.
Future<File> stageInvitation(List<int> bytes) async {
  validateCalendarHandoff(bytes);
  final path =
      '${Directory.systemTemp.path}/pebble-invite-${newId()}.ics';
  final file = File(path);
  try {
    await file.writeAsBytes(bytes, flush: true);
    if (!Platform.isWindows) {
      await Process.run('chmod', ['600', path]);
    }
  } catch (_) {
    try {
      await file.delete();
    } catch (_) {}
    throw StateError('Could not stage calendar invitation');
  }
  return file;
}

class OriginalInvitation {
  const OriginalInvitation({required this.invitation, required this.diagnostic});

  final MeetingInvite? invitation;
  final inv.InvitationDiagnostic diagnostic;
}

class CalendarService {
  CalendarService({required this.store, required this.connector});

  final PebbleStoreWriter store;
  final PebbleMailConnector connector;

  Future<MimeMessage> _readOriginalImapMessage(
    MessageWriteScope scope,
  ) async {
    final (message, folder, provider) =
        resolveMessageWriteScope(store, scope);
    if (provider != 'imap' || folder.remoteId.startsWith('__local_')) {
      throw MailValidationError(
          'Original invitation checks require a remote IMAP mailbox');
    }
    final uid = int.tryParse(message.remoteId);
    if (uid == null || uid <= 0) {
      throw MailValidationError('Invalid IMAP message target');
    }
    final providerInstance =
        await connector.connectImap(scope.accountId) as ImapProvider;
    try {
      final fetched =
          await providerInstance.fetchDraftFull(folder.remoteId, uid);
      if (fetched == null) {
        throw StateError('IMAP message fetch failed');
      }
      // Re-resolve so a message deleted mid-fetch is not used.
      resolveMessageWriteScope(store, scope);
      return fetched.$2;
    } finally {
      await connector.releaseImap(providerInstance);
    }
  }

  Future<OriginalInvitation> inspectMeetingInvitation(
    MessageWriteScope scope,
  ) async {
    final (message, _, _) = resolveMessageWriteScope(store, scope);
    final mime = await _readOriginalImapMessage(scope);
    final diagnostic =
        inv.inspectMeetingInvitation(mime, message.messageIdHeader);
    final payload = inv.calendarPayload(mime, message.messageIdHeader);
    final invite = payload == null
        ? null
        : parseMeetingInvite(null, utf8.encode(payload));
    return OriginalInvitation(invitation: invite, diagnostic: diagnostic);
  }

  Future<Uint8List> calendarInvitationFile(MessageWriteScope scope) async {
    final (message, _, _) = resolveMessageWriteScope(store, scope);
    final mime = await _readOriginalImapMessage(scope);
    final payload = inv.calendarPayload(mime, message.messageIdHeader);
    if (payload == null) {
      throw MailValidationError('This message has no calendar invitation');
    }
    final bytes = utf8.encode(payload);
    validateCalendarHandoff(bytes);
    return bytes;
  }
}
