import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/src/core/ingest_rules.dart';
import 'package:pebble/src/core/kanban.dart';
import 'package:pebble/src/core/models.dart';
import 'package:pebble/src/core/rules.dart';
import 'package:pebble/src/core/store_write.dart';
import 'package:sqlite3/sqlite3.dart';

List<String> splitSchema(String sql) {
  final statements = <String>[];
  final buffer = StringBuffer();
  var inTrigger = false;
  for (final line in sql.split('\n')) {
    if (line.trim().startsWith('--')) continue;
    buffer.writeln(line);
    if (line.contains('CREATE TRIGGER')) inTrigger = true;
    if (inTrigger) {
      if (line.trim() == 'END;') {
        statements.add(buffer.toString());
        buffer.clear();
        inTrigger = false;
      }
    } else if (line.trim().endsWith(';')) {
      statements.add(buffer.toString());
      buffer.clear();
    }
  }
  final rest = buffer.toString().trim();
  if (rest.isNotEmpty) statements.add(rest);
  return statements;
}

MailMessage message({
  String id = 'm1',
  String accountId = 'a1',
  String from = 'newsletter@example.com',
  String subject = 'Weekly Update',
  String body = 'Content',
  bool hasAttachments = false,
  List<EmailAddress> to = const [],
}) {
  return MailMessage(
    id: id,
    accountId: accountId,
    remoteId: 'r-$id',
    subject: subject,
    snippet: '',
    fromAddress: from,
    fromName: '',
    bodyText: body,
    bodyHtmlRaw: '',
    hasAttachments: hasAttachments,
    isRead: false,
    isStarred: false,
    isDraft: false,
    date: 100,
    isDeleted: false,
    createdAt: 1,
    updatedAt: 1,
    toList: to,
  );
}

RuleRecord rule({
  String id = 'rule-1',
  int priority = 1,
  required String conditions,
  required String actions,
  bool enabled = true,
}) {
  return RuleRecord(
    id: id,
    name: id,
    priority: priority,
    conditions: conditions,
    actions: actions,
    isEnabled: enabled,
    createdAt: 0,
    updatedAt: 0,
  );
}

