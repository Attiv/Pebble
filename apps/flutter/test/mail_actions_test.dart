import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/rust_api.dart';

class FakeSyncWorker implements MailSyncWorker {
  FakeSyncWorker({this.drain});
  final Completer<void>? drain;
  final events = StreamController<MailSyncEvent>();
  final stopped = Completer<void>();
  var stopRequests = 0;
  var disposals = 0;

  @override
  void requestStop() {
    if (stopRequests++ > 0) return;
    void finish() {
      events.add(const MailSyncEvent(phase: MailSyncPhase.stopped));
      unawaited(events.close());
      stopped.complete();
    }

    if (drain == null) {
      finish();
    } else {
      unawaited(drain!.future.then((_) => finish()));
    }
  }

  @override
  void dispose() => disposals++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeWritableProfile implements WritableMailProfile {
  var suspensions = 0;
  var resumptions = 0;
  var failResume = false;
  Completer<void>? pendingSuspension;

  @override
  Future<void> suspendProfileEditing() async {
    suspensions++;
    await pendingSuspension?.future;
  }

  @override
  Future<void> resumeProfileEditing() async {
    resumptions++;
    if (failResume) throw StateError('fixture busy writer');
  }

  @override
  Future<int> recoverMobileForeground() async => 0;

  @override
  Future<int> wakeDueSnoozes() async => 0;
  BoardCardPosition? storedBoardPosition = const BoardCardPosition(
    column: BoardColumn.todo,
    position: 5,
  );
  final positionReads = <(String, String?, String)>[];
  final positionWrites = <(String, String?, String, BoardColumn, int, int)>[];
  Completer<BoardCardPosition?>? pendingPositionRead;
  Completer<void>? pendingPositionWrite;
  var failPositionRead = false;
  var failPositionWrite = false;

  @override
  Future<BoardCardPosition?> getKanbanCardPosition({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    positionReads.add((accountId, folderId, messageId));
    if (failPositionRead) throw StateError('/private/position/SECRET');
    return pendingPositionRead == null
        ? storedBoardPosition
        : await pendingPositionRead!.future;
  }

  @override
  Future<void> updateKanbanPosition({
    required String accountId,
    String? folderId,
    required String messageId,
    required BoardCardPosition expected,
    required int position,
  }) async {
    positionWrites.add((
      accountId,
      folderId,
      messageId,
      expected.column,
      expected.position,
      position,
    ));
    if (failPositionWrite) throw StateError('/private/position/SECRET');
    await pendingPositionWrite?.future;
    final current = storedBoardPosition;
    if (current == null ||
        current.column != expected.column ||
        current.position != expected.position) {
      throw StateError('/private/position/STALE');
    }
    storedBoardPosition = BoardCardPosition(
      column: expected.column,
      position: position,
    );
  }

  final conditionalBoardMoves =
      <(String, String?, String, BoardColumn, int, BoardColumn)>[];
  Completer<void>? pendingConditionalMove;
  var failConditionalMove = false;

  @override
  Future<void> moveExistingKanbanCard({
    required String accountId,
    String? folderId,
    required String messageId,
    required BoardCardPosition expected,
    required BoardColumn column,
  }) async {
    conditionalBoardMoves.add((
      accountId,
      folderId,
      messageId,
      expected.column,
      expected.position,
      column,
    ));
    await pendingConditionalMove?.future;
    final saved = storedBoardPosition;
    if (failConditionalMove ||
        saved == null ||
        saved.column != expected.column ||
        saved.position != expected.position ||
        column == expected.column) {
      throw StateError('/private/board/STALE-SECRET');
    }
    storedBoardPosition = BoardCardPosition(column: column, position: 0);
  }

  final noteReads = <(String, String?, String)>[];
  final noteWrites = <(String, String?, String, String)>[];
  String? boardNote = 'Saved note';
  var failNoteLoad = false;
  var failNoteSave = false;
  Completer<String?>? pendingNoteLoad;
  Completer<void>? pendingNoteSave;

  @override
  Future<String?> getKanbanContextNote({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    noteReads.add((accountId, folderId, messageId));
    if (failNoteLoad) throw StateError('/private/notes/SECRET');
    return pendingNoteLoad == null ? boardNote : await pendingNoteLoad!.future;
  }

  @override
  Future<void> setKanbanContextNote({
    required String accountId,
    String? folderId,
    required String messageId,
    required String note,
  }) async {
    noteWrites.add((accountId, folderId, messageId, note));
    if (failNoteSave) throw StateError('/private/notes/SECRET');
    await pendingNoteSave?.future;
    boardNote = note.isEmpty ? null : note;
  }

  final boardCalls = <(String, String?, String, BoardColumn?)>[];
  final boardPositions = <int?>[];
  Completer<void>? pendingBoard;
  var failBoard = false;

  @override
  Future<void> moveToKanban({
    required String accountId,
    String? folderId,
    required String messageId,
    required BoardColumn column,
    int? position,
  }) async {
    boardCalls.add((accountId, folderId, messageId, column));
    boardPositions.add(position);
    if (failBoard) throw StateError('/private/board/SECRET');
    await pendingBoard?.future;
  }

  @override
  Future<void> removeFromKanban({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    boardCalls.add((accountId, folderId, messageId, null));
    if (failBoard) throw StateError('/private/board/SECRET');
    await pendingBoard?.future;
  }

  final proxyReads = <String>[];
  final proxyWrites = <(String, AccountProxyPolicy, String?, int?)>[];
  Completer<AccountProxyPreferences>? pendingProxyRead;
  Completer<void>? pendingProxyWrite;
  String? proxyAccountId;

  @override
  Future<AccountProxyPreferences> getAccountProxySetting({
    required String accountId,
  }) async {
    proxyReads.add(accountId);
    return pendingProxyRead?.future ??
        Future.value(
          AccountProxyPreferences(
            accountId: proxyAccountId ?? accountId,
            policy: AccountProxyPolicy.inherit,
          ),
        );
  }

  @override
  Future<void> updateAccountProxySetting({
    required String accountId,
    required AccountProxyPolicy policy,
    String? host,
    int? port,
  }) async {
    proxyWrites.add((accountId, policy, host, port));
    await pendingProxyWrite?.future;
  }

  var disposals = 0;
  var writes = 0;
  var retries = 0;
  final calls = <(String, String?, String)>[];
  Completer<MailFlagUpdate>? pendingWrite;
  Completer<MailArchiveUpdate>? pendingArchive;
  var retryChanged = false;
  final archiveCalls = <(String, String?, String)>[];
  final moveCalls = <(String, String?, String, String)>[];
  Completer<MailLifecycleUpdate>? pendingMove;
  Completer<AccountSummary>? pendingNames;
  final nameCalls = <(String, String, String)>[];
  final manualAccountCalls = <ManualAccountRequest>[];
  Completer<AccountSummary>? pendingManualAccount;
  AccountSummary? manualAccountResult;
  final connectionCalls = <String>[];
  Completer<void>? pendingConnection;
  Completer<void>? pendingDraft;
  final draftCalls = <DraftConnectionSettings>[];
  final smtpDraftCalls = <DraftConnectionSettings>[];
  final passwordCalls = <(String, ManualPasswordSlot)>[];
  final syncCalls = <String>[];
  var completeSync = true;
  StreamController<MailboxSyncEvent>? syncEvents;
  final workerStarts = <(String, int)>[];
  final workers = <FakeSyncWorker>[];
  final failedWorkerStarts = <String>{};
  final triggeredWorkers = <MailSyncWorker>[];
  Completer<int>? pendingWorkerTrigger;
  var failWorkerTrigger = false;
  final networkWorkers = <MailSyncWorker>[];
  Completer<void>? pendingNetwork;
  var failNetwork = false;
  final focusWorkers = <MailSyncWorker>[];
  Completer<void>? pendingFocus;
  var failFocus = false;

  @override
  Future<void> networkOnline({required MailSyncWorker worker}) async {
    networkWorkers.add(worker);
    if (failNetwork) throw StateError('PRIVATE_NETWORK_ERROR');
    if (pendingNetwork != null) await pendingNetwork!.future;
  }

  @override
  Future<void> windowFocus({required MailSyncWorker worker}) async {
    focusWorkers.add(worker);
    if (failFocus) throw StateError('PRIVATE_FOCUS_ERROR');
    if (pendingFocus != null) await pendingFocus!.future;
  }

  Completer<MailSyncWorker>? pendingWorkerStart;
  Completer<void>? workerDrain;
  var completeWorkerPasses = true;

  @override
  Future<int> triggerSync({required MailSyncWorker worker}) async {
    triggeredWorkers.add(worker);
    if (failWorkerTrigger) throw StateError('PRIVATE_TRIGGER_ERROR');
    return pendingWorkerTrigger?.future ?? 42;
  }

  Completer<void>? pendingPassword;

  @override
  Future<MailSyncWorker> startSync({
    required String accountId,
    required int pollIntervalSecs,
  }) async {
    workerStarts.add((accountId, pollIntervalSecs));
    if (failedWorkerStarts.contains(accountId)) {
      throw StateError('PRIVATE_ACCOUNT_ERROR');
    }
    if (pendingWorkerStart != null) return pendingWorkerStart!.future;
    final worker = FakeSyncWorker(drain: workerDrain);
    workers.add(worker);
    return worker;
  }

  @override
  Future<void> stopSync({required MailSyncWorker worker}) async {
    final fake = worker as FakeSyncWorker;
    fake.requestStop();
    await fake.stopped.future;
  }

  @override
  Stream<MailSyncEvent> runSync({required MailSyncWorker worker}) async* {
    yield const MailSyncEvent(phase: MailSyncPhase.preparing);
    if (completeWorkerPasses) {
      yield const MailSyncEvent(
        phase: MailSyncPhase.completed,
        unreadCount: 42,
      );
    }
    yield* (worker as FakeSyncWorker).events.stream;
  }

  @override
  Stream<MailboxSyncEvent> syncAccountOnce({required String accountId}) async* {
    syncCalls.add(accountId);
    if (syncEvents case final events?) {
      yield* events.stream;
      return;
    }
    yield const MailboxSyncEvent(phase: MailboxSyncPhase.preparing);
    if (!completeSync) return;
    yield const MailboxSyncEvent(
      phase: MailboxSyncPhase.completed,
      unreadCount: 42,
    );
  }

  @override
  Future<void> replaceManualPassword({
    required String accountId,
    required ManualPasswordSlot slot,
    required String password,
  }) async {
    passwordCalls.add((accountId, slot));
    await pendingPassword?.future;
  }

  @override
  Future<void> testDraftIncomingConnection({
    required DraftIncomingProtocol protocol,
    required DraftConnectionSettings request,
  }) async {
    draftCalls.add(request);
    await pendingDraft?.future;
  }

  @override
  Future<void> testDraftSmtpConnection({
    required DraftConnectionSettings request,
  }) async {
    smtpDraftCalls.add(request);
    await pendingDraft?.future;
  }

  @override
  Future<void> testAccountConnection({required String accountId}) async {
    connectionCalls.add(accountId);
    await pendingConnection?.future;
  }

  @override
  Future<AccountSummary> updateAccountNames({
    required String accountId,
    required String displayName,
    required String accountLabel,
  }) async {
    nameCalls.add((accountId, displayName, accountLabel));
    return pendingNames?.future ??
        Future.value(
          AccountSummary(
            id: accountId,
            email: 'work@example.invalid',
            displayName: displayName,
            provider: 'gmail',
            accountLabel: accountLabel,
          ),
        );
  }

  @override
  Future<AccountSummary> addManualAccount({
    required ManualAccountRequest request,
  }) async {
    manualAccountCalls.add(request);
    return pendingManualAccount?.future ??
        Future.value(
          manualAccountResult ??
              AccountSummary(
                id: 'created',
                email: request.email,
                displayName: request.displayName,
                provider: request.protocol.name,
                accountLabel: request.accountLabel,
              ),
        );
  }

  @override
  Future<MailLifecycleUpdate> moveToFolder({
    required String accountId,
    String? folderId,
    required String messageId,
    required String targetFolderId,
  }) {
    moveCalls.add((accountId, folderId, messageId, targetFolderId));
    return pendingMove?.future ??
        Future.value(const MailLifecycleUpdate(queued: false, unreadCount: 3));
  }

  @override
  void dispose() => disposals++;

  @override
  Future<MailRetryUpdate> retryMessageFlags() async {
    retries++;
    return MailRetryUpdate(
      changed: retryChanged,
      unreadCount: 3,
      pendingCount: 2,
      failedCount: 1,
    );
  }

  @override
  Future<MailFlagUpdate> updateMessageFlags({
    required String accountId,
    String? folderId,
    required String messageId,
    bool? isRead,
    bool? isStarred,
  }) async {
    writes++;
    calls.add((accountId, folderId, messageId));
    return pendingWrite?.future ??
        Future.value(
          MailFlagUpdate(
            isRead: isRead ?? false,
            isStarred: isStarred ?? false,
            queued: false,
            unreadCount: 3,
          ),
        );
  }

  @override
  Future<MailArchiveUpdate> archiveOrRestoreMessage({
    required String accountId,
    String? folderId,
    required String messageId,
  }) async {
    archiveCalls.add((accountId, folderId, messageId));
    return pendingArchive?.future ??
        Future.value(const MailArchiveUpdate(queued: false, unreadCount: 3));
  }

  @override
  Future<MailLifecycleUpdate> deleteMessage({
    required String accountId,
    String? folderId,
    required String messageId,
  }) => Future.value(const MailLifecycleUpdate(queued: false, unreadCount: 3));

  @override
  Future<MailLifecycleUpdate> restoreMessage({
    required String accountId,
    String? folderId,
    required String messageId,
  }) => Future.value(const MailLifecycleUpdate(queued: false, unreadCount: 3));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const channel = MethodChannel('pebble/test-mail-editing');
  late List<String> nativeCalls;
  late List<int> nativeBadges;

  setUp(() {
    nativeCalls = [];
    nativeBadges = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          nativeCalls.add(call.method);
          if (call.method == 'setUnreadCount') {
            nativeBadges.add(call.arguments as int);
          }
          return call.method == 'authorizeProfileEditing' ? true : null;
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets(
    'account authorization rejects a changed directory before native permission or writer creation',
    (tester) async {
      var opens = 0;
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/other',
        openProfile: ({required profileDir}) async {
          opens++;
          return FakeWritableProfile();
        },
      );
      await expectLater(
        actions.authorize(expectedDirectory: '/fixture/original'),
        throwsStateError,
      );
      expect(opens, 0);
      expect(nativeCalls, isEmpty);
      expect(actions.authorized, isFalse);
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'connection checks require the original authorized profile and retain a retiring writer',
    (tester) async {
      final profile = FakeWritableProfile();
      var directory = '/fixture/work';
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => directory,
        openProfile: ({required profileDir}) async => profile,
      );
      Future<void> check() => actions.testAccountConnection(
        profileDirectory: '/fixture/work',
        accountId: 'work',
      );
      await expectLater(check(), throwsStateError);
      expect(profile.connectionCalls, isEmpty);
      await actions.authorize();
      await tester.pump();
      profile.pendingConnection = Completer<void>();
      final checking = check();
      await tester.pump();
      expect(profile.connectionCalls, ['work']);
      actions.close();
      expect(profile.disposals, 0);
      await expectLater(actions.authorize(), throwsStateError);
      profile.pendingConnection!.complete();
      await checking;
      await tester.pump();
      expect(profile.disposals, 1);
      await actions.authorize();
      await tester.pump();
      directory = '/fixture/other';
      await expectLater(check(), throwsStateError);
      expect(actions.authorized, isFalse);
      expect(profile.connectionCalls, ['work']);
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets('one-shot sync uses the original writer and updates the badge', (
    tester,
  ) async {
    final profile = FakeWritableProfile();
    final actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => '/fixture/work',
      openProfile: ({required profileDir}) async => profile,
    );
    Future<void> sync(String directory) =>
        actions.syncAccount(profileDirectory: directory, accountId: 'work');
    await expectLater(sync('/fixture/work'), throwsStateError);
    await actions.authorize();
    await expectLater(sync('/fixture/stale'), throwsStateError);
    await tester.pump();
    expect(profile.syncCalls, isEmpty);
    await actions.authorize();
    await tester.pump();
    nativeCalls.clear();
    var updates = 0;
    actions.addListener(() => updates++);
    final progress = <MailboxSyncPhase>[];
    await actions.syncAccount(
      profileDirectory: '/fixture/work',
      accountId: 'work',
      onProgress: (event) => progress.add(event.phase),
    );
    await tester.pump();
    expect(profile.syncCalls, ['work']);
    expect(progress, [MailboxSyncPhase.preparing]);
    expect(nativeCalls, contains('setUnreadCount'));
    expect(updates, greaterThan(0));
    profile.completeSync = false;
    nativeCalls.clear();
    nativeBadges.clear();
    await expectLater(sync('/fixture/work'), throwsStateError);
    await tester.pump();
    expect(nativeBadges, isNot(contains(42)));
    actions.dispose();
    await tester.pump();
  });

  testWidgets(
    'sync progress retains the writer until a revoked stream closes',
    (tester) async {
      final events = StreamController<MailboxSyncEvent>();
      final profile = FakeWritableProfile()..syncEvents = events;
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      nativeCalls.clear();
      nativeBadges.clear();
      final progress = <MailboxSyncPhase>[];
      final syncing = actions.syncAccount(
        profileDirectory: '/fixture/work',
        accountId: 'work',
        onProgress: (event) => progress.add(event.phase),
      );
      final outcome = expectLater(syncing, throwsStateError);
      await tester.pump();
      events.add(const MailboxSyncEvent(phase: MailboxSyncPhase.fetching));
      await tester.pump();
      expect(progress, [MailboxSyncPhase.fetching]);
      actions.close();
      expect(profile.disposals, 0);
      expect(nativeCalls, isNot(contains('releaseProfileEditing')));
      await expectLater(actions.authorize(), throwsStateError);
      events.add(
        const MailboxSyncEvent(
          phase: MailboxSyncPhase.processing,
          processed: 10,
        ),
      );
      events.add(
        const MailboxSyncEvent(
          phase: MailboxSyncPhase.completed,
          unreadCount: 42,
        ),
      );
      await tester.pump();
      expect(profile.disposals, 0);
      await events.close();
      await outcome;
      await tester.pump();
      expect(progress, [MailboxSyncPhase.fetching]);
      expect(profile.disposals, 1);
      expect(nativeCalls, contains('releaseProfileEditing'));
      expect(nativeBadges, isEmpty);
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets('failed sync stream never publishes its completion badge', (
    tester,
  ) async {
    final events = StreamController<MailboxSyncEvent>();
    final profile = FakeWritableProfile()..syncEvents = events;
    final actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => '/fixture/work',
      openProfile: ({required profileDir}) async => profile,
    );
    await actions.authorize();
    await tester.pump();
    nativeBadges.clear();
    final syncing = actions.syncAccount(
      profileDirectory: '/fixture/work',
      accountId: 'work',
    );
    final outcome = expectLater(syncing, throwsStateError);
    events.add(
      const MailboxSyncEvent(
        phase: MailboxSyncPhase.completed,
        unreadCount: 42,
      ),
    );
    events.add(const MailboxSyncEvent(phase: MailboxSyncPhase.failed));
    await events.close();
    await outcome;
    await tester.pump();
    expect(nativeBadges, isNot(contains(42)));
    actions.dispose();
    await tester.pump();
  });

  testWidgets('password replacement rejects stale scope and pins its writer', (
    tester,
  ) async {
    final profile = FakeWritableProfile();
    final actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => '/fixture/work',
      openProfile: ({required profileDir}) async => profile,
    );
    Future<void> replace(String directory) => actions.replaceManualPassword(
      profileDirectory: directory,
      accountId: 'account',
      slot: ManualPasswordSlot.smtp,
      password: 'fixture-only',
    );
    await expectLater(replace('/fixture/work'), throwsStateError);
    await actions.authorize();
    await expectLater(replace('/fixture/stale'), throwsStateError);
    await tester.pump();
    expect(profile.passwordCalls, isEmpty);
    await actions.authorize();
    await tester.pump();
    profile.pendingPassword = Completer<void>();
    final result = expectLater(replace('/fixture/work'), throwsStateError);
    await tester.pump();
    expect(profile.passwordCalls, [('account', ManualPasswordSlot.smtp)]);
    final disposals = profile.disposals;
    actions.close();
    expect(profile.disposals, disposals);
    profile.pendingPassword!.complete();
    await result;
    await tester.pump();
    expect(profile.disposals, disposals + 1);
    actions.dispose();
    await tester.pump();
  });

  testWidgets('draft probe rejects obsolete sessions and retains the writer', (
    tester,
  ) async {
    final profile = FakeWritableProfile();
    final actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => '/fixture/work',
      openProfile: ({required profileDir}) async => profile,
    );
    Future<void> check(String path) => actions.testDraftIncomingConnection(
      profileDirectory: path,
      protocol: DraftIncomingProtocol.imap,
      request: const DraftConnectionSettings(
        security: DraftConnectionSecurity.tls,
        host: 'mail.example.invalid',
        port: 993,
        username: 'fixture-login',
        password: 'fixture-secret',
      ),
    );
    await expectLater(check('/fixture/work'), throwsStateError);
    await actions.authorize();
    await expectLater(check('/fixture/other'), throwsStateError);
    await tester.pump();
    expect(profile.draftCalls, isEmpty);
    await actions.authorize();
    await tester.pump();
    profile.pendingDraft = Completer<void>();
    final result = expectLater(check('/fixture/work'), throwsStateError);
    await tester.pump();
    expect(profile.draftCalls.single.host, 'mail.example.invalid');
    final previousDisposals = profile.disposals;
    actions.close();
    expect(profile.disposals, previousDisposals);
    profile.pendingDraft!.complete();
    await result;
    await tester.pump();
    expect(profile.disposals, previousDisposals + 1);
    actions.dispose();
    await tester.pump();
  });

  testWidgets(
    'connection checks reject stale list directories and disposed authorization',
    (tester) async {
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      await expectLater(
        actions.testAccountConnection(
          profileDirectory: '/fixture/stale',
          accountId: 'work',
        ),
        throwsStateError,
      );
      expect(profile.connectionCalls, isEmpty);
      actions.dispose();
      await tester.pump();
      await expectLater(
        actions.testAccountConnection(
          profileDirectory: '/fixture/work',
          accountId: 'work',
        ),
        throwsStateError,
      );
    },
  );

  testWidgets(
    'account names require the original authorized profile and notify the shell after save',
    (tester) async {
      final profile = FakeWritableProfile();
      var directory = '/fixture/work';
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => directory,
        openProfile: ({required profileDir}) async => profile,
      );
      Future<AccountSummary> save() => actions.updateAccountNames(
        profileDirectory: '/fixture/work',
        accountId: 'work',
        displayName: 'Sender',
        accountLabel: 'Label',
      );
      await expectLater(save(), throwsStateError);
      expect(profile.nameCalls, isEmpty);
      await actions.authorize();
      await tester.pump();
      var changes = 0;
      actions.addListener(() => changes++);
      expect((await save()).accountLabel, 'Label');
      expect(changes, 1);
      expect(profile.nameCalls, [('work', 'Sender', 'Label')]);
      directory = '/fixture/other';
      await expectLater(save(), throwsStateError);
      expect(actions.authorized, isFalse);
      expect(profile.nameCalls, hasLength(1));
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'account names retain the writer through close and reject a stale list directory',
    (tester) async {
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      profile.pendingNames = Completer();
      final writing = actions.updateAccountNames(
        profileDirectory: '/fixture/work',
        accountId: 'work',
        displayName: 'Sender',
        accountLabel: 'Label',
      );
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      await expectLater(actions.authorize(), throwsStateError);
      profile.pendingNames!.complete(
        const AccountSummary(
          id: 'work',
          email: 'work@example.invalid',
          displayName: 'Sender',
          provider: 'gmail',
        ),
      );
      await writing;
      await tester.pump();
      expect(profile.disposals, 1);
      await actions.authorize();
      await tester.pump();
      await expectLater(
        actions.updateAccountNames(
          profileDirectory: '/fixture/stale',
          accountId: 'work',
          displayName: 'Sender',
          accountLabel: 'Label',
        ),
        throwsStateError,
      );
      expect(profile.nameCalls, hasLength(1));
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'move reuses authorization, scope, notifications and native badge',
    (tester) async {
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await expectLater(
        actions.move(
          accountId: 'work',
          messageId: 'message',
          targetFolderId: 'target',
        ),
        throwsStateError,
      );
      expect(profile.moveCalls, isEmpty);
      await actions.authorize();
      await tester.pump();
      var changes = 0;
      actions.addListener(() => changes++);
      await actions.move(
        accountId: 'work',
        folderId: 'source',
        messageId: 'message',
        targetFolderId: 'target',
      );
      await tester.pump();
      expect(profile.moveCalls, [('work', 'source', 'message', 'target')]);
      expect(changes, greaterThan(0));
      expect(nativeCalls, contains('setUnreadCount'));
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'move retains a retiring writer lease and rejects a changed profile',
    (tester) async {
      var directory = '/fixture/work';
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => directory,
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      profile.pendingMove = Completer();
      final writing = actions.move(
        accountId: 'work',
        messageId: 'message',
        targetFolderId: 'target',
      );
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      await expectLater(actions.authorize(), throwsStateError);
      profile.pendingMove!.complete(
        const MailLifecycleUpdate(queued: true, unreadCount: 3),
      );
      await writing;
      await tester.pump();
      expect(profile.disposals, 1);
      expect(nativeCalls, contains('releaseProfileEditing'));
      profile.pendingMove = null;
      await actions.authorize();
      await tester.pump();
      directory = '/fixture/other';
      await expectLater(
        actions.move(
          accountId: 'work',
          messageId: 'message',
          targetFolderId: 'other',
        ),
        throwsStateError,
      );
      expect(profile.moveCalls, hasLength(1));
      expect(actions.authorized, isFalse);
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'editing opens once, retries on the timer, and releases its native grant',
    (tester) async {
      final profile = FakeWritableProfile();
      var opens = 0;
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async {
          expect(profileDir, '/fixture/work');
          opens++;
          return profile;
        },
      );
      final a = actions.authorize();
      final b = actions.authorize();
      expect(identical(a, b), isTrue);
      expect(await a, isTrue);
      await tester.pump();
      expect(opens, 1);
      expect(
        nativeCalls.where((m) => m == 'authorizeProfileEditing'),
        hasLength(1),
      );
      await tester.pump(const Duration(seconds: 30));
      expect(profile.retries, greaterThanOrEqualTo(2));
      actions.dispose();
      await tester.pump();
      expect(profile.disposals, 1);
      expect(nativeCalls, contains('releaseProfileEditing'));
    },
  );

  testWidgets('cancelled native permission does not open a Rust writer', (
    tester,
  ) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => false);
    final actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => '/fixture/work',
      openProfile: ({required profileDir}) async =>
          throw StateError('Must not open'),
    );
    expect(await actions.authorize(), isFalse);
    expect(actions.authorized, isFalse);
    actions.dispose();
  });

  testWidgets(
    'failed Rust bootstrap releases the native scope and can be retried',
    (tester) async {
      var fail = true;
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async {
          if (fail) throw StateError('fixture denied');
          return profile;
        },
      );
      await expectLater(actions.authorize(), throwsStateError);
      expect(nativeCalls, contains('releaseProfileEditing'));
      fail = false;
      expect(await actions.authorize(), isTrue);
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'closing during bootstrap discards and disposes the late opaque profile',
    (tester) async {
      final opened = Completer<WritableMailProfile>();
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) => opened.future,
      );
      final pending = actions.authorize();
      await tester.pump();
      actions.close();
      opened.complete(profile);
      expect(await pending, isFalse);
      expect(profile.disposals, 1);
      expect(actions.authorized, isFalse);
      expect(nativeCalls, contains('releaseProfileEditing'));
      actions.dispose();
    },
  );

  testWidgets(
    'in-flight writes retain their native scope and reject a replacement session',
    (tester) async {
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      profile.pendingWrite = Completer();
      final writing = actions.updateFlags(
        accountId: 'work',
        folderId: 'inbox',
        messageId: 'message',
        isRead: true,
      );
      await tester.pump();
      expect(profile.calls, [('work', 'inbox', 'message')]);
      final retries = profile.retries;
      await actions.retry();
      expect(profile.retries, retries);
      actions.close();
      expect(profile.disposals, 0);
      expect(nativeCalls, isNot(contains('releaseProfileEditing')));
      await expectLater(actions.authorize(), throwsStateError);
      profile.pendingWrite!.complete(
        const MailFlagUpdate(
          isRead: true,
          isStarred: false,
          queued: false,
          unreadCount: 0,
        ),
      );
      await writing;
      await tester.pump();
      expect(profile.disposals, 1);
      expect(nativeCalls, contains('releaseProfileEditing'));
      actions.dispose();
    },
  );

  testWidgets(
    'profile changes stop writes before dispatch and require fresh authorization',
    (tester) async {
      var directory = '/fixture/work';
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => directory,
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      directory = '/fixture/other';
      await expectLater(
        actions.updateFlags(
          accountId: 'work',
          folderId: 'inbox',
          messageId: 'message',
          isRead: true,
        ),
        throwsStateError,
      );
      await tester.pump();
      expect(profile.writes, 0);
      expect(profile.disposals, 1);
      expect(actions.authorized, isFalse);
      actions.dispose();
    },
  );

  testWidgets(
    'archive and restore actions reuse the authorized scoped writer',
    (tester) async {
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      var changes = 0;
      actions.addListener(() => changes++);
      await actions.archiveOrRestore(
        accountId: 'work',
        folderId: 'archive',
        messageId: 'message',
      );
      expect(profile.archiveCalls, [('work', 'archive', 'message')]);
      expect(changes, greaterThan(0));
      await tester.pump();
      expect(nativeCalls, contains('setUnreadCount'));
      final beforeRetry = changes;
      profile.retryChanged = true;
      await actions.retry();
      expect(changes, greaterThan(beforeRetry));
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'an in-flight archive retains the profile lease until completion',
    (tester) async {
      final profile = FakeWritableProfile();
      final actions = ProfileMailActions(
        channel: channel,
        loadDirectory: () async => '/fixture/work',
        openProfile: ({required profileDir}) async => profile,
      );
      await actions.authorize();
      await tester.pump();
      profile.pendingArchive = Completer();
      final writing = actions.archiveOrRestore(
        accountId: 'work',
        folderId: 'inbox',
        messageId: 'message',
      );
      await tester.pump();
      actions.close();
      expect(profile.disposals, 0);
      expect(nativeCalls, isNot(contains('releaseProfileEditing')));
      await expectLater(actions.authorize(), throwsStateError);
      profile.pendingArchive!.complete(
        const MailArchiveUpdate(queued: true, unreadCount: 3),
      );
      await writing;
      await tester.pump();
      expect(profile.disposals, 1);
      expect(nativeCalls, contains('releaseProfileEditing'));
      actions.dispose();
    },
  );

  testWidgets('a changed profile stops archive before dispatch', (
    tester,
  ) async {
    var directory = '/fixture/work';
    final profile = FakeWritableProfile();
    final actions = ProfileMailActions(
      channel: channel,
      loadDirectory: () async => directory,
      openProfile: ({required profileDir}) async => profile,
    );
    await actions.authorize();
    await tester.pump();
    directory = '/fixture/other';
    await expectLater(
      actions.archiveOrRestore(accountId: 'work', messageId: 'message'),
      throwsStateError,
    );
    expect(profile.archiveCalls, isEmpty);
    expect(actions.authorized, isFalse);
    actions.dispose();
    await tester.pump();
  });
}
