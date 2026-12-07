import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';

import 'document_files.dart';

const maximumLegacyBoardNotesBytes = 1024 * 1024;
const maximumImportedBoardNoteBytes = 64 * 1024;

String parseLegacyBoardNote(Uint8List bytes, String messageId) {
  if (bytes.length > maximumLegacyBoardNotesBytes) {
    throw const FormatException('The legacy notes file exceeds 1 MiB');
  }
  final value = jsonDecode(utf8.decode(bytes));
  if (value is! Map<String, dynamic>) {
    throw const FormatException('Choose a legacy message-ID to note map');
  }
  final notes = value.containsKey('kanban_context_notes')
      ? value['kanban_context_notes']
      : value;
  if (notes is! Map<String, dynamic>) {
    throw const FormatException(
      'Choose a legacy note map or Pebble settings backup',
    );
  }
  final note = notes[messageId];
  if (note is! String ||
      note.isEmpty ||
      utf8.encode(note).length > maximumImportedBoardNoteBytes) {
    throw const FormatException(
      'This message needs a non-empty note up to 64 KiB',
    );
  }
  return note;
}

Future<String?> readLegacyBoardNote(String messageId) async {
  final selected = await pickDocument(
    maximumBytes: maximumLegacyBoardNotesBytes,
    types: const [
      XTypeGroup(
        label: 'Legacy board notes JSON',
        extensions: ['json'],
        mimeTypes: ['application/json'],
        uniformTypeIdentifiers: ['public.json'],
      ),
    ],
  );
  return selected == null
      ? null
      : parseLegacyBoardNote(selected.bytes, messageId);
}
