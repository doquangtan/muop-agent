import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';

import 'office_models.dart';

const _managerId = 'manager';
const _qcRoles = {'test', 'tester', 'qa', 'review'};
const _retiredStatuses = {'superseded', 'skipped', 'cancelled'};

String _actorId(String taskId) => 'task:$taskId';

String _provider(String model) {
  if (isOpencodeModelId(model)) return kOpencodeProvider;
  return switch (model.split(':').first) {
    'claude-cli' => 'claude-cli',
    'agy' => 'agy',
    'codex' => 'codex',
    _ => '',
  };
}

OfficeRank _rank(PmPlanTask task, int dependentCount) {
  final role = task.role.trim().toLowerCase();
  final hint = task.preferredRoleHint.toLowerCase();
  if (_qcRoles.contains(role) || hint.contains('tester')) return OfficeRank.qc;
  if (dependentCount >= 2 ||
      (task.estimatedComplexity.toLowerCase() == 'large' &&
          dependentCount >= 1) ||
      RegExp(r'lead|architect').hasMatch('$role $hint')) {
    return OfficeRank.leader;
  }
  return OfficeRank.staff;
}

OfficeZone _homeZone(PmPlanTask task, OfficeRank rank) {
  if (rank == OfficeRank.qc) return OfficeZone.qcRoom;
  return task.role.trim().toLowerCase() == 'docs'
      ? OfficeZone.docsRoom
      : OfficeZone.codingFloor;
}

OfficeTone _tone(OfficeActivity activity) => switch (activity) {
  OfficeActivity.idle || OfficeActivity.waiting => OfficeTone.off,
  OfficeActivity.done => OfficeTone.done,
  OfficeActivity.blocked => OfficeTone.blocked,
  OfficeActivity.failed || OfficeActivity.reporting => OfficeTone.failed,
  _ => OfficeTone.on,
};

const _kMaxActionChars = 200;

/// Một dòng mô tả việc worker hoặc trưởng phòng đang làm, lấy từ luồng live.
///
/// Cùng quy ước với màn chi tiết sub-agent: `thinking`, `tool`/`tool_call`/
/// `tool_use`, `background_wait` có nhãn cố định; còn lại dùng dòng không rỗng
/// cuối cùng của văn bản đang stream (gộp khoảng trắng, giới hạn độ dài).
String _liveActionFromFields({
  required bool isRunning,
  required String activeStepType,
  required String streamingText,
}) {
  if (!isRunning || activeStepType == 'interrupted') return '';
  switch (activeStepType) {
    case 'thinking':
      return 'Đang suy luận…';
    case 'background_wait':
      return 'Đang chờ tác vụ nền…';
    case 'tool':
    case 'tool_call':
    case 'tool_use':
      return 'Đang gọi công cụ…';
  }
  for (final line in streamingText.split('\n').reversed) {
    final text = line.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (text.isEmpty) continue;
    return text.length > _kMaxActionChars
        ? text.substring(0, _kMaxActionChars)
        : text;
  }
  return 'Đang phản hồi…';
}

String _liveAction(PmChildStream? stream) => stream == null
    ? ''
    : _liveActionFromFields(
        isRunning: stream.isRunning,
        activeStepType: stream.activeStepType,
        streamingText: stream.streamingText,
      );

String _liveCoordinatorAction(ChatTurnStreamState? stream) => stream == null
    ? ''
    : _liveActionFromFields(
        isRunning: stream.isRunning,
        activeStepType: stream.activeStepType,
        streamingText: stream.streamingText,
      );

