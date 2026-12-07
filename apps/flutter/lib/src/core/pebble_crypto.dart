import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Byte-compatible Dart port of crates/pebble-crypto (aes.rs + lib.rs).
///
/// Formats (see CRYPTO_FORMAT.md):
/// - legacy: nonce(12) || ciphertext || tag(16), AES-256-GCM, no AAD.
/// - v1 envelope: "PEBBLE\0\x01" || nonce(12) || ciphertext || tag(16),
///   with GCM AAD = envelope header || context AAD, where the context AAD is
///   "pebble.crypto.context.v1\0" || u64be(len) || purpose || u64be(len) ||
///   record id.
/// Once the envelope magic is present, any authentication failure is final:
/// decryption must never fall back to the legacy path.
class PebbleCrypto {
  PebbleCrypto._(this._dek);

  factory PebbleCrypto.fromKeyHex(String hex) {
    final key = _decodeHex(hex.trim());
    if (key.length != 32) {
      throw ArgumentError('DEK must be 32 bytes, got ${key.length}');
    }
    return PebbleCrypto._(key);
  }

  final Uint8List _dek;

  static final AesGcm _cipher = AesGcm.with256bits();
  static const List<int> _envelopeHeader = [
    0x50, 0x45, 0x42, 0x42, 0x4c, 0x45, 0x00, 0x01, // "PEBBLE\0\x01"
  ];
  static const List<int> _envelopeMagic = [
    0x50, 0x45, 0x42, 0x42, 0x4c, 0x45, 0x00, // "PEBBLE\0"
  ];
  static final List<int> _contextDomain = utf8.encode('pebble.crypto.context.v1\u0000');

