import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/imap_remote_drafts.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/raw_message.dart';

// The full page/snapshot flows need a live (or scripted) IMAP
// server; these tests pin the validation surface: every malformed
// folder, cursor or reference collapses to the same opaque
// MailValidationError, and an unconnected provider does the same.
void main() {
  final provider = ImapProvider(const ImapConfig(
    host: 'imap.example.com',
    port: 993,
    username: 'user',
    password: 'secret',
  ));
  final drafts = ImapRemoteDrafts(provider);

  FolderRecord folder({String role = 'drafts', String remoteId = 'Drafts'}) =>
      FolderRecord(
        id: 'folder-1',
        accountId: 'account-1',
        remoteId: remoteId,
        name: 'Drafts',
        role: role,
      );

  group('imap remote draft validation', () {
    test('page rejects a non-drafts folder before connecting', () async {
      await expectLater(
        drafts.page(folder(role: 'inbox'), null),
        throwsA(isA<MailValidationError>()),
      );
    });

    test('page rejects a garbage cursor', () async {
      await expectLater(
        drafts.page(folder(), 'not a cursor!'),
        throwsA(isA<MailValidationError>()),
      );
    });

    test('page on an unconnected provider collapses to invalid', () async {
      await expectLater(
        drafts.page(folder(), null),
        throwsA(isA<MailValidationError>()),
      );
    });

    test('snapshot rejects a malformed reference', () async {
      await expectLater(
        drafts.snapshot(folder(), '%%%'),
        throwsA(isA<MailValidationError>()),
      );
    });

    test('create rejects empty mime', () async {
      await expectLater(
        drafts.create(folder(), Uint8List(0)),
        throwsA(isA<MailValidationError>()),
      );
    });

    test('delete rejects a reference with a foreign scope', () async {
      await expectLater(
        drafts.delete(folder(remoteId: 'Other'), 'AAAA'),
        throwsA(isA<MailValidationError>()),
      );
    });
  });
}
