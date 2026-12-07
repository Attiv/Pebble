/// Mail rule engine; port of the pebble-rules crate (types.rs,
/// matcher.rs, lib.rs). The persisted JSON shapes are
/// byte-compatible with the frontend rule-json types: renaming a
/// variant on one side silently drops rules at load on the other.
library;

import 'dart:convert';

import 'models.dart';
import 'store_write.dart';

enum RuleField { from, to, subject, body, hasAttachment, domain }

enum RuleOp { contains, notContains, equals, startsWith, endsWith }

class RuleCondition {
  const RuleCondition({required this.field, required this.op, required this.value});

  final RuleField field;
  final RuleOp op;
  final String value;

  static RuleCondition fromJson(Map<String, dynamic> json) {
    final field = switch (json['field']) {
      'from' => RuleField.from,
      'to' => RuleField.to,
      'subject' => RuleField.subject,
      'body' => RuleField.body,
      'has_attachment' => RuleField.hasAttachment,
      'domain' => RuleField.domain,
      _ => throw const FormatException('Unknown rule field'),
    };
    final op = switch (json['op']) {
      'contains' => RuleOp.contains,
      'not_contains' => RuleOp.notContains,
      'equals' => RuleOp.equals,
      'starts_with' => RuleOp.startsWith,
      'ends_with' => RuleOp.endsWith,
      _ => throw const FormatException('Unknown rule op'),
    };
    final value = json['value'];
    if (value is! String) throw const FormatException('Rule value must be a string');
    return RuleCondition(field: field, op: op, value: value);
  }
}

class RuleConditionSet {
  const RuleConditionSet({required this.isOr, required this.conditions});

  /// LogicalOp: false = And, true = Or.
  final bool isOr;
  final List<RuleCondition> conditions;

  static RuleConditionSet fromJson(Map<String, dynamic> json) {
    final isOr = switch (json['operator']) {
      'and' => false,
      'or' => true,
      _ => throw const FormatException('Unknown rule operator'),
    };
    final raw = json['conditions'];
    if (raw is! List) throw const FormatException('Rule conditions must be a list');
    return RuleConditionSet(
      isOr: isOr,
      conditions: [
        for (final entry in raw)
          if (entry is Map<String, dynamic>)
            RuleCondition.fromJson(entry)
          else
            throw const FormatException('Rule condition must be an object'),
      ],
    );
  }
}

sealed class RuleAction {
  const RuleAction();

  static RuleAction fromJson(Map<String, dynamic> json) {
    final value = json['value'];
    return switch (json['type']) {
      'AddLabel' when value is String => RuleAddLabel(value),
      'MoveToFolder' when value is String => RuleMoveToFolder(value),
      'MarkRead' => const RuleMarkRead(),
      'Archive' => const RuleArchive(),
      'SetKanbanColumn' when value is String &&
              (value == 'todo' || value == 'waiting' || value == 'done') =>
        RuleSetKanbanColumn(value),
      _ => throw const FormatException('Unknown rule action'),
    };
  }
}

class RuleAddLabel extends RuleAction {
  const RuleAddLabel(this.label);
  final String label;
}

class RuleMoveToFolder extends RuleAction {
  const RuleMoveToFolder(this.folderName);
  final String folderName;
}

class RuleMarkRead extends RuleAction {
  const RuleMarkRead();
}

class RuleArchive extends RuleAction {
  const RuleArchive();
}

class RuleSetKanbanColumn extends RuleAction {
  const RuleSetKanbanColumn(this.column);
  final String column;
}

bool _matchOp(String fieldValue, RuleOp op, String value) {
  final fv = fieldValue.toLowerCase();
  final v = value.toLowerCase();
  return switch (op) {
    RuleOp.contains => fv.contains(v),
    RuleOp.notContains => !fv.contains(v),
    RuleOp.equals => fv == v,
    RuleOp.startsWith => fv.startsWith(v),
    RuleOp.endsWith => fv.endsWith(v),
  };
}

/// evaluate_condition (matcher.rs). The To field matches when ANY
/// recipient matches, except NotContains which requires that NO
/// recipient contains the value; HasAttachment ignores the op and
/// compares against the boolean parsed from the value.
bool evaluateRuleCondition(MailMessage message, RuleCondition condition) {
  switch (condition.field) {
    case RuleField.from:
      return _matchOp(message.fromAddress, condition.op, condition.value);
    case RuleField.to:
      if (condition.op == RuleOp.notContains) {
        return message.toList
            .every((a) => _matchOp(a.address, condition.op, condition.value));
      }
      return message.toList
          .any((a) => _matchOp(a.address, condition.op, condition.value));
    case RuleField.subject:
      return _matchOp(message.subject, condition.op, condition.value);
    case RuleField.body:
      return _matchOp(message.bodyText, condition.op, condition.value);
    case RuleField.hasAttachment:
      final expected = condition.value.toLowerCase() == 'true';
      return message.hasAttachments == expected;
    case RuleField.domain:
      final parts = message.fromAddress.split('@');
      final domain = parts.length > 1 ? parts[1] : '';
      return _matchOp(domain, condition.op, condition.value);
  }
}

bool evaluateRuleConditions(MailMessage message, RuleConditionSet set) {
  if (set.isOr) {
    return set.conditions.any((c) => evaluateRuleCondition(message, c));
  }
  return set.conditions.every((c) => evaluateRuleCondition(message, c));
}

/// RuleEngine: enabled rules with parseable conditions/actions,
/// in priority order (stable, like Rust's sort_by_key).
class RuleEngine {
  RuleEngine._(this._rules);

  final List<(RuleConditionSet, List<RuleAction>)> _rules;

  factory RuleEngine.fromRules(List<RuleRecord> rules) {
    final parsed = <(int, int, RuleConditionSet, List<RuleAction>)>[];
    var index = 0;
    for (final rule in rules) {
      final order = index++;
      if (!rule.isEnabled) continue;
      try {
        final conditionsRaw = jsonDecode(rule.conditions);
        final actionsRaw = jsonDecode(rule.actions);
        if (conditionsRaw is! Map<String, dynamic> || actionsRaw is! List) {
          continue;
        }
        final conditions = RuleConditionSet.fromJson(conditionsRaw);
        final actions = <RuleAction>[
          for (final entry in actionsRaw)
            if (entry is Map<String, dynamic>)
              RuleAction.fromJson(entry)
            else
              throw const FormatException('Rule action must be an object'),
        ];
        parsed.add((rule.priority, order, conditions, actions));
      } catch (_) {
        // Unparseable rules are skipped, as in Rust.
        continue;
      }
    }
    parsed.sort((a, b) {
      final byPriority = a.$1.compareTo(b.$1);
      return byPriority != 0 ? byPriority : a.$2.compareTo(b.$2);
    });
    return RuleEngine._([
      for (final entry in parsed) (entry.$3, entry.$4),
    ]);
  }

  int get ruleCount => _rules.length;

  /// All actions of all matching rules, in rule order.
  List<RuleAction> evaluate(MailMessage message) {
    final actions = <RuleAction>[];
    for (final (conditions, ruleActions) in _rules) {
      if (evaluateRuleConditions(message, conditions)) {
        actions.addAll(ruleActions);
      }
    }
    return actions;
  }
}
