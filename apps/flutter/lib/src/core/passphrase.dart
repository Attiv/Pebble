/// Passphrase encryption for backup secrets; port of
/// crates/pebble-crypto/src/passphrase.rs. PBKDF2-HMAC-SHA256
/// (210,000 iterations, 16-byte salt) derives the AES-256-GCM
/// key; the ciphertext is the v1 envelope with the fixed AAD
/// "pebble.backup.secrets.v1".
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'pebble_crypto.dart';
import 'raw_message.dart';

const backupSecretAad = 'pebble.backup.secrets.v1';
const passphraseIterations = 210000;
const _saltSize = 16;

class PassphraseEncryptedBlob {
  const PassphraseEncryptedBlob({
    required this.algorithm,
    required this.kdf,
    required this.iterations,
    required this.saltHex,
    required this.ciphertextHex,
  });

  final String algorithm;
  final String kdf;
  final int iterations;
  final String saltHex;
  final String ciphertextHex;

  Map<String, dynamic> toJson() => {
        'algorithm': algorithm,
        'kdf': kdf,
        'iterations': iterations,
        'salt_hex': saltHex,
        'ciphertext_hex': ciphertextHex,
      };

  static PassphraseEncryptedBlob fromJson(Map<String, dynamic> json) =>
      PassphraseEncryptedBlob(
        algorithm: json['algorithm'] as String,
        kdf: json['kdf'] as String,
        iterations: (json['iterations'] as num).toInt(),
        saltHex: json['salt_hex'] as String,
        ciphertextHex: json['ciphertext_hex'] as String,
      );
}

String _hexEncode(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List _hexDecode(String hex) {
  try {
    if (hex.length.isOdd) throw const FormatException('odd length');
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  } catch (error) {
    throw MailValidationError('Invalid backup secret hex: $error');
  }
}

void _validatePassphrase(String passphrase) {
  if (passphrase.trim().isEmpty) {
    throw MailValidationError('Backup encryption passphrase is required');
  }
}

Future<Uint8List> _deriveKey(
  String passphrase,
  List<int> salt,
  int iterations,
) async {
  if (iterations <= 0) {
    throw MailValidationError(
        'Backup secret KDF iterations must be greater than zero');
  }
  final pbkdf2 = Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: iterations,
    bits: 256,
  );
  final key = await pbkdf2.deriveKey(
    secretKey: SecretKey(utf8.encode(passphrase)),
    nonce: salt,
  );
  return Uint8List.fromList(await key.extractBytes());
}

Future<PassphraseEncryptedBlob> encryptWithPassphrase(
  List<int> plaintext,
  String passphrase,
) async {
  _validatePassphrase(passphrase);
  final random = Random.secure();
  final salt = Uint8List.fromList(
    List.generate(_saltSize, (_) => random.nextInt(256)),
  );
  final key = await _deriveKey(passphrase, salt, passphraseIterations);
  final ciphertext = await PebbleCrypto.encryptEnvelopedWithKey(
    key,
    plaintext,
    utf8.encode(backupSecretAad),
  );
  return PassphraseEncryptedBlob(
    algorithm: 'aes-256-gcm',
    kdf: 'pbkdf2-hmac-sha256',
    iterations: passphraseIterations,
    saltHex: _hexEncode(salt),
    ciphertextHex: _hexEncode(ciphertext),
  );
}

Future<Uint8List> decryptWithPassphrase(
  PassphraseEncryptedBlob blob,
  String passphrase,
) async {
  _validatePassphrase(passphrase);
  if (blob.algorithm != 'aes-256-gcm') {
    throw MailValidationError(
        'Unsupported backup secret encryption algorithm: ${blob.algorithm}');
  }
  if (blob.kdf != 'pbkdf2-hmac-sha256') {
    throw MailValidationError('Unsupported backup secret KDF: ${blob.kdf}');
  }
  if (blob.iterations != passphraseIterations) {
    throw MailValidationError(
        'Unsupported backup secret KDF iterations: ${blob.iterations}');
  }
  final salt = _hexDecode(blob.saltHex);
  if (salt.length != _saltSize) {
    throw MailValidationError(
        'Invalid backup secret salt length: expected $_saltSize bytes, got ${salt.length}');
  }
  final ciphertext = _hexDecode(blob.ciphertextHex);
  if (ciphertext.length < 12 + 16) {
    throw MailValidationError('Invalid backup secret ciphertext length');
  }
  final key = await _deriveKey(passphrase, salt, blob.iterations);
  final result = await PebbleCrypto.decryptEnvelopedWithKey(
    key,
    ciphertext,
    utf8.encode(backupSecretAad),
  );
  return result.plaintext;
}
