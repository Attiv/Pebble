import 'dart:convert';
import 'dart:io';

import 'package:enough_mail/enough_mail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/calendar.dart';
import 'package:pebble/src/core/ics.dart';
import 'package:pebble/src/core/invitation.dart' as invitation;
import 'package:pebble/src/core/raw_message.dart';

const outlookInvite = 'BEGIN:VCALENDAR\r\n'
    'METHOD:REQUEST\r\n'
    'PRODID:Microsoft Exchange Server 2010\r\n'
    'VERSION:2.0\r\n'
    'BEGIN:VTIMEZONE\r\n'
    'TZID:China Standard Time\r\n'
    'END:VTIMEZONE\r\n'
    'BEGIN:VEVENT\r\n'
    'ORGANIZER;CN=Wang Lei:mailto:lk_wang@simplifiedtec.com\r\n'
    'ATTENDEE;ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION:mailto:vitta@example.com\r\n'
    'UID:040000008200E00074C5B7101A82E00800000000\r\n'
    'SUMMARY:Quarterly review\\, EMEA\r\n'
    'DTSTART;TZID=China Standard Time:20261102T140000\r\n'
    'DTEND;TZID=China Standard Time:20261102T153000\r\n'
    'LOCATION:Room 3B\\; 3rd floor\r\n'
    'SEQUENCE:0\r\n'
    'STATUS:CONFIRMED\r\n'
    'END:VEVENT\r\n'
    'END:VCALENDAR\r\n';

MimeMessage mime(String raw) => MimeMessage.parseFromData(utf8.encode(raw));

void main() {
  test('ics parser reads the fields an invitation card shows', () {
    final invite = parseInvite(outlookInvite)!;
    expect(invite.method, 'REQUEST');
    expect(invite.summary, 'Quarterly review, EMEA');
    expect(invite.location, 'Room 3B; 3rd floor');
    expect(invite.organizerName, 'Wang Lei');
    expect(invite.organizerEmail, 'lk_wang@simplifiedtec.com');
    expect(invite.status, 'CONFIRMED');
    expect(invite.isCancelled, isFalse);
    expect(invite.start!.local, '2026-11-02T14:00:00');
    expect(invite.start!.tzid, 'China Standard Time');
    expect(invite.start!.utcEpoch, isNull);
    expect(invite.end!.local, '2026-11-02T15:30:00');
  });

  test('ics parser converts UTC, all-day and cancelled forms', () {
    final utc = parseInvite(
        'BEGIN:VCALENDAR\nBEGIN:VEVENT\nDTSTART:20261028T060000Z\nDTEND:20261028T070000Z\nEND:VEVENT\nEND:VCALENDAR\n')!;
    expect(utc.start!.utcEpoch, 1793167200);
    final allDay = parseInvite(
        'BEGIN:VCALENDAR\nBEGIN:VEVENT\nSUMMARY:Company holiday\nDTSTART;VALUE=DATE:20261225\nEND:VEVENT\nEND:VCALENDAR\n')!;
    expect(allDay.isAllDay, isTrue);
    expect(allDay.start!.local, '2026-12-25');
    final cancelled = parseInvite(
        'BEGIN:VCALENDAR\nMETHOD:CANCEL\nBEGIN:VEVENT\nSUMMARY:X\nDTSTART:20261102T140000Z\nEND:VEVENT\nEND:VCALENDAR\n')!;
    expect(cancelled.isCancelled, isTrue);
    expect(parseInvite('BEGIN:VCALENDAR\nVERSION:2.0\nEND:VCALENDAR\n'),
        isNull);
    expect(parseInvite('not a calendar at all'), isNull);
  });

  test('invitation payload preserves the event and checks identity', () {
    const ics = 'BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:meeting-123@example.com\r\nSUMMARY:Review\r\nDTSTART;TZID=Singapore Standard Time:20261104T100000\r\nDTEND;TZID=Singapore Standard Time:20261104T110000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n';
    final raw =
        'Message-ID: <mail-123@example.com>\r\nContent-Type: text/calendar; charset=utf-8\r\n\r\n$ics';
    final payload =
        invitation.calendarPayload(mime(raw), '<mail-123@example.com>');
    expect(payload, ics);
    expect(parseInvite(payload!)!.start!.local, '2026-11-04T10:00:00');
    expect(
      () => invitation.calendarPayload(mime(raw), '<other@example.com>'),
      throwsA(isA<MailValidationError>()),
    );
    final html = mime(
        'Content-Type: text/html\r\n\r\n<a href="https://outlook.office365.com/owa/">Open Outlook</a>');
    expect(invitation.calendarPayload(html, null), isNull);
    final diagnostic = invitation.inspectMeetingInvitation(html, null);
    expect(diagnostic.hasOutlookLink, isTrue);
    expect(diagnostic.calendarParts, 0);
  });

  test('invitation inspection decodes base64 ics attachments', () {
    const raw = 'Content-Type: application/octet-stream; name=invite.ics\r\n'
        'Content-Disposition: attachment; filename=invite.ics\r\n'
        'Content-Transfer-Encoding: base64\r\n\r\n'
        'QkVHSU46VkNBTEVOREFSDQpCRUdJTjpWRVZFTlQNCkRUU1RBUlQ6MjAyNjExMDNUMDYwMDAwWg0KRU5EOlZFVkVOVA0KRU5EOlZDQUxFTkRBUg0K';
    final diagnostic = invitation.inspectMeetingInvitation(mime(raw), null);
    expect(diagnostic.calendarParts, 1);
    expect(diagnostic.events.single.start, 'DTSTART:20261103T060000Z');
    expect(diagnostic.incomplete, isFalse);
  });

  test('invitation inspection flags tnef and incomplete calendars', () {
    final tnef = invitation.inspectMeetingInvitation(
        mime('Content-Type: application/ms-tnef\r\n\r\nopaque'), null);
    expect(tnef.hasTnef, isTrue);
    expect(tnef.incomplete, isTrue);
    final broken = invitation.inspectMeetingInvitation(
        mime('Content-Type: text/calendar\r\n\r\nBEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nDTSTART:20261103T060000Z'),
        null);
    expect(broken.incomplete, isTrue);
  });

  test('calendar handoff validates, stages and rejects cancels', () async {
    final bytes = utf8.encode(
        'BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:fixture@example.invalid\r\nDTSTART;TZID=Singapore Standard Time:20261202T100000\r\nRRULE:FREQ=WEEKLY;COUNT=4\r\nSUMMARY:Review\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n');
    final invite = parseMeetingInvite('attachment', bytes)!;
    expect(invite.attachmentId, 'attachment');
    expect(invite.start!.tzid, 'Singapore Standard Time');
    expect(invite.recurring, isTrue);
    final file = await stageInvitation(bytes);
    expect(await file.readAsBytes(), bytes);
    if (!Platform.isWindows) {
      final stat = await FileStat.stat(file.path);
      expect(stat.mode & 0x1ff, 0x180);
    }
    await file.delete();
    final cancelled = utf8.encode(utf8
        .decode(bytes)
        .replaceAll('METHOD:REQUEST', 'METHOD:CANCEL'));
    expect(() => validateCalendarHandoff(cancelled),
        throwsA(isA<MailValidationError>()));
    expect(() => validateCalendarHandoff(utf8.encode('not a calendar')),
        throwsA(isA<MailValidationError>()));
    expect(
      () => parseMeetingInvite(null, List.filled(maxCalendarBytes + 1, 0x20)),
      throwsA(isA<MailValidationError>()),
    );
  });
}
