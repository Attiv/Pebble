/// Encrypted credential storage; port of
/// crates/pebble-crypto/src/storage.rs. Legacy (context-free)
/// ciphertext is upgraded to the v1 envelope on read via
/// compare-and-swap, so a concurrent writer is never clobbered.
library;

import 'dart:typed_data';

import 'pebble_crypto.dart';
import 'store_write.dart';

class CredentialStore {
  CredentialStore(this.store, this.crypto);

  final PebbleStoreWriter store;
  final PebbleCrypto crypto;

  static const String accountAuthDataPurpose = 'accounts.auth_data';
  static const String secureUserDataPurpose = 'secure_user_data.value';

  Future<Uint8List?> loadAccountAuthData(String accountId) async {
    final raw = store.getAuthDataCiphertext(accountId);
    if (raw == null) return null;
    final result = await crypto.decryptFor(accountAuthDataPurpose, accountId, raw);
    if (result.needsMigration) {
      final upgraded = await crypto.encryptFor(
        accountAuthDataPurpose,
        accountId,
        result.plaintext,
      );
      store.compareAndSwapAuthData(accountId, raw, upgraded);
    }
    return result.plaintext;
  }

  Future<void> storeAccountAuthData(String accountId, List<int> plaintext) async {
    final encrypted = await crypto.encryptFor(
      accountAuthDataPurpose,
      accountId,
      plaintext,
    );
    store.setAuthDataCiphertext(accountId, encrypted);
  }

  Future<Uint8List?> loadSecureUserData(String key) async {
    final raw = store.getSecureUserDataCiphertext(key);
    if (raw == null) return null;
    final result = await crypto.decryptFor(secureUserDataPurpose, key, raw);
    if (result.needsMigration) {
      final upgraded = await crypto.encryptFor(
        secureUserDataPurpose,
        key,
        result.plaintext,
      );
      store.compareAndSwapSecureUserData(key, raw, upgraded);
    }
    return result.plaintext;
  }

  Future<void> storeSecureUserData(String key, List<int> plaintext) async {
    final encrypted = await crypto.encryptFor(secureUserDataPurpose, key, plaintext);
    store.setSecureUserDataCiphertext(key, encrypted);
  }

  void deleteSecureUserData(String key) => store.deleteSecureUserData(key);
}
