import 'dart:io';

import 'attachment_export.dart';
import 'rust_api.dart';

Future<bool> handoffCalendarInvitation(
  AttachmentExport invitation, {
  required bool Function() isCurrent,
}) async {
  if (invitation.filename != 'invitation.ics' ||
      invitation.bytes.isEmpty ||
      invitation.bytes.length > 2 * 1024 * 1024) {
    throw StateError('Calendar invitation is unavailable');
  }
  if (!isCurrent()) return false;
  if (Platform.isWindows || Platform.isLinux) {
    await openCalendarInvitationOnDesktop(bytes: invitation.bytes);
    return isCurrent();
  }
  final payload = {'filename': invitation.filename, 'bytes': invitation.bytes};
  if (Platform.isAndroid) {
    final token = await attachmentExportChannel.invokeMethod<String>(
      'prepareAttachmentShare',
      payload,
    );
    if (token == null) return false;
    return await attachmentExportChannel.invokeMethod<bool>(
          'finishCalendarInvitation',
          {'token': token, 'present': isCurrent()},
        ) ??
        false;
  }
  if (Platform.isIOS || Platform.isMacOS) {
    return await attachmentExportChannel.invokeMethod<bool>(
          'openCalendarInvitation',
          payload,
        ) ??
        false;
  }
  throw UnsupportedError('Calendar handoff is unavailable');
}