/// Projects a confirmed PM snapshot and its event history into an office scene.
///
/// [assistantsOf] maps a visible parent's plan task ID (or the manager ID) to
/// assistant IDs. Live streams can supply model metadata for running tasks.
/// [coordinatorStream] supplies the coordinator's live turn so the manager
/// switches to computer work with an action bubble above their head.
/// [coordinatorModel] is the coordinator's current model (shown on the manager
/// until a `coordinator_changed` event says otherwise).
OfficeScene deriveOfficeScene(
  PmPlan plan,
  List<PmEvent> events, {
  Map<String, PmChildStream> live = const {},
  ChatTurnStreamState? coordinatorStream,
  bool coordinatorLocked = false,
  String coordinatorModel = '',
  Map<String, List<String>> assistantsOf = const {},
}) {
  final tasks = {for (final task in plan.tasks) task.id: task};
  final taskIds = tasks.keys.toList()..sort();
  final runtimeIds = {
    for (final task in tasks.values)
      if (task.taskId.isNotEmpty) task.taskId: task.id,
  };
  final replacements = <String, ({int seq, String next})>{};
  final taskEvents = <String, PmEvent>{};
  final completedSeq = <String, int>{};
  PmEvent? managerEvent;
  PmEvent? coordinatorChange;
  int? lastStartSeq;

  for (final event in events) {
    if (event.planId != plan.planId) continue;
    final eventId = event.planTaskId;
    final id = tasks.containsKey(eventId) ? eventId : runtimeIds[eventId];
    switch (event.kind) {
      case 'task_superseded':
        final next = event.payload['replacementPlanTaskId'];
        if (id != null &&
            tasks[id]?.status == 'superseded' &&
            next is String &&
            next != id &&
            tasks.containsKey(next) &&
            event.seq >= (replacements[id]?.seq ?? event.seq)) {
          replacements[id] = (seq: event.seq, next: next);
        }
      case 'task_completed':
        if (id != null && event.seq >= (completedSeq[id] ?? event.seq)) {
          completedSeq[id] = event.seq;
        }
        if (id != null && event.seq >= (taskEvents[id]?.seq ?? event.seq)) {
          taskEvents[id] = event;
        }
      case 'task_started':
      case 'task_failed':
      case 'task_blocked':
      case 'task_fallback':
      case 'task_cancelled':
      case 'task_skipped':
        if (id != null && event.seq >= (taskEvents[id]?.seq ?? event.seq)) {
          taskEvents[id] = event;
        }
    }
    switch (event.kind) {
      case 'decision_required':
      case 'verify_requested':
      case 'plan_closed':
      case 'plan_approved':
      case 'plan_rejected':
        if (event.seq >= (managerEvent?.seq ?? event.seq)) {
          managerEvent = event;
        }
      case 'task_started':
        if (id != null && event.seq >= (lastStartSeq ?? event.seq)) {
          lastStartSeq = event.seq;
        }
      case 'coordinator_changed':
        if (event.seq >= (coordinatorChange?.seq ?? event.seq)) {
          coordinatorChange = event;
        }
    }
  }

  // Normally the server rewrites dependencies to the newest task. An older
  // snapshot can still point into the replacement chain.
  String? currentDependency(String dependency) {
    final visited = <String>{};
    while (tasks[dependency]?.status == 'superseded') {
      final next = replacements[dependency]?.next;
      if (next == null || !visited.add(dependency)) return null;
      dependency = next;
    }
    return tasks.containsKey(dependency) ? dependency : null;
  }

  final dependencies = <String, Set<String>>{};
  final dependents = <String, List<String>>{};
  for (final id in taskIds) {
    final task = tasks[id]!;
    if (task.status == 'superseded') continue;
    final resolved = <String>{};
    for (final dependency in task.dependsOn) {
      final current = currentDependency(dependency);
      if (current == null || current == id || !resolved.add(current)) continue;
      (dependents[current] ??= []).add(id);
    }
    dependencies[id] = resolved;
  }

  final ranks = {
    for (final id in dependencies.keys)
      id: _rank(tasks[id]!, dependents[id]?.length ?? 0),
  };

  final managerKind = managerEvent?.kind;
  bool stillNeedsDecision(PmEvent event) {
    final pending = event.payload['pending'];
    if (pending is! List || pending.isEmpty) return true;
    return pending.any((entry) {
      if (entry is! Map) return true;
      final rawId = entry['planTaskId'];
      final id = rawId is String && rawId.isNotEmpty
          ? rawId
          : runtimeIds[entry['taskId']];
      final status = tasks[id]?.status;
      if (status == 'completed' || _retiredStatuses.contains(status)) {
        return false;
      }
      final latest = taskEvents[id];
      return latest == null ||
          latest.seq <= event.seq ||
          latest.kind != 'task_started';
    });
  }

  final pendingDecision =
      managerKind == 'decision_required' &&
      (plan.isActive || plan.status.isEmpty) &&
      stillNeedsDecision(managerEvent!);
  final verifying =
      plan.isVerifying ||
      (managerKind == 'verify_requested' &&
          (plan.isExecuting || plan.status.isEmpty) &&
          (lastStartSeq == null || lastStartSeq <= managerEvent!.seq));
  final coordinatorRunning =
      coordinatorStream != null &&
      coordinatorStream.isRunning &&
      coordinatorStream.activeStepType != 'interrupted';
  final managerAction = coordinatorRunning
      ? _liveCoordinatorAction(coordinatorStream)
      : '';
  final managerActivity = verifying
      ? OfficeActivity.inspecting
      : coordinatorRunning
      ? OfficeActivity.working
      : plan.isPendingApproval
      ? OfficeActivity.waiting
      : pendingDecision
      ? OfficeActivity.waiting
      : OfficeActivity.idle;
  final managerZone = verifying
      ? OfficeZone.qcRoom
      : coordinatorRunning
      ? OfficeZone.managerRoom
      : plan.isPendingApproval
      ? OfficeZone.meetingRoom
      : OfficeZone.managerRoom;
  final streamModel = coordinatorRunning ? coordinatorStream.model.trim() : '';
  final managerModel = [
    coordinatorChange?.coordinatorChanged.to ?? '',
    streamModel,
    coordinatorModel,
  ].firstWhere((m) => m.isNotEmpty, orElse: () => '');
  final manager = OfficeActor(
    id: _managerId,
    rank: OfficeRank.manager,
    taskId: '',
    title: 'Trưởng phòng',
    role: 'coordinator',
    model: managerModel,
    provider: _provider(managerModel),
    zone: managerZone,
    activity: managerActivity,
    tone: _tone(managerActivity),
    action: managerAction,
  );

  final activities = <String, OfficeActivity>{};
  final slots = <String, int>{};
  final zoneDeskCounts = <OfficeZone, int>{};
  final done = <String>{};
  var lobbyQueueCount = 0;
  var overflowCount = 0;

  for (final id in dependencies.keys) {
    final task = tasks[id]!;
    final rank = ranks[id]!;
    final status = task.status;
    if (_retiredStatuses.contains(status)) continue;
    if (status == 'planned' || status == 'queued') {
      lobbyQueueCount++;
      continue;
    }

    final event = taskEvents[id];
    final testFailed =
        rank == OfficeRank.qc &&
        (event?.kind == 'task_failed' || event?.kind == 'task_blocked') &&
        event?.payload['failureKind'] == 'test_failed';
    final OfficeActivity activity;
    switch (status) {
      case 'completed':
        final awaitsQc = (dependents[id] ?? const []).any((dependent) {
          final status = tasks[dependent]!.status;
          return ranks[dependent] == OfficeRank.qc &&
              status != 'completed' &&
              !_retiredStatuses.contains(status);
        });
        if (!awaitsQc) {
          done.add(id);
          continue;
        }
        activity = OfficeActivity.awaitingReview;
      case 'running':
        activity = testFailed
            ? OfficeActivity.reporting
            : event?.kind == 'task_started'
            ? OfficeActivity.working
            : OfficeActivity.receivingBrief;
      case 'failed':
      case 'interrupted':
        activity = rank == OfficeRank.qc && (status == 'failed' || testFailed)
            ? OfficeActivity.reporting
            : OfficeActivity.failed;
      case 'blocked':
        activity = testFailed
            ? OfficeActivity.reporting
            : OfficeActivity.blocked;
      default:
        continue;
    }
    if (activity != OfficeActivity.blocked) {
      if (slots.length >= kMaxDesks) {
        overflowCount++;
        continue;
      }
      final zone = _homeZone(task, rank);
      final slot = zoneDeskCounts[zone] ?? 0;
      slots[id] = slot;
      zoneDeskCounts[zone] = slot + 1;
    }
    activities[id] = activity;
  }

  final visits = <String, String>{};
  for (final id in activities.keys) {
    final activity = activities[id];
    if (activity == OfficeActivity.reporting) {
      visits[id] = _managerId;
      continue;
    }
    if (ranks[id] != OfficeRank.qc ||
        tasks[id]!.status != 'running' ||
        (activity != OfficeActivity.working &&
            activity != OfficeActivity.receivingBrief)) {
      continue;
    }
    for (final dependency in dependencies[id]!) {
      if (ranks[dependency] != OfficeRank.qc &&
          activities[dependency] == OfficeActivity.awaitingReview) {
        activities[id] = OfficeActivity.inspecting;
        visits[id] = _actorId(dependency);
        break;
      }
    }
  }

  // A confirmed running task without task_started is receiving its brief.
  // A finished leader can return for this handoff without taking a new desk.
  final handoffs = <String, String>{};
  for (final id in activities.keys) {
    if (activities[id] != OfficeActivity.receivingBrief) continue;
    visits[id] = _managerId;
    for (final dependency in dependencies[id]!) {
      if (ranks[dependency] != OfficeRank.leader) continue;
      final activity = activities[dependency];
      if (activity == OfficeActivity.working ||
          activity == OfficeActivity.awaitingReview ||
          done.contains(dependency)) {
        visits[id] = _actorId(dependency);
        handoffs.putIfAbsent(dependency, () => id);
        break;
      }
    }
  }
  for (final entry in handoffs.entries) {
    activities[entry.key] = OfficeActivity.handingOver;
    visits[entry.key] = _actorId(entry.value);
    done.remove(entry.key);
  }

  final doneOrdered = done.toList()
    ..sort((a, b) {
      final seqA = completedSeq[a];
      final seqB = completedSeq[b];
      if (seqA == null && seqB == null) return a.compareTo(b);
      if (seqA == null) return -1;
      if (seqB == null) return 1;
      final bySeq = seqA.compareTo(seqB);
      return bySeq != 0 ? bySeq : a.compareTo(b);
    });
  final loungeSlots = <String, int>{};
  final loungeStart = doneOrdered.length > kLoungeCapacity
      ? doneOrdered.length - kLoungeCapacity
      : 0;
  for (var ordinal = loungeStart; ordinal < doneOrdered.length; ordinal++) {
    loungeSlots[doneOrdered[ordinal]] = ordinal % kLoungeCapacity;
  }

  final actors = <OfficeActor>[manager];
  for (final id in taskIds) {
    final activity = activities[id];
    final loungeSlot = loungeSlots[id];
    if (activity == null && loungeSlot == null) continue;
    final task = tasks[id]!;
    final rank = ranks[id]!;
    final stream = task.status == 'running'
        ? live[task.taskId] ?? live[id]
        : null;
    final eventModel = taskEvents[id]?.payload['model'];
    final model = [
      task.assignedModel,
      stream?.model ?? '',
      if (eventModel is String) eventModel,
      task.requestedModel,
    ].firstWhere((model) => model.isNotEmpty, orElse: () => '');
    if (activity == null) {
      actors.add(
        OfficeActor(
          id: _actorId(id),
          rank: rank,
          taskId: id,
          title: task.title,
          role: task.role,
          model: model,
          provider: _provider(model),
          zone: OfficeZone.lounge,
          deskSlot: loungeSlot,
          activity: OfficeActivity.done,
          tone: OfficeTone.done,
        ),
      );
      continue;
    }
    actors.add(
      OfficeActor(
        id: _actorId(id),
        rank: rank,
        taskId: id,
        title: task.title,
        role: task.role,
        model: model,
        provider: _provider(model),
        zone: switch (activity) {
          OfficeActivity.receivingBrief => OfficeZone.managerRoom,
          OfficeActivity.blocked => OfficeZone.lobby,
          _ => _homeZone(task, rank),
        },
        deskSlot: slots[id],
        activity: activity,
        tone: _tone(activity),
        visitActorId: visits[id],
        action: activity == OfficeActivity.working ? _liveAction(stream) : '',
      ),
    );
  }

  final assistants = <OfficeActor>[
    for (final actor in actors)
      if (actor.zone != OfficeZone.lounge)
        for (final id
            in (assistantsOf[actor.rank == OfficeRank.manager
                        ? actor.id
                        : actor.taskId] ??
                    const <String>[])
                .where((id) => id.isNotEmpty)
                .toSet()
                .toList()
              ..sort())
          OfficeActor(
            id: 'assistant:${Uri.encodeComponent(actor.id)}:$id',
            rank: OfficeRank.assistant,
            taskId: actor.taskId,
            title: id,
            role: 'assistant',
            model: '',
            provider: '',
            zone: actor.zone,
            activity: OfficeActivity.idle,
            tone: OfficeTone.off,
            assistantOf: actor.id,
          ),
  ];

  final allActors = List<OfficeActor>.unmodifiable([...actors, ...assistants]);
  final loungeCount = allActors
      .where((actor) => actor.zone == OfficeZone.lounge)
      .length;

  return OfficeScene(
    actors: allActors,
    lobbyQueueCount: lobbyQueueCount,
    doneCount: done.length,
    overflowCount: overflowCount,
    runningCount: plan.runningCount,
    totalCount: plan.lockTotalCount,
    planStatus: plan.status,
    locked: coordinatorLocked,
    pendingDecision: pendingDecision,
    loungeCount: loungeCount,
  );
}
