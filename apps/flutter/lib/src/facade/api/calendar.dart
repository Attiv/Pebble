// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import 'dart:async';
import '../ios_profile_read.dart';

import '../platform_types.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../core/ics.dart' as core_ics;
import '../../core/models.dart' as core_models;
import '../../core/thread.dart' as core_thread;
import '../profile_reads.dart';
import '../api.dart';

Future<MeetingInvitation?> getCachedMeetingInvitationFromProfile({
  required String profileDir,
  required String accountId,
  String? folderId,
  required String messageId,
}) => runProfileRead(profileDir, () async {
  final cached = _cachedInvitation(profileDir, accountId, folderId, messageId);
  if (cached == null) return null;
  final (attachmentId, file) = cached;
  try {
    final invite = core_ics.parseInvite(utf8.decode(file.bytes));
    if (invite == null) return null;
    return _facadeInvite(attachmentId, invite);
  } catch (_) {
    throw 'The local calendar invitation could not be read';
  }
});

Future<AttachmentExport> readCachedCalendarInvitationFromProfile({
  required String profileDir,
  required String accountId,
  String? folderId,
  required String messageId,
}) => runProfileRead(profileDir, () async {
  final cached = _cachedInvitation(profileDir, accountId, folderId, messageId);
  if (cached == null) {
    throw 'No local calendar invitation is available';
  }
  final (_, file) = cached;
  final invite = core_ics.parseInvite(utf8.decode(file.bytes));
  if (invite == null || invite.isCancelled) {
    throw 'The invitation is unreadable or cancelled';
  }
  return AttachmentExport(filename: 'invitation.ics', bytes: file.bytes);
});

/// Only Linux/Windows use a Rust opener; Apple/Android hand original bytes to their native file APIs.
Future<void> openCalendarInvitationOnDesktop({required List<int> bytes}) async {
  try {
    final directory = Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}pebble-calendar-${core_thread.newId()}',
    );
    await directory.create();
    final file = File('${directory.path}${Platform.pathSeparator}invitation.ics');
    await file.writeAsBytes(bytes, flush: true);
    final ProcessResult result;
    if (Platform.isLinux) {
      result = await Process.run('xdg-open', [file.path]);
    } else if (Platform.isWindows) {
      result = await Process.run('cmd', ['/c', 'start', '', file.path]);
    } else {
      throw 'unsupported platform';
    }
    if (result.exitCode != 0) throw 'opener failed';
  } catch (_) {
    throw 'The original invitation is unavailable or no system application accepted it.';
  }
}

class InvitationEventTiming {
  final String? start;
  final String? end;
  final String? duration;

  const InvitationEventTiming({this.start, this.end, this.duration});

  @override
  int get hashCode => start.hashCode ^ end.hashCode ^ duration.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is InvitationEventTiming &&
          runtimeType == other.runtimeType &&
          start == other.start &&
          end == other.end &&
          duration == other.duration;
}

class InvitationTime {
  final PlatformInt64? utcEpoch;
  final String? tzid;
  final String local;
  final bool dateOnly;

  const InvitationTime({
    this.utcEpoch,
    this.tzid,
    required this.local,
    required this.dateOnly,
  });

  @override
  int get hashCode =>
      utcEpoch.hashCode ^ tzid.hashCode ^ local.hashCode ^ dateOnly.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is InvitationTime &&
          runtimeType == other.runtimeType &&
          utcEpoch == other.utcEpoch &&
          tzid == other.tzid &&
          local == other.local &&
          dateOnly == other.dateOnly;
}

class MeetingInvitation {
  final String? attachmentId;
  final String? summary;
  final String? location;
  final String? organizerName;
  final String? organizerEmail;
  final InvitationTime? start;
  final InvitationTime? end;
  final bool allDay;
  final bool cancelled;
  final bool recurring;
  final PlatformInt64? sequence;

  const MeetingInvitation({
    this.attachmentId,
    this.summary,
    this.location,
    this.organizerName,
    this.organizerEmail,
    this.start,
    this.end,
    required this.allDay,
    required this.cancelled,
    required this.recurring,
    this.sequence,
  });

