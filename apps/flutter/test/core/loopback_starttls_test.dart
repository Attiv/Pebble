import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/imap_provider.dart';
import 'package:pebble/src/core/pop3_provider.dart';
import 'package:pebble/src/core/smtp.dart';

// Optional protocol probe. No certificate is added to system trust;
// only this test process uses the fixture CA. Never contacts a remote host.
void main() {
  final ca = Platform.environment['PEBBLE_TEST_CA'];
  final smtp = int.tryParse(
    Platform.environment['PEBBLE_TEST_STARTTLS_SMTP'] ?? '',
  );
  final pop = int.tryParse(Platform.environment['PEBBLE_TEST_STLS_POP'] ?? '');
  setUpAll(() {
    if (ca != null) SecurityContext.defaultContext.setTrustedCertificates(ca);
  });
  test('SMTP STARTTLS authenticates with a validated TLS session', () async {
    await SmtpSender(
      SmtpConfig(
        host: '127.0.0.1',
        port: smtp!,
        username: 'imap@example.invalid',
        password: 'synthetic-mail-only',
        security: ImapSecurity.startTls,
      ),
    ).testConnection().timeout(const Duration(seconds: 12));
  }, skip: ca == null || smtp == null);
  test('POP3 STLS retrieves a synthetic message over validated TLS', () async {
    final (_, messages) =
        await Pop3Provider(
              Pop3Config(
                host: '127.0.0.1',
                port: pop!,
                username: 'pop3@example.invalid',
                password: 'synthetic-mail-only',
                security: Pop3Security.startTls,
              ),
            )
            .listAndRetrieveSelected((all) => all.take(1).toList())
            .timeout(const Duration(seconds: 12));
    expect(messages, isNotEmpty);
  }, skip: ca == null || pop == null);
}