void main() {
  group('rule matcher', () {
    test('contains / not_contains / domain equals (rust matcher tests)', () {
      final msg = message(from: 'alice@company.com', subject: 'Hello World');
      expect(
        evaluateRuleCondition(
          msg,
          const RuleCondition(field: RuleField.from, op: RuleOp.contains, value: 'alice'),
        ),
        isTrue,
      );
      expect(
        evaluateRuleCondition(
          msg,
          const RuleCondition(field: RuleField.subject, op: RuleOp.notContains, value: 'spam'),
        ),
        isTrue,
      );
      expect(
        evaluateRuleCondition(
          msg,
          const RuleCondition(field: RuleField.domain, op: RuleOp.equals, value: 'COMPANY.com'),
        ),
        isTrue,
      );
    });

    test('to: any-match for contains, none-match for not_contains', () {
      final msg = message(to: const [
        EmailAddress(address: 'a@x.com'),
        EmailAddress(address: 'b@y.com'),
      ]);
      expect(
        evaluateRuleCondition(
          msg,
          const RuleCondition(field: RuleField.to, op: RuleOp.contains, value: 'y.com'),
        ),
        isTrue,
      );
      expect(
        evaluateRuleCondition(
          msg,
          const RuleCondition(field: RuleField.to, op: RuleOp.notContains, value: 'y.com'),
        ),
        isFalse,
      );
      expect(
        evaluateRuleCondition(
          msg,
          const RuleCondition(field: RuleField.to, op: RuleOp.notContains, value: 'z.com'),
        ),
        isTrue,
      );
    });

    test('has_attachment compares the parsed boolean', () {
      final msg = message(hasAttachments: true);
      expect(
        evaluateRuleCondition(
          msg,
          const RuleCondition(field: RuleField.hasAttachment, op: RuleOp.equals, value: 'true'),
        ),
        isTrue,
      );
      expect(
        evaluateRuleCondition(
          msg,
          const RuleCondition(field: RuleField.hasAttachment, op: RuleOp.contains, value: 'false'),
        ),
        isFalse,
      );
    });

    test('and / or condition sets', () {
      final msg = message(from: 'newsletter@company.com', subject: 'Weekly Report');
      const fromCond = RuleCondition(field: RuleField.from, op: RuleOp.contains, value: 'newsletter');
      const subjectCond = RuleCondition(field: RuleField.subject, op: RuleOp.contains, value: 'weekly');
      expect(
        evaluateRuleConditions(msg, const RuleConditionSet(isOr: false, conditions: [fromCond, subjectCond])),
        isTrue,
      );
      expect(
        evaluateRuleConditions(msg, const RuleConditionSet(isOr: true, conditions: [fromCond, subjectCond])),
        isTrue,
      );
    });
  });

  group('rule engine', () {
    test('evaluate returns actions of matching rules in priority order', () {
      final engine = RuleEngine.fromRules([
        rule(
          id: 'second',
          priority: 2,
          conditions: '{"operator":"and","conditions":[{"field":"from","op":"contains","value":"newsletter"}]}',
          actions: '[{"type":"MarkRead"}]',
        ),
        rule(
          id: 'first',
          priority: 1,
          conditions: '{"operator":"and","conditions":[{"field":"from","op":"contains","value":"newsletter"}]}',
          actions: '[{"type":"AddLabel","value":"newsletters"}]',
        ),
        rule(
          id: 'disabled',
          priority: 0,
          conditions: '{"operator":"and","conditions":[{"field":"from","op":"contains","value":"newsletter"}]}',
          actions: '[{"type":"Archive"}]',
          enabled: false,
        ),
        rule(
          id: 'broken',
          priority: 0,
          conditions: 'not json',
          actions: '[{"type":"Archive"}]',
        ),
      ]);
      expect(engine.ruleCount, 2);
      final actions = engine.evaluate(message());
      expect(actions, hasLength(2));
      expect(actions[0], isA<RuleAddLabel>());
      expect(actions[1], isA<RuleMarkRead>());
    });
  });

  group('store + ingest', () {
    late Directory dir;
    late String dbPath;
    late PebbleStoreWriter store;

    void insertAccount(String id, String provider) {
      final db = sqlite3.open(dbPath);
      db.execute('PRAGMA busy_timeout = 5000');
      db.execute(
        'INSERT INTO accounts (id, email, display_name, color, provider, '
        'auth_data, sync_state, created_at, updated_at, account_label, '
        'provider_display_name, oauth_subject) VALUES '
        '(?, ?, ?, ?, ?, NULL, NULL, 1, 1, NULL, NULL, NULL)',
        [id, '$id@example.com', 'Name', '', provider],
      );
      db.dispose();
    }

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('pebble_rules');
      dbPath = '${dir.path}/pebble.db';
      final schema = await File('FINAL_SCHEMA.sql').readAsString();
      final db = sqlite3.open(dbPath);
      for (final statement in splitSchema(schema)) {
        db.execute(statement);
      }
      db.execute('PRAGMA user_version = 20');
      db.dispose();
      store = PebbleStoreWriter.open(dbPath);
    });

    tearDown(() async {
      store.close();
      await dir.delete(recursive: true);
    });

    test('rule CRUD round trip ordered by priority', () {
      store.insertRule(rule(id: 'r2', priority: 10, conditions: '{}', actions: '[]'));
      store.insertRule(rule(id: 'r1', priority: 1, conditions: '{}', actions: '[]'));
      expect(store.listRules().map((r) => r.id), ['r1', 'r2']);
      final updated = RuleRecord(
        id: 'r1', name: 'renamed', priority: 1, conditions: '{}', actions: '[]',
        isEnabled: false, createdAt: 0, updatedAt: 5,
      );
      store.updateRule(updated);
      expect(store.listRules().first.isEnabled, isFalse);
      store.deleteRule('r1');
      expect(store.listRules().map((r) => r.id), ['r2']);
    });

    test('labels find-or-create and message labels', () {
      insertAccount('a1', 'pop3');
      store.insertMessage(message(), []);
      store.addLabel('m1', 'news');
      store.addLabel('m1', 'news');
      store.addLabel('m1', 'later');
      expect(store.getMessageLabels('m1').map((l) => l.name), ['later', 'news']);
      expect(store.listLabels().map((l) => l.name), ['later', 'news']);
      store.removeLabel('m1', 'news');
      expect(store.getMessageLabels('m1').map((l) => l.name), ['later']);
    });

    test('kanban move preserves creation time; remove is idempotent', () {
      insertAccount('a1', 'pop3');
      store.insertMessage(message(), []);
      store.upsertKanbanCard(const KanbanCardRecord(
        messageId: 'm1', column: 'todo', position: 5, createdAt: 1, updatedAt: 1,
      ));
      moveToKanban(store, 'm1', 'done', position: -1);
      final cards = store.listKanbanCards();
      expect(cards, hasLength(1));
      expect(cards.single.column, 'done');
      expect(cards.single.position, -1);
      expect(cards.single.createdAt, 1);
      removeFromKanban(store, 'm1');
      removeFromKanban(store, 'm1');
      expect(store.listKanbanCards(), isEmpty);
      expect(() => moveToKanban(store, 'missing', 'todo'), throwsA(anything));
    });

    test('pop3 ingest applies locally; gmail queues; reconciliation exempt', () {
      insertAccount('a1', 'pop3');
      insertAccount('g1', 'gmail');
      store.insertFolder(const FolderRecord(
        id: 'inbox-a', accountId: 'a1', remoteId: 'INBOX', name: 'Inbox', role: 'inbox',
      ));
      store.insertFolder(const FolderRecord(
        id: 'arch-a', accountId: 'a1', remoteId: 'Archive', name: 'Archive', role: 'archive',
      ));
      store.insertMessage(message(), ['inbox-a']);
      store.insertMessage(message(id: 'm2', accountId: 'g1'), []);
      final engine = RuleEngine.fromRules([
        rule(
          conditions: '{"operator":"and","conditions":[{"field":"from","op":"contains","value":"newsletter"}]}',
          actions: '[{"type":"MarkRead"},{"type":"AddLabel","value":"news"}]',
        ),
      ]);
      // POP3: applied locally right away.
      applyIngestRules(store, engine, store.getMessage('m1')!, reconciliation: false);
      expect(store.getMessage('m1')!.isRead, isTrue);
      expect(store.getMessageLabels('m1').map((l) => l.name), ['news']);
      // Gmail: mark-read is queued remotely, label still local.
      applyIngestRules(store, engine, store.getMessage('m2')!, reconciliation: false);
      expect(store.getMessage('m2')!.isRead, isFalse);
      expect(store.getMessageLabels('m2').map((l) => l.name), ['news']);
      final ops = store.listRetryablePendingMailOps(10);
      expect(ops.map((o) => o.opType), ['update_flags']);
      // Reconciliation events never trigger rules.
      store.updateMessageFlags('m1', isRead: false);
      applyIngestRules(store, engine, store.getMessage('m1')!, reconciliation: true);
      expect(store.getMessage('m1')!.isRead, isFalse);
    });
  });
}
