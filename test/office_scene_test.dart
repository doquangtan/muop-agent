import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/domain/office_scene.dart';

PmPlan _plan(List<PmPlanTask> tasks, {String status = 'executing'}) => PmPlan(
  planId: 'plan',
  rootConversationId: 'root',
  parentConversationId: 'parent',
  projectPath: '',
  goal: '',
  status: status,
  tasks: tasks,
);

PmPlanTask _task(
  String id, {
  String status = 'running',
  String role = 'worker',
  String hint = '',
  String complexity = 'medium',
  List<String> dependsOn = const [],
  String runtimeId = '',
  String model = '',
}) => PmPlanTask(
  id: id,
  title: id,
  role: role,
  preferredRoleHint: hint,
  prompt: '',
  status: status,
  estimatedComplexity: complexity,
  dependsOn: dependsOn,
  taskId: runtimeId,
  assignedModel: model,
);

PmEvent _event(
  int seq,
  String kind, {
  String taskId = '',
  String planId = 'plan',
  Map<String, dynamic> payload = const {},
}) => PmEvent(
  seq: seq,
  parentConversationId: 'parent',
  planId: planId,
  kind: kind,
  taskId: taskId,
  payload: payload,
);

OfficeActor _actor(OfficeScene scene, String taskId) =>
    scene.actors.singleWhere(
      (actor) => actor.taskId == taskId && actor.rank != OfficeRank.assistant,
    );

