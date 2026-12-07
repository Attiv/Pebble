/// Profile settings surface; port of
/// crates/pebble-mail/src/session/settings.rs. Deviations:
/// update_global_proxy in Rust stops all sync workers first; the
/// Dart sync runtime is not wired yet, so callers pass
/// [onBeforeProxyChange] when they have workers to stop.
library;

import 'dart:convert';

import 'credential_store.dart';
import 'network_proxy.dart';
import 'raw_message.dart';
import 'rules.dart';
import 'store_write.dart';
import 'thread.dart';

class ProfileSettings {
  const ProfileSettings({
    required this.proxy,
    required this.rules,
    required this.trustedSenders,
    required this.pending,
    required this.pendingSummary,
  });

  final HttpProxyConfig? proxy;
  final List<RuleRecord> rules;
  final List<TrustedSenderRecord> trustedSenders;
  final List<PendingMailOp> pending;
  final PendingMailOpsSummary pendingSummary;
}

class ProfileSettingsService {
  ProfileSettingsService(this.store, this.creds);

  final PebbleStoreWriter store;
  final CredentialStore creds;

  Future<ProfileSettings> profileSettings() async {
    return ProfileSettings(
      proxy: await getGlobalProxy(creds),
      rules: store.listRules(),
      trustedSenders: store.listTrustedSenders(),
      pending: store.listActivePendingMailOps(limit: 500),
      pendingSummary: store.pendingMailOpsSummary(),
    );
  }

  Future<void> updateGlobalProxy(
    String? host,
    int? port, {
    Future<void> Function()? onBeforeProxyChange,
  }) async {
    final proxy = proxyConfigFromParts(host, port, 'Global proxy');
    await onBeforeProxyChange?.call();
    await setGlobalProxy(creds, proxy);
  }

  /// save_mail_rule: [expected] is the rule being edited (its id
  /// and created_at are kept, and it must still match the stored
  /// row exactly), or null to create a new rule.
  RuleRecord saveMailRule({
    RuleRecord? expected,
    required String name,
    required int priority,
    required String conditions,
    required String actions,
    required bool isEnabled,
  }) {
    if (name.trim().isEmpty ||
        name.runes.length > 512 ||
        name.runes.any((r) => r < 0x20 || r == 0x7f) ||
        conditions.length > 65536 ||
        actions.length > 65536) {
      throw MailValidationError('Invalid rule name or size');
    }
    final RuleConditionSet parsedConditions;
    try {
      parsedConditions = RuleConditionSet.fromJson(_decodeObject(conditions));
    } catch (_) {
      throw MailValidationError('Invalid rule conditions');
    }
    final List<RuleAction> parsedActions;
    try {
      parsedActions = [
        for (final entry in _decodeList(actions)) RuleAction.fromJson(entry),
      ];
    } catch (_) {
      throw MailValidationError('Invalid rule actions');
    }
    if (parsedConditions.conditions.isEmpty ||
        parsedConditions.conditions.length > 100 ||
        parsedActions.isEmpty ||
        parsedActions.length > 100 ||
        parsedConditions.conditions.any((c) => c.value.length > 4096)) {
      throw MailValidationError('A rule needs bounded conditions and actions');
    }
    final needsFolders = parsedActions.any((a) => a is RuleMoveToFolder);
    final availableFolders = <String>{};
    if (needsFolders) {
      for (final accountId in store.listAccountIds()) {
        for (final folder in store.listFoldersFull(accountId)) {
          availableFolders.add(folder.id);
        }
      }
    }
    for (final action in parsedActions) {
      if (action is RuleAddLabel) {
        final label = action.label;
        if (label.trim().isEmpty ||
            label.runes.length > 128 ||
            label.runes.any((r) => r < 0x20 || r == 0x7f)) {
          throw MailValidationError('Invalid rule label');
        }
      } else if (action is RuleMoveToFolder) {
        if (!availableFolders.contains(action.folderName)) {
          throw MailValidationError('The rule folder is unavailable');
        }
      }
    }
    final now = PebbleStoreWriter.nowSeconds();
    final rule = RuleRecord(
      id: expected?.id ?? newId(),
      name: name.trim(),
      priority: priority,
      conditions: conditions,
      actions: actions,
      isEnabled: isEnabled,
      createdAt: expected?.createdAt ?? now,
      updatedAt: now,
    );
    if (expected != null) {
      _requireCurrentRule(expected);
      store.updateRule(rule);
    } else {
      store.insertRule(rule);
    }
    return rule;
  }

  void deleteMailRule(RuleRecord expected) {
    _requireCurrentRule(expected);
    store.deleteRule(expected.id);
  }

  void _requireCurrentRule(RuleRecord expected) {
    RuleRecord? current;
    for (final rule in store.listRules()) {
      if (rule.id == expected.id) {
        current = rule;
        break;
      }
    }
    final matches = current != null &&
        current.name == expected.name &&
        current.priority == expected.priority &&
        current.conditions == expected.conditions &&
        current.actions == expected.actions &&
        current.isEnabled == expected.isEnabled &&
        current.createdAt == expected.createdAt &&
        current.updatedAt == expected.updatedAt;
    if (!matches) {
      throw MailValidationError('The rule changed. Reload before editing');
    }
  }

  int dismissFailedOperations({String? accountId}) {
    if (accountId != null && store.getAccountRecord(accountId) == null) {
      throw MailValidationError('The mailbox is unavailable');
    }
    return store.dismissFailedPendingMailOps(accountId: accountId);
  }
}

Map<String, dynamic> _decodeObject(String json) {
  final decoded = _decode(json);
  if (decoded is Map<String, dynamic>) return decoded;
  throw const FormatException('expected a JSON object');
}

List<Map<String, dynamic>> _decodeList(String json) {
  final decoded = _decode(json);
  if (decoded is List) {
    return [
      for (final entry in decoded)
        if (entry is Map<String, dynamic>)
          entry
        else
          throw const FormatException('expected JSON objects'),
    ];
  }
  throw const FormatException('expected a JSON list');
}

Object? _decode(String json) => jsonDecode(json);