  static Uint8List _decodeHex(String hex) {
    if (hex.length.isOdd) {
      throw ArgumentError('hex string must have even length');
    }
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  static bool _startsWith(List<int> data, List<int> prefix) {
    if (data.length < prefix.length) return false;
    for (var i = 0; i < prefix.length; i++) {
      if (data[i] != prefix[i]) return false;
    }
    return true;
  }

  static Uint8List contextAad(String purpose, String recordId) {
    final purposeBytes = utf8.encode(purpose);
    final recordBytes = utf8.encode(recordId);
    final builder = BytesBuilder()
      ..add(_contextDomain)
      ..add(_u64be(purposeBytes.length))
      ..add(purposeBytes)
      ..add(_u64be(recordBytes.length))
      ..add(recordBytes);
    return builder.toBytes();
  }

  static Uint8List _u64be(int value) {
    final data = ByteData(8)..setUint64(0, value, Endian.big);
    return data.buffer.asUint8List();
  }

  SecretKey get _secretKey => SecretKey(_dek);

  /// AES-256-GCM encrypt with an explicit nonce (used by tests; production
  /// callers use [encryptFor], which draws a random nonce).
  Future<Uint8List> encryptWithNonce(
    List<int> plaintext,
    List<int> nonce, {
    List<int>? aad,
  }) async {
    final box = await _cipher.encrypt(
      plaintext,
      secretKey: _secretKey,
      nonce: nonce,
      aad: aad ?? const [],
    );
    final builder = BytesBuilder()
      ..add(box.nonce)
      ..add(box.cipherText)
      ..add(box.mac.bytes);
    return builder.toBytes();
  }

  Future<Uint8List> _decryptRaw(List<int> data, List<int> aad) async {
    if (data.length < 12 + 16) {
      throw StateError('Ciphertext too short');
    }
    final nonce = data.sublist(0, 12);
    final body = data.sublist(12);
    final cipherText = body.sublist(0, body.length - 16);
    final mac = Mac(body.sublist(body.length - 16));
    final clear = await _cipher.decrypt(
      SecretBox(cipherText, nonce: nonce, mac: mac),
      secretKey: _secretKey,
      aad: aad,
    );
    return Uint8List.fromList(clear);
  }

  /// Plain (legacy-format) encryption: nonce || ciphertext || tag, no AAD.
  Future<Uint8List> encrypt(List<int> plaintext) async {
    final nonce = _cipher.newNonce();
    return encryptWithNonce(plaintext, nonce);
  }

  /// Plain (legacy-format) decryption.
  Future<Uint8List> decrypt(List<int> data) => _decryptRaw(data, const []);

  /// Encrypt a value bound to one storage purpose and record identity,
  /// producing the v1 envelope format.
  Future<Uint8List> encryptFor(
    String purpose,
    String recordId,
    List<int> plaintext,
  ) async {
    final aad = BytesBuilder()
      ..add(_envelopeHeader)
      ..add(contextAad(purpose, recordId));
    final nonce = _cipher.newNonce();
    final encrypted = await encryptWithNonce(plaintext, nonce, aad: aad.toBytes());
    final builder = BytesBuilder()
      ..add(_envelopeHeader)
      ..add(encrypted);
    return builder.toBytes();
  }

  /// Decrypt a v1 envelope or a legacy unscoped ciphertext.
  /// Returns the plaintext and whether the value is legacy and should be
  /// re-encrypted (compare-and-swap upgrade happens in the storage layer).
  Future<({Uint8List plaintext, bool needsMigration})> decryptFor(
    String purpose,
    String recordId,
    List<int> data,
  ) async {
    if (_startsWith(data, _envelopeMagic)) {
      if (data.length < 8) {
        throw StateError('Truncated ciphertext envelope header');
      }
      final version = data[7];
      if (version != 1) {
        throw StateError('Unsupported ciphertext envelope version: $version');
      }
      final aad = BytesBuilder()
        ..add(_envelopeHeader)
        ..add(contextAad(purpose, recordId));
      final plaintext = await _decryptRaw(data.sublist(8), aad.toBytes());
      return (plaintext: plaintext, needsMigration: false);
    }
    final plaintext = await decrypt(data);
    return (plaintext: plaintext, needsMigration: true);
  }

  static bool ciphertextNeedsMigration(List<int> data) =>
      !_startsWith(data, _envelopeMagic);

  // --- Raw-AAD envelopes with an explicit key (aes.rs
  // encrypt_enveloped/decrypt_enveloped; used by passphrase
  // encryption, where the AAD is a fixed domain string rather
  // than a storage context).

  static Future<Uint8List> _encryptWithKey(
    Uint8List key,
    List<int> plaintext,
    List<int> aad,
  ) async {
    final cipher = AesGcm.with256bits();
    final nonce = cipher.newNonce();
    final box = await cipher.encrypt(
      plaintext,
      secretKey: SecretKey(key),
      nonce: nonce,
      aad: aad,
    );
    final builder = BytesBuilder()
      ..add(box.nonce)
      ..add(box.cipherText)
      ..add(box.mac.bytes);
    return builder.toBytes();
  }

  static Future<Uint8List> _decryptWithKey(
    Uint8List key,
    List<int> data,
    List<int> aad,
  ) async {
    if (data.length < 12 + 16) {
      throw StateError('Ciphertext too short');
    }
    final cipher = AesGcm.with256bits();
    final nonce = data.sublist(0, 12);
    final body = data.sublist(12);
    final cipherText = body.sublist(0, body.length - 16);
    final mac = Mac(body.sublist(body.length - 16));
    final clear = await cipher.decrypt(
      SecretBox(cipherText, nonce: nonce, mac: mac),
      secretKey: SecretKey(key),
      aad: aad,
    );
    return Uint8List.fromList(clear);
  }

  /// encrypt_enveloped: v1 envelope whose GCM AAD is the
  /// envelope header followed by [aad] verbatim.
  static Future<Uint8List> encryptEnvelopedWithKey(
    Uint8List key,
    List<int> plaintext,
    List<int> aad,
  ) async {
    final fullAad = BytesBuilder()
      ..add(_envelopeHeader)
      ..add(aad);
    final encrypted =
        await _encryptWithKey(key, plaintext, fullAad.toBytes());
    final builder = BytesBuilder()
      ..add(_envelopeHeader)
      ..add(encrypted);
    return builder.toBytes();
  }

  /// decrypt_enveloped: envelope failures are final; a legacy
  /// (magic-less) ciphertext decrypts with no AAD.
  static Future<({Uint8List plaintext, bool needsMigration})>
      decryptEnvelopedWithKey(
    Uint8List key,
    List<int> data,
    List<int> aad,
  ) async {
    if (_startsWith(data, _envelopeMagic)) {
      if (data.length < 8) {
        throw StateError('Truncated ciphertext envelope header');
      }
      final version = data[7];
      if (version != 1) {
        throw StateError('Unsupported ciphertext envelope version: $version');
      }
      final fullAad = BytesBuilder()
        ..add(_envelopeHeader)
        ..add(aad);
      final plaintext =
          await _decryptWithKey(key, data.sublist(8), fullAad.toBytes());
      return (plaintext: plaintext, needsMigration: false);
    }
    final plaintext = await _decryptWithKey(key, data, const []);
    return (plaintext: plaintext, needsMigration: true);
  }
}