void main() {
  test('an empty plan has only the idle manager and all zero counts', () {
    final scene = deriveOfficeScene(_plan([]), []);
    final manager = scene.actors.single;
    expect(manager.taskId, isEmpty);
    expect(manager.rank, OfficeRank.manager);
    expect(manager.zone, OfficeZone.managerRoom);
    expect(manager.activity, OfficeActivity.idle);
    expect(manager.tone, OfficeTone.off);
    expect(scene.lobbyQueueCount, 0);
    expect(scene.doneCount, 0);
    expect(scene.loungeCount, 0);
    expect(scene.overflowCount, 0);
    expect(scene.runningCount, 0);
    expect(scene.totalCount, 0);
    expect(scene.planStatus, 'executing');
    expect(scene.locked, isFalse);
    expect(scene.pendingDecision, isFalse);
  });

  test('manager stays idle during locked execution without a decision', () {
    final scene = deriveOfficeScene(_plan([_task('working')]), [
      _event(1, 'task_started', taskId: 'working'),
    ], coordinatorLocked: true);
    final manager = _actor(scene, '');
    expect(scene.planStatus, 'executing');
    expect(scene.locked, isTrue);
    expect(scene.pendingDecision, isFalse);
    expect(manager.zone, OfficeZone.managerRoom);
    expect(manager.activity, OfficeActivity.idle);
  });

  test('manager reflects approval, a pending decision and verification', () {
    final approval = deriveOfficeScene(
      _plan([], status: 'pending_approval'),
      [],
    );
    expect(approval.pendingDecision, isFalse);
    expect(approval.actors.single.zone, OfficeZone.meetingRoom);
    expect(approval.actors.single.activity, OfficeActivity.waiting);

    final decision = _event(1, 'decision_required');
    final waiting = deriveOfficeScene(_plan([]), [decision]);
    expect(waiting.locked, isFalse);
    expect(waiting.pendingDecision, isTrue);
    expect(waiting.actors.single.zone, OfficeZone.managerRoom);
    expect(waiting.actors.single.activity, OfficeActivity.waiting);
    final verifying = deriveOfficeScene(_plan([]), [
      _event(2, 'verify_requested'),
      decision,
      _event(9, 'decision_required', planId: 'other'),
      _event(3, 'coordinator_changed', payload: {'to': 'agy:gemini'}),
    ]);
    expect(verifying.pendingDecision, isFalse);
    expect(verifying.actors.single.zone, OfficeZone.qcRoom);
    expect(verifying.actors.single.activity, OfficeActivity.inspecting);
    expect(verifying.actors.single.provider, 'agy');
    expect(
      deriveOfficeScene(_plan([], status: 'verifying'), []).actors.single.zone,
      OfficeZone.qcRoom,
    );

    final closed = deriveOfficeScene(_plan([], status: 'completed'), [
      decision,
      _event(2, 'verify_requested'),
      _event(3, 'plan_closed'),
    ]);
    expect(closed.pendingDecision, isFalse);
    expect(closed.actors.single.zone, OfficeZone.managerRoom);
  });

  test('a decision stays open until its task starts again or is replaced', () {
    final decision = _event(
      1,
      'decision_required',
      payload: {
        'pending': [
          {'planTaskId': 'blocked'},
        ],
      },
    );
    final unrelatedStart = _event(2, 'task_started', taskId: 'other');
    final waiting = deriveOfficeScene(
      _plan([_task('blocked', status: 'blocked'), _task('other')]),
      [unrelatedStart, decision],
      coordinatorLocked: true,
    );
    expect(waiting.pendingDecision, isTrue);
    expect(_actor(waiting, '').activity, OfficeActivity.waiting);

    final resumed = deriveOfficeScene(
      _plan([_task('blocked'), _task('other')]),
      [unrelatedStart, decision, _event(3, 'task_started', taskId: 'blocked')],
      coordinatorLocked: true,
    );
    expect(resumed.pendingDecision, isFalse);
    expect(resumed.locked, isTrue);
    expect(_actor(resumed, '').activity, OfficeActivity.idle);

    final replaced = deriveOfficeScene(
      _plan([_task('blocked', status: 'superseded'), _task('replacement')]),
      [
        decision,
        _event(
          2,
          'task_superseded',
          taskId: 'blocked',
          payload: {'replacementPlanTaskId': 'replacement'},
        ),
      ],
      coordinatorLocked: true,
    );
    expect(replaced.pendingDecision, isFalse);
    expect(replaced.locked, isTrue);
    expect(_actor(replaced, '').activity, OfficeActivity.idle);
  });

  test('assigns ranks by dependencies, complexity, role and hint', () {
    final scene = deriveOfficeScene(
      _plan([
        _task('two-dependents'),
        _task('large', complexity: 'large'),
        _task('large-alone', complexity: 'large'),
        _task('architect', hint: 'Senior Architect'),
        _task('lead', role: 'Tech LEAD'),
        _task('staff', dependsOn: ['two-dependents', 'large']),
        _task('docs', role: 'DOCS', dependsOn: ['two-dependents']),
        _task('hint-qc', hint: 'Integration TESTER and architect'),
        for (final role in ['Test', 'Tester', 'QA', 'Review'])
          _task(role, role: role, hint: 'lead'),
      ]),
      [_event(1, 'task_started', taskId: 'docs')],
    );
    for (final id in ['two-dependents', 'large', 'architect', 'lead']) {
      expect(_actor(scene, id).rank, OfficeRank.leader, reason: id);
    }
    for (final id in ['large-alone', 'staff', 'docs']) {
      expect(_actor(scene, id).rank, OfficeRank.staff, reason: id);
    }
    for (final id in ['Test', 'Tester', 'QA', 'Review', 'hint-qc']) {
      expect(_actor(scene, id).rank, OfficeRank.qc, reason: id);
    }
    expect(_actor(scene, 'docs').zone, OfficeZone.docsRoom);
  });

  test(
    'aggregates queued and done work, and displays blocked and failed work',
    () {
      final scene = deriveOfficeScene(
        _plan([
          _task('planned', status: 'planned'),
          _task('queued', status: 'queued'),
          _task('done', status: 'completed'),
          _task('bad', status: 'failed'),
          _task('interrupted', status: 'interrupted'),
          _task('blocked', status: 'blocked'),
          _task('skipped', status: 'skipped'),
          _task('cancelled', status: 'cancelled'),
          _task('superseded', status: 'superseded'),
        ]),
        [],
      );

      expect(scene.totalCount, 8);
      expect(scene.runningCount, 0);
      expect(scene.lobbyQueueCount, 2);
      expect(scene.doneCount, 1);
      expect(scene.loungeCount, 1);
      expect(scene.actors.map((actor) => actor.taskId), [
        '',
        'bad',
        'blocked',
        'done',
        'interrupted',
      ]);
      final doneActor = _actor(scene, 'done');
      expect(doneActor.zone, OfficeZone.lounge);
      expect(doneActor.activity, OfficeActivity.done);
      expect(doneActor.tone, OfficeTone.done);
      expect(doneActor.deskSlot, 0);
      for (final id in ['bad', 'interrupted']) {
        final actor = _actor(scene, id);
        expect(actor.activity, OfficeActivity.failed);
        expect(actor.zone, OfficeZone.codingFloor);
        expect(actor.tone, OfficeTone.failed);
        expect(actor.deskSlot, isNotNull);
      }
      final blocked = _actor(scene, 'blocked');
      expect(blocked.activity, OfficeActivity.blocked);
      expect(blocked.zone, OfficeZone.lobby);
      expect(blocked.tone, OfficeTone.blocked);
      expect(blocked.deskSlot, isNull);
    },
  );

  test(
    'a running worker receives a brief until its own start is confirmed',
    () {
      final plan = _plan([_task('dev', runtimeId: 'worker-42')]);
      const live = {
        'worker-42': PmChildStream(
          taskId: 'worker-42',
          rootConversationId: 'root',
          streamingText: '',
          isRunning: true,
          model: 'codex:gpt-6',
        ),
      };
      final briefing = deriveOfficeScene(plan, [
        _event(1, 'task_started', taskId: 'dev', planId: 'other'),
      ], live: live);
      final receiver = _actor(briefing, 'dev');
      expect(briefing.runningCount, 1);
      expect(receiver.zone, OfficeZone.managerRoom);
      expect(receiver.activity, OfficeActivity.receivingBrief);
      expect(receiver.visitActorId, _actor(briefing, '').id);
      expect(receiver.tone, OfficeTone.on);
      expect(receiver.provider, 'codex');

      final working = _actor(
        deriveOfficeScene(plan, [
          _event(2, 'task_started', taskId: 'worker-42'),
        ], live: live),
        'dev',
      );
      expect(working.id, receiver.id);
      expect(working.deskSlot, receiver.deskSlot);
      expect(working.zone, OfficeZone.codingFloor);
      expect(working.activity, OfficeActivity.working);
      expect(working.visitActorId, isNull);
    },
  );

  test('QC visits its first finished dependency until review is complete', () {
    OfficeScene reviewScene(String qcStatus) => deriveOfficeScene(
      _plan([
        _task('alpha', status: 'completed'),
        _task('beta', status: 'completed'),
        _task('unrelated', status: 'completed'),
        _task('unfinished'),
        _task(
          'qc',
          role: 'review',
          status: qcStatus,
          dependsOn: ['unfinished', 'beta', 'alpha'],
        ),
      ]),
      [],
    );

    final waiting = reviewScene('queued');
    final unchecked = _actor(waiting, 'beta');
    expect(unchecked.activity, OfficeActivity.awaitingReview);
    expect(unchecked.deskSlot, isNotNull);
    expect(waiting.doneCount, 1);

    final reviewing = reviewScene('running');
    final qc = _actor(reviewing, 'qc');
    expect(qc.zone, OfficeZone.qcRoom);
    expect(qc.activity, OfficeActivity.inspecting);
    expect(qc.visitActorId, unchecked.id);

    final done = reviewScene('completed');
    expect(done.doneCount, 4);
    expect(done.loungeCount, 4);
    expect(done.actors.map((actor) => actor.taskId), [
      '',
      'alpha',
      'beta',
      'qc',
      'unfinished',
      'unrelated',
    ]);
    for (final id in ['alpha', 'beta', 'qc', 'unrelated']) {
      final actor = _actor(done, id);
      expect(actor.zone, OfficeZone.lounge, reason: id);
      expect(actor.activity, OfficeActivity.done, reason: id);
      expect(actor.tone, OfficeTone.done, reason: id);
    }
    expect(reviewScene('skipped').doneCount, 3);
    expect(reviewScene('skipped').loungeCount, 3);
  });

  test('QC reports failed status or test_failed to the manager', () {
    for (final status in ['failed', 'blocked', 'running']) {
      final scene = deriveOfficeScene(
        _plan([_task('qc', role: 'qa', status: status)]),
        [
          if (status != 'failed')
            _event(
              2,
              status == 'blocked' ? 'task_blocked' : 'task_failed',
              payload: {'planTaskId': 'qc', 'failureKind': 'test_failed'},
            ),
        ],
      );
      final qc = _actor(scene, 'qc');
      expect(qc.activity, OfficeActivity.reporting, reason: status);
      expect(qc.visitActorId, _actor(scene, '').id);
      expect(qc.tone, OfficeTone.failed);
    }

    final retried = deriveOfficeScene(_plan([_task('qc', role: 'qa')]), [
      _event(3, 'task_started', taskId: 'qc'),
      _event(
        2,
        'task_failed',
        taskId: 'qc',
        payload: {'failureKind': 'test_failed'},
      ),
    ]);
    expect(_actor(retried, 'qc').activity, OfficeActivity.working);
  });

  test('a finished leader returns to brief a dependent worker', () {
    final plan = _plan([
      _task('lead', role: 'lead', status: 'completed'),
      _task('child', dependsOn: ['lead']),
    ]);
    final handoff = deriveOfficeScene(plan, []);
    final leader = _actor(handoff, 'lead');
    final child = _actor(handoff, 'child');
    expect(leader.activity, OfficeActivity.handingOver);
    expect(leader.visitActorId, child.id);
    expect(child.activity, OfficeActivity.receivingBrief);
    expect(child.visitActorId, leader.id);
    expect(handoff.doneCount, 0);

    final working = deriveOfficeScene(plan, [
      _event(1, 'task_started', taskId: 'child'),
    ]);
    expect(working.doneCount, 1);
    expect(working.loungeCount, 1);
    expect(working.actors.map((actor) => actor.taskId), ['', 'child', 'lead']);
    final restedLeader = _actor(working, 'lead');
    expect(restedLeader.zone, OfficeZone.lounge);
    expect(restedLeader.activity, OfficeActivity.done);
    expect(restedLeader.tone, OfficeTone.done);
  });

  test('assistants belong to visible parents and have no separate desk', () {
    final scene = deriveOfficeScene(
      _plan([_task('docs', role: 'docs'), _task('hidden', status: 'queued')]),
      [_event(1, 'task_started', taskId: 'docs')],
      assistantsOf: {
        'docs': ['helper', 'helper', ''],
        'manager': ['secretary'],
        'hidden': ['invisible'],
      },
    );
    final assistants = scene.actors.where(
      (actor) => actor.rank == OfficeRank.assistant,
    );
    expect(assistants.map((actor) => actor.title), ['secretary', 'helper']);
    expect(assistants.first.assistantOf, _actor(scene, '').id);
    expect(assistants.last.assistantOf, _actor(scene, 'docs').id);
    expect(assistants.last.zone, OfficeZone.docsRoom);
    expect(assistants.last.deskSlot, isNull);
    expect(scene.totalCount, 2);
  });

  test('desk capacity is global, slots are ordered within each zone', () {
    final tasks = [
      _task('00-docs', role: 'docs'),
      for (var i = 1; i <= kMaxDesks + 1; i++)
        _task(i.toString().padLeft(2, '0')),
      _task('zz-blocked', status: 'blocked'),
    ];
    final events = [
      for (final task in tasks) _event(1, 'task_started', taskId: task.id),
    ];
    final first = deriveOfficeScene(_plan(tasks), events);
    final second = deriveOfficeScene(
      _plan(tasks.reversed.toList()),
      events.reversed.toList(),
    );
    expect(first.overflowCount, 2);
    expect(first.runningCount, kMaxDesks + 2);
    expect(first.actors, orderedEquals(second.actors));
    expect(
      first.actors.map((actor) => actor.hashCode),
      second.actors.map((actor) => actor.hashCode),
    );
    expect(
      first.actors.where((actor) => actor.deskSlot != null),
      hasLength(kMaxDesks),
    );
    expect(_actor(first, '00-docs').deskSlot, 0);
    expect(_actor(first, '01').deskSlot, 0);
    expect(_actor(first, '02').deskSlot, 1);
    expect(_actor(first, 'zz-blocked').deskSlot, isNull);
  });

  test('resolves a replacement chain without reviving historical tasks', () {
    final plan = _plan([
      _task('old', status: 'superseded'),
      _task('middle', status: 'superseded'),
      _task('new', status: 'completed'),
      _task('qc', role: 'test', dependsOn: ['old', 'missing']),
    ]);
    final scene = deriveOfficeScene(plan, [
      _event(
        2,
        'task_superseded',
        taskId: 'middle',
        payload: {'replacementPlanTaskId': 'new'},
      ),
      _event(
        1,
        'task_superseded',
        taskId: 'old',
        payload: {'replacementPlanTaskId': 'middle'},
      ),
    ]);
    expect(scene.totalCount, 2);
    expect(scene.actors.map((actor) => actor.taskId), ['', 'new', 'qc']);
    expect(_actor(scene, 'qc').visitActorId, _actor(scene, 'new').id);
    expect(_actor(scene, 'new').activity, OfficeActivity.awaitingReview);
  });

  test('missing fields and invalid replacement links are safe', () {
    final scene = deriveOfficeScene(
      PmPlan.fromJson({
        'tasks': [
          {},
          {'id': 'old', 'status': 'superseded'},
          {
            'id': 'new',
            'status': 'running',
            'dependsOn': ['old', 'unknown'],
          },
        ],
      }),
      [
        PmEvent.fromJson({}),
        _event(
          1,
          'task_superseded',
          planId: '',
          taskId: 'old',
          payload: {
            'replacementPlanTaskId': ['invalid'],
          },
        ),
      ],
    );
    expect(scene.totalCount, 2);
    expect(scene.lobbyQueueCount, 1);
    expect(_actor(scene, 'new').activity, OfficeActivity.receivingBrief);
  });

  test('manager carries the coordinator model, an event overrides it', () {
    final scene = deriveOfficeScene(
      _plan([]),
      [],
      coordinatorModel: 'claude-cli:claude-sonnet-5-5-high',
    );
    final manager = scene.actors.singleWhere(
      (actor) => actor.rank == OfficeRank.manager,
    );
    expect(manager.model, 'claude-cli:claude-sonnet-5-5-high');
    expect(manager.provider, 'claude-cli');

    final changed = deriveOfficeScene(_plan([]), [
      _event(
        3,
        'coordinator_changed',
        payload: {
          'from': 'claude-cli:claude-sonnet-5-5-high',
          'to': 'codex:gpt-6.2-sol-high',
        },
      ),
    ], coordinatorModel: 'claude-cli:claude-sonnet-5-5-high');
    final next = changed.actors.singleWhere(
      (actor) => actor.rank == OfficeRank.manager,
    );
    expect(next.model, 'codex:gpt-6.2-sol-high');
  });

  group('lounge room', () {
    test(
      'completed tasks without pending QC enter lounge with activity done',
      () {
        final scene = deriveOfficeScene(
          _plan([
            _task('staff-done', status: 'completed'),
            _task('leader-done', role: 'lead', status: 'completed'),
            _task('qc-done', role: 'qa', status: 'completed'),
            _task('superseded', status: 'superseded'),
            _task('skipped', status: 'skipped'),
            _task('cancelled', status: 'cancelled'),
          ]),
          [
            _event(1, 'task_completed', taskId: 'staff-done'),
            _event(2, 'task_completed', taskId: 'leader-done'),
            _event(3, 'task_completed', taskId: 'qc-done'),
          ],
          assistantsOf: {
            'manager': ['secretary'],
            'staff-done': ['stale-helper'],
          },
        );

        expect(scene.doneCount, 3);
        expect(scene.loungeCount, 3);
        for (final id in ['staff-done', 'leader-done', 'qc-done']) {
          final actor = _actor(scene, id);
          expect(actor.zone, OfficeZone.lounge, reason: id);
          expect(actor.activity, OfficeActivity.done, reason: id);
          expect(actor.tone, OfficeTone.done, reason: id);
          expect(actor.taskId, id, reason: id);
          expect(actor.deskSlot, isNotNull, reason: id);
        }
        expect(_actor(scene, 'staff-done').deskSlot, 0);
        expect(_actor(scene, 'leader-done').deskSlot, 1);
        expect(_actor(scene, 'qc-done').deskSlot, 2);

        // Manager and assistants never enter lounge.
        final manager = scene.actors.singleWhere(
          (actor) => actor.rank == OfficeRank.manager,
        );
        expect(manager.zone, isNot(OfficeZone.lounge));
        final assistants = scene.actors
            .where((actor) => actor.rank == OfficeRank.assistant)
            .toList();
        expect(assistants.map((a) => a.title), ['secretary']);
        expect(assistants.every((a) => a.zone != OfficeZone.lounge), isTrue);
        for (final retired in ['superseded', 'skipped', 'cancelled']) {
          expect(
            scene.actors.any((actor) => actor.taskId == retired),
            isFalse,
            reason: retired,
          );
        }
      },
    );

    test('capacity is capped at kLoungeCapacity with stable slots on new completions', () {
      List<PmPlanTask> tasksUpTo(int n) => [
        for (var i = 0; i < n; i++)
          _task('t${i.toString().padLeft(2, '0')}', status: 'completed'),
      ];
      List<PmEvent> eventsUpTo(int n) => [
        for (var i = 0; i < n; i++)
          _event(
            10 + i,
            'task_completed',
            taskId: 't${i.toString().padLeft(2, '0')}',
          ),
      ];

      final at8 = deriveOfficeScene(_plan(tasksUpTo(8)), eventsUpTo(8));
      expect(at8.doneCount, 8);
      expect(at8.loungeCount, kLoungeCapacity);
      final slotsAt8 = {
        for (final a in at8.actors.where((a) => a.zone == OfficeZone.lounge))
          a.taskId: a.deskSlot,
      };
      expect(slotsAt8.values.toSet(), hasLength(kLoungeCapacity));

      final at9 = deriveOfficeScene(_plan(tasksUpTo(9)), eventsUpTo(9));
      expect(at9.doneCount, 9);
      expect(at9.loungeCount, kLoungeCapacity);
      expect(at9.actors.any((a) => a.taskId == 't00'), isFalse);
      for (var i = 1; i < 8; i++) {
        final id = 't${i.toString().padLeft(2, '0')}';
        expect(_actor(at9, id).deskSlot, slotsAt8[id], reason: id);
      }
      expect(_actor(at9, 't08').deskSlot, 8 % kLoungeCapacity);

      final at10 = deriveOfficeScene(_plan(tasksUpTo(10)), eventsUpTo(10));
      expect(at10.doneCount, 10);
      expect(at10.loungeCount, kLoungeCapacity);
      expect(at10.actors.any((a) => a.taskId == 't00'), isFalse);
      expect(at10.actors.any((a) => a.taskId == 't01'), isFalse);
      for (var i = 2; i < 9; i++) {
        final id = 't${i.toString().padLeft(2, '0')}';
        expect(_actor(at10, id).deskSlot, _actor(at9, id).deskSlot, reason: id);
      }
      expect(_actor(at10, 't09').deskSlot, 9 % kLoungeCapacity);

      // Deterministic regardless of input order.
      final reversed = deriveOfficeScene(
        _plan(tasksUpTo(10).reversed.toList()),
        eventsUpTo(10).reversed.toList(),
      );
      expect(reversed.loungeCount, at10.loungeCount);
      expect(reversed.doneCount, at10.doneCount);
      expect(reversed.actors, orderedEquals(at10.actors));
      expect(
        reversed.actors.map((a) => a.hashCode),
        at10.actors.map((a) => a.hashCode),
      );
    });

    test('awaitingReview stays at its desk until QC completes, then both enter lounge', () {
      final waiting = deriveOfficeScene(
        _plan([
          _task('dev', status: 'completed'),
          _task('qc', role: 'test', status: 'running', dependsOn: ['dev']),
        ]),
        [_event(1, 'task_completed', taskId: 'dev')],
      );
      expect(_actor(waiting, 'dev').activity, OfficeActivity.awaitingReview);
      expect(_actor(waiting, 'dev').zone, OfficeZone.codingFloor);
      expect(waiting.loungeCount, 0);
      expect(waiting.doneCount, 0);

      final finished = deriveOfficeScene(
        _plan([
          _task('dev', status: 'completed'),
          _task('qc', role: 'test', status: 'completed', dependsOn: ['dev']),
        ]),
        [
          _event(1, 'task_completed', taskId: 'dev'),
          _event(2, 'task_completed', taskId: 'qc'),
        ],
      );
      expect(finished.doneCount, 2);
      expect(finished.loungeCount, 2);
      expect(_actor(finished, 'dev').zone, OfficeZone.lounge);
      expect(_actor(finished, 'dev').activity, OfficeActivity.done);
      expect(_actor(finished, 'dev').deskSlot, 0);
      expect(_actor(finished, 'qc').zone, OfficeZone.lounge);
      expect(_actor(finished, 'qc').activity, OfficeActivity.done);
      expect(_actor(finished, 'qc').deskSlot, 1);
    });

    test(
      'tasks missing task_completed events are ordered by id before events',
      () {
        final scene = deriveOfficeScene(
          _plan([
            _task('z-no-event', status: 'completed'),
            _task('a-no-event', status: 'completed'),
            _task('m-evented', status: 'completed'),
          ]),
          [
            _event(5, 'task_completed', payload: {'planTaskId': 'm-evented'}),
          ],
        );
        expect(scene.doneCount, 3);
        expect(scene.loungeCount, 3);
        expect(_actor(scene, 'a-no-event').deskSlot, 0);
        expect(_actor(scene, 'z-no-event').deskSlot, 1);
        expect(_actor(scene, 'm-evented').deskSlot, 2);
      },
    );
  });
}
