/// External credential change detection; port of
/// crates/pebble-mail/src/session/credential_changes.rs (turn 178).
/// Fingerprints of decrypted auth records live in the encrypted
/// profile store under `credential_fingerprints_v1`. A mismatch
/// means the record changed outside this session's account writes
/// (for example in the legacy client, whose invalidation hooks
/// cannot run here), so consented relay watches are invalidated
/// and the foreground pass re-uploads them with fresh credentials.
library;

import 'dart:convert';

import 'credential_store.dart';
import 'store_write.dart';

const credentialFingerprintsKey = 'credential_fingerprints_v1';

/// FNV-1a 64-bit digest (wrapping arithmetic, as in Rust).
int fnv1a64(List<int> bytes) {
  var hash = 0xcbf29ce484222325;
  for (final byte in bytes) {
    hash ^= byte;
    hash = hash * 0x100000001b3;
  }
  return hash;
}

Object? _canonicalize(Object? value) {
  if (value is Map) {
    final keys = [for (final key in value.keys) '$key']..sort();
    return {for (final key in keys) key: _canonicalize(value[key])};
  }
  if (value is List) return [for (final e in value) _canonicalize(e)];
  return value;
}

/// Fingerprint one decrypted auth record: OAuth access tokens
/// rotate on every refresh, which rewrites the record without any
/// credential change, so JSON records are digested with the
/// volatile top-level fields (access_token, expires_at) removed
/// and keys canonicalized (serde_json's sorted map order).
/// Non-JSON records are digested as raw bytes.
int credentialFingerprint(List<int> bytes) {
  try {
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is Map) {
      decoded.remove('access_token');
      decoded.remove('expires_at');
    }
    return fnv1a64(utf8.encode(jsonEncode(_canonicalize(decoded))));
  } catch (_) {
    return fnv1a64(bytes);
  }
}

class CredentialChangeDetector {
  CredentialChangeDetector(this.store, this.creds, {this.onChanged});

  final PebbleStoreWriter store;
  final CredentialStore creds;

  /// Called with the changed account ids when any change is
  /// detected; the session wires this to push-watch invalidation.
  final Future<void> Function(List<String> changedAccountIds)? onChanged;

  Future<Map<String, int>> _loadFingerprints() async {
    final bytes = await creds.loadSecureUserData(credentialFingerprintsKey);
    if (bytes == null) return {};
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map) {
        return {
          for (final entry in decoded.entries)
            if (entry.value is int) '${entry.key}': entry.value as int,
        };
      }
    } catch (_) {
      // Malformed stored value: start over, like Rust's
      // unwrap_or_default.
    }
    return {};
  }

  /// Compare every account's current credential record with the
  /// last recorded fingerprint. First sight establishes the
  /// baseline silently; a record that vanished counts as changed;
  /// fingerprints of deleted accounts are pruned. Returns the
  /// changed account ids in account order.
  Future<List<String>> detectExternalCredentialChanges() async {
    final stored = await _loadFingerprints();
    final accountIds = store.listAccountIds();
    final live = accountIds.toSet();
    final changed = <String>[];
    var dirty = false;
    for (final id in accountIds) {
      final bytes = await creds.loadAccountAuthData(id);
      final current = bytes == null ? null : credentialFingerprint(bytes);
      final known = stored[id];
      if (known != null && current != null && known != current) {
        stored[id] = current;
        changed.add(id);
        dirty = true;
      } else if (known != null && current == null) {
        stored.remove(id);
        changed.add(id);
        dirty = true;
      } else if (known == null && current != null) {
        stored[id] = current;
        dirty = true;
      }
    }
    final before = stored.length;
    stored.removeWhere((id, _) => !live.contains(id));
    if (stored.length != before) dirty = true;
    if (dirty) {
      await creds.storeSecureUserData(
        credentialFingerprintsKey,
        utf8.encode(jsonEncode(stored)),
      );
    }
    if (changed.isNotEmpty) {
      await onChanged?.call(changed);
    }
    return changed;
  }
}
