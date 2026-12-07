/// Durable pending-mail replay engine; port of
/// crates/pebble-mail/src/pending.rs. The store half lives in
/// store_write.dart (pending_ops.rs). The host (session layer) owns
/// provider dispatch and local commits; this engine owns batching,
/// in-progress persistence before dispatch, and outcome
/// classification.
library;

import 'dart:convert';

import 'models.dart';
import 'store_write.dart';

const workerBatchLimit = 20;

/// A validation failure in a pending-op receipt or identity check
/// (PebbleError::Validation).
class PendingValidationError implements Exception {
  PendingValidationError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The provider does not support this operation at all
/// (PebbleError::UnsupportedProvider): the op is completed, not
/// retried.
class UnsupportedProviderError implements Exception {
  UnsupportedProviderError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Classification of a replay failure (ReplayPendingMailOpError).
sealed class ReplayPendingMailOpError implements Exception {
  ReplayPendingMailOpError(this.error);
  final Object error;
  @override
  String toString() => error.toString();
}

class ReplayRetryable extends ReplayPendingMailOpError {
  ReplayRetryable(super.error);
}

class ReplayOutcomeUnknown extends ReplayPendingMailOpError {
  ReplayOutcomeUnknown(super.error);
}

class ReplaySenderBlocked extends ReplayPendingMailOpError {
  ReplaySenderBlocked(super.error);
}

/// queue_pending_mail_op: wrap the provider payload in the standard
/// envelope and insert it durably.
String queuePendingMailOp(
  PebbleStoreWriter store,
  MailMessage message,
  String opType,
  Object? payload,
) {
  final envelope = jsonEncode({
    'provider_account_id': message.accountId,
    'remote_id': message.remoteId,
    'op': opType,
    'payload': payload,
  });
  return store.insertPendingMailOp(
    message.accountId,
    message.id,
    opType,
    envelope,
  );
}

Map<String, dynamic> _receiptEnvelope(PendingMailOp op, String errorMessage) {
  final Object? decoded;
  try {
    decoded = jsonDecode(op.payloadJson);
  } catch (_) {
    throw PendingValidationError(errorMessage);
  }
  if (decoded is! Map<String, dynamic>) {
    throw PendingValidationError(errorMessage);
  }
  return decoded;
}

/// pending_move_remote_id: a durable move receipt is independent of
/// its still-pending local folder commit.
String? pendingMoveRemoteId(PendingMailOp op) {
  final envelope = _receiptEnvelope(op, 'Invalid pending move receipt');
  if (envelope['remote_succeeded'] != true) return null;
  final moved = envelope['moved_remote_id'];
  if (moved == null) return null;
  if (moved is String && moved.trim().isNotEmpty) return moved;
  throw PendingValidationError('Invalid pending move identity');
}

/// pending_remote_succeeded.
bool pendingRemoteSucceeded(PendingMailOp op) {
  final envelope = _receiptEnvelope(op, 'Invalid pending remote receipt');
  final value = envelope['remote_succeeded'];
  if (value == null) return false;
  if (value is bool) return value;
  throw PendingValidationError('Invalid pending remote receipt');
}

String sendOutcomeUnknownMessage(Object error) =>
    'Remote send outcome is unknown: $error. Check Sent before '
    'dismissing or sending again.';

/// is_permanent_error: only an unsupported provider completes the op.
bool isPermanentPendingError(Object error) =>
    error is UnsupportedProviderError;

/// classify_remote_send_receipt_write: a failed receipt write is
/// never retryable — the remote send may already have happened.
void classifyRemoteSendReceiptWrite(Object? error) {
  if (error != null) throw ReplayOutcomeUnknown(error);
}

/// classify_remote_send_call: a network failure from the send call
/// itself means the outcome is unknown; anything else is retryable.
ReplayPendingMailOpError classifyRemoteSendError(
  Object error, {
  required bool isNetwork,
}) => isNetwork ? ReplayOutcomeUnknown(error) : ReplayRetryable(error);

/// replay_prepared_send: refuse to send when the queued message
/// belongs to a different mailbox than the verified sender identity.
Future<void> replayPreparedSend({
  required String outgoingFromAddress,
  required String verifiedFromAddress,
  required Future<void> Function() send,
  required bool Function(Object error) isNetworkError,
}) async {
  if (outgoingFromAddress.toLowerCase() != verifiedFromAddress.toLowerCase()) {
    throw ReplaySenderBlocked(
      PendingValidationError(
        'The queued message belongs to a different mailbox. Review it '
        'and compose a new message if needed.',
      ),
    );
  }
  try {
    await send();
  } catch (e) {
    throw classifyRemoteSendError(e, isNetwork: isNetworkError(e));
  }
}

class PendingMailOpsPass {
  PendingMailOpsPass({this.completed = 0, this.changed = false});

  int completed;
  bool changed;

  @override
  bool operator ==(Object other) =>
      other is PendingMailOpsPass &&
      other.completed == completed &&
      other.changed == changed;

  @override
  int get hashCode => Object.hash(completed, changed);

  @override
  String toString() =>
      'PendingMailOpsPass(completed: $completed, changed: $changed)';
}

enum _Outcome { ok, retryable, permanent, outcomeUnknown, senderBlocked }

/// process_pending_mail_ops: run one bounded batch, persisting the
/// in-progress status before each dispatch. A failure to persist any
/// state transition aborts the batch (the error propagates), exactly
/// like the Rust engine — startup recovery then resolves whatever
/// was left in progress.
Future<PendingMailOpsPass> processPendingMailOps(
  PebbleStoreWriter store,
  Future<void> Function(PendingMailOp op) replay,
) {
  final ops = store.listRetryablePendingMailOps(workerBatchLimit);
  return processPendingMailOpsBatch(store, ops, replay);
}

/// process_pending_mail_ops_batch: the same engine over a caller-
/// supplied op list (the session collects candidates per op type).
Future<PendingMailOpsPass> processPendingMailOpsBatch(
  PebbleStoreWriter store,
  List<PendingMailOp> ops,
  Future<void> Function(PendingMailOp op) replay,
) async {
  final pass = PendingMailOpsPass();
  for (final op in ops) {
    store.markPendingMailOpInProgress(op.id);
    pass.changed = true;

    var outcome = _Outcome.ok;
    Object? failure;
    try {
      await replay(op);
    } on ReplayOutcomeUnknown catch (e) {
      outcome = _Outcome.outcomeUnknown;
      failure = e.error;
    } on ReplaySenderBlocked catch (e) {
      outcome = _Outcome.senderBlocked;
      failure = e.error;
    } on ReplayRetryable catch (e) {
      outcome = isPermanentPendingError(e.error)
          ? _Outcome.permanent
          : _Outcome.retryable;
      failure = e.error;
    } catch (e) {
      outcome = isPermanentPendingError(e) ? _Outcome.permanent : _Outcome.retryable;
      failure = e;
    }

    switch (outcome) {
      case _Outcome.ok:
      case _Outcome.permanent:
        store.markPendingMailOpDone(op.id);
        pass.completed += 1;
      case _Outcome.outcomeUnknown:
        store.markPendingMailOpOutcomeUnknown(
          op.id,
          sendOutcomeUnknownMessage(failure!),
        );
      case _Outcome.senderBlocked:
        store.markPendingMailOpStopped(
          op.id,
          'Sender identity requires attention; no message was sent. $failure',
        );
      case _Outcome.retryable:
        store.markPendingMailOpFailed(op.id, failure.toString());
    }
  }
  return pass;
}