  @override
  int get hashCode =>
      attachmentId.hashCode ^
      summary.hashCode ^
      location.hashCode ^
      organizerName.hashCode ^
      organizerEmail.hashCode ^
      start.hashCode ^
      end.hashCode ^
      allDay.hashCode ^
      cancelled.hashCode ^
      recurring.hashCode ^
      sequence.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MeetingInvitation &&
          runtimeType == other.runtimeType &&
          attachmentId == other.attachmentId &&
          summary == other.summary &&
          location == other.location &&
          organizerName == other.organizerName &&
          organizerEmail == other.organizerEmail &&
          start == other.start &&
          end == other.end &&
          allDay == other.allDay &&
          cancelled == other.cancelled &&
          recurring == other.recurring &&
          sequence == other.sequence;
}

class MeetingInvitationCheck {
  final MeetingInvitation? invitation;
  final List<String> mimeTypes;
  final int calendarParts;
  final List<String> methods;
  final List<InvitationEventTiming> events;
  final bool hasOutlookLink;
  final bool hasTnef;
  final bool incomplete;

  const MeetingInvitationCheck({
    this.invitation,
    required this.mimeTypes,
    required this.calendarParts,
    required this.methods,
    required this.events,
    required this.hasOutlookLink,
    required this.hasTnef,
    required this.incomplete,
  });

  @override
  int get hashCode =>
      invitation.hashCode ^
      mimeTypes.hashCode ^
      calendarParts.hashCode ^
      methods.hashCode ^
      events.hashCode ^
      hasOutlookLink.hashCode ^
      hasTnef.hashCode ^
      incomplete.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MeetingInvitationCheck &&
          runtimeType == other.runtimeType &&
          invitation == other.invitation &&
          mimeTypes == other.mimeTypes &&
          calendarParts == other.calendarParts &&
          methods == other.methods &&
          events == other.events &&
          hasOutlookLink == other.hasOutlookLink &&
          hasTnef == other.hasTnef &&
          incomplete == other.incomplete;
}

(String, AttachmentExport)? _cachedInvitation(
  String profileDir,
  String accountId,
  String? folderId,
  String messageId,
) {
  final writer = openWriterForRead(profileDir);
  try {
    final message = readVisibleMessage(writer, accountId, folderId, messageId);
    if (message == null) return null;
    final List<core_models.MailAttachmentRecord> attachments;
    try {
      attachments = writer.listAttachmentsByMessage(message.id);
    } catch (_) {
      throw 'Invitation attachments are unavailable';
    }
    core_models.MailAttachmentRecord? found;
    for (final attachment in attachments) {
      final mime = attachment.mimeType.toLowerCase();
      if (mime.startsWith('text/calendar') ||
          mime.startsWith('application/ics') ||
          attachment.filename.toLowerCase().endsWith('.ics')) {
        found = attachment;
        break;
      }
    }
    if (found == null) return null;
    if (found.size < 0 || found.size > 2 * 1024 * 1024) {
      throw 'Calendar invitation exceeds the 2 MiB limit';
    }
    if (found.localPath == null) return null;
    final file = readAttachmentBytes(profileDir, writer, message, found.id);
    return (found.id, file);
  } finally {
    writer.close();
  }
}

MeetingInvitation _facadeInvite(String attachmentId, core_ics.CalendarInvite invite) {
  InvitationTime mapTime(core_ics.CalendarTime time) => InvitationTime(
        utcEpoch: time.utcEpoch,
        tzid: time.tzid,
        local: time.local,
        dateOnly: time.dateOnly,
      );
  return MeetingInvitation(
    attachmentId: attachmentId,
    summary: invite.summary,
    location: invite.location,
    organizerName: invite.organizerName,
    organizerEmail: invite.organizerEmail,
    start: invite.start == null ? null : mapTime(invite.start!),
    end: invite.end == null ? null : mapTime(invite.end!),
    allDay: invite.isAllDay,
    cancelled: invite.isCancelled,
    recurring: invite.recurrence != null,
    sequence: invite.sequence,
  );
}
