import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_layer.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_sprite.dart';
import 'package:muop_agent/features/office_map/presentation/office_floor_painter.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';
import 'package:muop_agent/features/office_map/presentation/office_map_view.dart';

/// Kiểm thử tích hợp các chuyển trạng thái của quy trình công ty trong chế độ
/// Văn phòng, dựng từ màn [PmPlanMapScreen] với dữ liệu PmPlan/PmEvent giả.

const _planId = 'p1';
const _conversationId = 'c1';
const _toggle = ValueKey('pm-plan-map-view-toggle');
const _graph = ValueKey('pm-plan-map-viewer');
const _sizes = [Size(1280, 800), Size(360, 640)];

String _sizeLabel(Size size) => '${size.width.toInt()}x${size.height.toInt()}';

// ---------------------------------------------------------------------------
// Dữ liệu giả
// ---------------------------------------------------------------------------

Map<String, dynamic> _task(
  String id,
  String status, {
  String role = 'frontend',
  List<String> deps = const [],
  String complexity = 'medium',
}) => {
  'id': id,
  'taskId': 'worker-$id',
  'title': 'Việc $id',
  'role': role,
  'status': status,
  'dependsOn': deps,
  'estimatedComplexity': complexity,
};

Map<String, dynamic> _plan(String status, List<Map<String, dynamic>> tasks) => {
  'planId': _planId,
  'rootConversationId': _conversationId,
  'parentConversationId': _conversationId,
  'goal': 'Kiểm thử văn phòng',
  'status': status,
  'tasks': tasks,
};

Map<String, dynamic> _event(
  int seq,
  String kind, [
  Map<String, dynamic> payload = const {},
]) => {
  'seq': seq,
  'planId': _planId,
  'parentConversationId': _conversationId,
  'kind': kind,
  'createdAt': '2026-12-29T10:00:${seq.toString().padLeft(2, '0')}Z',
  'payload': payload,
};

Map<String, dynamic> _started(int seq, String id) =>
    _event(seq, 'task_started', {'planTaskId': id});

Map<String, dynamic> _completed(int seq, String id) =>
    _event(seq, 'task_completed', {'planTaskId': id});

class _Repo extends DelegationRepository {
  _Repo(this.plan);

  Map<String, dynamic> plan;
  final List<Map<String, dynamic>> events = [];

  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async => PmPlan.fromJson(plan);

  @override
  Future<PmEventsResponse> fetchEvents(
    String address, {
    required String parentConversationId,
  }) async => PmEventsResponse(
    ok: true,
    events: [for (final e in events) PmEvent.fromJson(e)],
  );

  @override
  Future<List<String>> fetchAvailableModels(String address) async => const [];
}

/// Dựng màn PM, chuyển sang chế độ Văn phòng và đẩy plan/event qua stream như
/// socket thật (đồng thời cập nhật kho giả để lần đối soát luôn khớp).
class _Office {
  _Office(
    this.tester,
    this.size, {
    bool? reduceMotion,
    required Map<String, dynamic> initial,
  }) : reduceMotion = reduceMotion ?? size.width < 600,
       repo = _Repo(initial),
       _initial = initial;

  final WidgetTester tester;
  final Size size;
  final bool reduceMotion;
  final _Repo repo;
  final Map<String, dynamic> _initial;
  final _plans = StreamController<dynamic>.broadcast();
  final _events = StreamController<dynamic>.broadcast();
  final _children = StreamController<dynamic>.broadcast();

  Future<void> mount() async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(_plans.close);
    addTearDown(_events.close);
    addTearDown(_children.close);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: kDefaultThemeSeed,
          brightness: Brightness.dark,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(disableAnimations: reduceMotion),
          child: child!,
        ),
        home: PmPlanMapScreen(
          serverAddress: '',
          initialPlan: PmPlan.fromJson(_initial),
          repository: repo,
          planStream: _plans.stream,
          eventStream: _events.stream,
          childStream: _children.stream,
          connectEvents: const Stream.empty(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder segment(String label) =>
      find.descendant(of: find.byKey(_toggle), matching: find.text(label));

  Future<void> openOffice() async {
    await tester.tap(segment('Văn phòng'));
    await tester.pumpAndSettle();
    expect(find.byType(OfficeMapView), findsOneWidget);
  }

  Future<void> openGraph() async {
    await tester.tap(find.byKey(const ValueKey('office-hud-graph-button')));
    await tester.pumpAndSettle();
    expect(find.byType(OfficeMapView), findsNothing);
    expect(find.byKey(_graph), findsOneWidget);
  }

  /// Đẩy kế hoạch và/hoặc sự kiện mới như máy chủ vừa xác nhận.
  Future<void> send({
    Map<String, dynamic>? plan,
    List<Map<String, dynamic>> events = const [],
    bool settle = true,
  }) async {
    if (plan != null) {
      repo.plan = plan;
      _plans.add({'plan': plan});
    }
    for (final event in events) {
      repo.events.add(event);
      _events.add({'parentConversationId': _conversationId, 'event': event});
    }
    await tester.pump();
    await tester.pump();
    if (settle) await tester.pumpAndSettle();
  }

  OfficeMapView get view =>
      tester.widget<OfficeMapView>(find.byType(OfficeMapView));

  OfficeScene get scene => view.scene;

  OfficeActor get manager =>
      scene.actors.singleWhere((a) => a.rank == OfficeRank.manager);

  OfficeActor actor(String taskId) =>
      scene.actors.singleWhere((a) => a.id == 'task:$taskId');

  bool hasActor(String taskId) =>
      scene.actors.any((a) => a.id == 'task:$taskId');

  Iterable<OfficeActor> get workers =>
      scene.actors.where((a) => a.rank != OfficeRank.manager);

  Map<String, Offset> get targets =>
      resolveOfficeActorTargets(OfficeLayout(), scene);

  Offset targetOf(String actorId) => targets[actorId]!;

  bool inZone(Offset grid, OfficeZone zone) =>
      OfficeLayout().zoneRect(zone).contains(grid);

  Finder actorWidget(String taskId) =>
      find.byKey(ValueKey('office-actor-task:$taskId'));

  Finder get managerWidget =>
      find.byKey(const ValueKey('office-actor-manager'));

  /// Nhãn tên phòng chìm trên sàn (không còn ghim to giữa phòng).
  String zoneLabel(OfficeZone zone) {
    final paint = tester.widget<CustomPaint>(
      find.byKey(const ValueKey('office-floor-paint')),
    );
    return (paint.painter! as OfficeFloorPainter).zoneLabels[zone]!;
  }

  Finder get lockedBanner => find.byKey(const ValueKey('office-locked-banner'));

  void expectClean() {
    expect(tester.takeException(), isNull);
    expect(find.byType(OfficeMapView), findsOneWidget);
  }
}

Future<_Office> _openOffice(
  WidgetTester tester,
  Size size,
  Map<String, dynamic> initial, {
  bool? reduceMotion,
}) async {
  final office = _Office(
    tester,
    size,
    initial: initial,
    reduceMotion: reduceMotion,
  );
  await office.mount();
  await office.openOffice();
  return office;
}

// ---------------------------------------------------------------------------
// Kiểm thử
// ---------------------------------------------------------------------------

void main() {
  for (final size in _sizes) {
    final label = _sizeLabel(size);

    group('Văn phòng $label', () {
      testWidgets('(1) pending_approval: trưởng phòng ở phòng họp', (
        tester,
      ) async {
        final office = await _openOffice(
          tester,
          size,
          _plan('pending_approval', [
            _task('T1', 'planned'),
            _task('T2', 'planned', deps: ['T1']),
          ]),
        );

        expect(office.manager.zone, OfficeZone.meetingRoom);
        expect(office.manager.activity, OfficeActivity.waiting);
        expect(
          office.inZone(
            office.targetOf(office.manager.id),
            OfficeZone.meetingRoom,
          ),
          isTrue,
        );
        expect(office.managerWidget, findsOneWidget);
        // Chưa có nhân viên nào vào văn phòng, các việc xếp hàng ở sảnh chờ.
        expect(office.workers, isEmpty);
        expect(office.scene.lobbyQueueCount, 2);
        expect(office.scene.locked, isFalse);
        expect(office.lockedBanner, findsNothing);
        expect(office.zoneLabel(OfficeZone.lobby), contains('2'));
        expect(office.view.planStatusLabel, 'Chờ duyệt');

        // Duyệt xong: trưởng phòng rời phòng họp về phòng của mình.
        await office.send(
          plan: _plan('executing', [
            _task('T1', 'running'),
            _task('T2', 'queued', deps: ['T1']),
          ]),
        );
        expect(office.manager.zone, OfficeZone.managerRoom);
        expect(
          office.inZone(
            office.targetOf(office.manager.id),
            OfficeZone.managerRoom,
          ),
          isTrue,
        );
        office.expectClean();
      });

      testWidgets(
        '(2) task_started: nhân viên đến phòng trưởng phòng rồi về bàn',
        (tester) async {
          final office = await _openOffice(
            tester,
            size,
            _plan('executing', [_task('T1', 'queued')]),
          );
          expect(office.hasActor('T1'), isFalse);
          expect(office.scene.lobbyQueueCount, 1);

          // Máy chủ xác nhận task chạy nhưng chưa có task_started: nhận việc.
          await office.send(plan: _plan('executing', [_task('T1', 'running')]));
          final brief = office.actor('T1');
          expect(brief.rank, OfficeRank.staff);
          expect(brief.activity, OfficeActivity.receivingBrief);
          expect(brief.zone, OfficeZone.managerRoom);
          expect(brief.visitActorId, 'manager');
          expect(
            office.inZone(office.targetOf(brief.id), OfficeZone.managerRoom),
            isTrue,
          );
          expect(office.scene.lobbyQueueCount, 0);
          expect(office.actorWidget('T1'), findsOneWidget);
          final briefPosition = tester.getTopLeft(office.actorWidget('T1'));

          // task_started: nhân viên về bàn ở khu lập trình và làm việc.
          await office.send(events: [_started(1, 'T1')]);
          final working = office.actor('T1');
          expect(working.activity, OfficeActivity.working);
          expect(working.tone, OfficeTone.on);
          expect(working.zone, OfficeZone.codingFloor);
          expect(working.deskSlot, isNotNull);
          expect(
            office.inZone(office.targetOf(working.id), OfficeZone.codingFloor),
            isTrue,
          );
          expect(
            tester.getTopLeft(office.actorWidget('T1')),
            isNot(briefPosition),
          );
          expect(find.byKey(const ValueKey('office-desk-T1')), findsOneWidget);
          office.expectClean();
        },
      );

      testWidgets(
        '(3) task phụ thuộc leader: leader đi giao việc cho cấp dưới',
        (tester) async {
          final office = await _openOffice(
            tester,
            size,
            _plan('executing', [
              _task('L1', 'queued', role: 'lead'),
              _task('S1', 'queued', deps: ['L1']),
            ]),
          );

          // Leader đã chạy và làm việc tại bàn của mình.
          await office.send(
            plan: _plan('executing', [
              _task('L1', 'running', role: 'lead'),
              _task('S1', 'queued', deps: ['L1']),
            ]),
            events: [_started(1, 'L1')],
          );
          expect(office.actor('L1').rank, OfficeRank.leader);
          expect(office.actor('L1').activity, OfficeActivity.working);
          expect(office.hasActor('S1'), isFalse);

          // Cấp dưới được giao việc: leader đi tới bàn cấp dưới, không phải
          // cấp dưới chạy về phòng trưởng phòng.
          await office.send(
            plan: _plan('executing', [
              _task('L1', 'running', role: 'lead'),
              _task('S1', 'running', deps: ['L1']),
            ]),
          );
          final leader = office.actor('L1');
          final staff = office.actor('S1');
          expect(leader.activity, OfficeActivity.handingOver);
          expect(leader.visitActorId, staff.id);
          expect(staff.activity, OfficeActivity.receivingBrief);
          expect(staff.visitActorId, leader.id);
          final staffDesk = office.targetOf(staff.id);
          final leaderTarget = office.targetOf(leader.id);
          expect(office.inZone(staffDesk, OfficeZone.codingFloor), isTrue);
          expect(office.inZone(leaderTarget, OfficeZone.codingFloor), isTrue);
          expect((leaderTarget - staffDesk).distance, lessThan(1.6));
          expect(office.actorWidget('L1'), findsOneWidget);
          expect(office.actorWidget('S1'), findsOneWidget);

          // Cấp dưới bắt đầu: leader về bàn riêng, hai bàn tách rời.
          await office.send(events: [_started(2, 'S1')]);
          expect(office.actor('L1').activity, OfficeActivity.working);
          expect(office.actor('S1').activity, OfficeActivity.working);
          expect(office.actor('L1').visitActorId, isNull);
          expect(
            (office.targetOf('task:L1') - office.targetOf('task:S1')).distance,
            greaterThan(0.5),
          );
          office.expectClean();
        },
      );

      testWidgets(
        '(4) nhân viên completed rồi QC inspecting đi tới bàn nhân viên',
        (tester) async {
          final office = await _openOffice(
            tester,
            size,
            _plan('executing', [
              _task('T1', 'running'),
              _task('T2', 'queued', role: 'test', deps: ['T1']),
            ]),
          );
          await office.send(events: [_started(1, 'T1')]);
          expect(office.actor('T1').activity, OfficeActivity.working);

          // Nhân viên xong nhưng QC chưa chạy: chờ được kiểm tra.
          await office.send(
            plan: _plan('executing', [
              _task('T1', 'completed'),
              _task('T2', 'queued', role: 'test', deps: ['T1']),
            ]),
            events: [_completed(2, 'T1')],
          );
          expect(office.actor('T1').activity, OfficeActivity.awaitingReview);
          expect(office.hasActor('T2'), isFalse);
          expect(office.scene.lobbyQueueCount, 1);

          // QC bắt đầu: đi tới bàn nhân viên để kiểm tra.
          await office.send(
            plan: _plan('executing', [
              _task('T1', 'completed'),
              _task('T2', 'running', role: 'test', deps: ['T1']),
            ]),
            events: [_started(3, 'T2')],
          );
          final qc = office.actor('T2');
          expect(qc.rank, OfficeRank.qc);
          expect(qc.activity, OfficeActivity.inspecting);
          expect(qc.visitActorId, 'task:T1');
          expect(qc.zone, OfficeZone.qcRoom);
          final desk = office.targetOf('task:T1');
          final qcTarget = office.targetOf(qc.id);
          expect(office.inZone(desk, OfficeZone.codingFloor), isTrue);
          expect(office.inZone(qcTarget, OfficeZone.codingFloor), isTrue);
          expect((qcTarget - desk).distance, lessThan(1.6));
          expect(office.actorWidget('T2'), findsOneWidget);

          // QC xong: cả hai đi vào phòng giải trí với trạng thái "đã xong".
          await office.send(
            plan: _plan('executing', [
              _task('T1', 'completed'),
              _task('T2', 'completed', role: 'test', deps: ['T1']),
            ]),
            events: [_completed(4, 'T2')],
          );
          expect(office.workers, hasLength(2));
          // Chờ nhân viên đi hết đoạn đường từ bàn làm việc sang phòng giải trí.
          await tester.pump(const Duration(seconds: 3));
          final loungeSpotPoints = {
            for (final s in OfficeLayout().loungeSpots) s.point,
          };
          final seenLoungePoints = <Offset>{};
          for (final id in ['T1', 'T2']) {
            final rested = office.actor(id);
            expect(rested.zone, OfficeZone.lounge, reason: id);
            expect(rested.activity, OfficeActivity.done, reason: id);
            expect(rested.tone, OfficeTone.done, reason: id);
            final target = office.targetOf(rested.id);
            expect(
              office.inZone(target, OfficeZone.lounge),
              isTrue,
              reason: id,
            );
            expect(loungeSpotPoints.contains(target), isTrue, reason: id);
            expect(seenLoungePoints.add(target), isTrue, reason: id);
            final sprite = tester.widget<OfficeActorSprite>(
              find.descendant(
                of: office.actorWidget(id),
                matching: find.byType(OfficeActorSprite),
              ),
            );
            expect(sprite.loungeAction, isNotNull, reason: id);
          }
          expect(office.scene.loungeCount, 2);
          expect(office.scene.doneCount, 2);
          office.expectClean();
        },
      );

      testWidgets('(5) QC test_failed: QC đi báo lỗi về phòng trưởng phòng', (
        tester,
      ) async {
        final office = await _openOffice(
          tester,
          size,
          _plan('executing', [
            _task('T1', 'completed'),
            _task('T2', 'running', role: 'test', deps: ['T1']),
          ]),
        );
        await office.send(events: [_started(1, 'T2')]);
        expect(office.actor('T2').activity, OfficeActivity.inspecting);

        await office.send(
          plan: _plan('executing', [
            _task('T1', 'completed'),
            _task('T2', 'failed', role: 'test', deps: ['T1']),
          ]),
          events: [
            _event(2, 'task_failed', {
              'planTaskId': 'T2',
              'failureKind': 'test_failed',
              'error': 'Có test đỏ',
            }),
          ],
        );
        final qc = office.actor('T2');
        expect(qc.activity, OfficeActivity.reporting);
        expect(qc.tone, OfficeTone.failed);
        expect(qc.visitActorId, 'manager');
        expect(
          office.inZone(office.targetOf(qc.id), OfficeZone.managerRoom),
          isTrue,
        );
        // Nhân viên vẫn chờ kết quả kiểm tra tại bàn.
        expect(office.actor('T1').activity, OfficeActivity.awaitingReview);
        expect(office.actorWidget('T2'), findsOneWidget);
        office.expectClean();
      });

      testWidgets(
        '(6) decision_required: trưởng phòng có chỉ báo chờ quyết định',
        (tester) async {
          final office = await _openOffice(
            tester,
            size,
            _plan('executing', [
              _task('T1', 'running'),
              _task('T2', 'queued', deps: ['T1']),
            ]),
          );
          await office.send(events: [_started(1, 'T1')]);
          expect(office.scene.planStatus, 'executing');
          expect(office.scene.locked, isTrue);
          expect(office.scene.pendingDecision, isFalse);
          expect(office.manager.activity, OfficeActivity.idle);
          expect(office.manager.zone, OfficeZone.managerRoom);
          expect(office.lockedBanner, findsOneWidget);

          await office.send(
            plan: _plan('executing', [
              _task('T1', 'failed'),
              _task('T2', 'queued', deps: ['T1']),
            ]),
            events: [
              _event(2, 'task_failed', {
                'planTaskId': 'T1',
                'failureKind': 'crash',
              }),
              _event(3, 'decision_required', {
                'pending': [
                  {'planTaskId': 'T1', 'failureKind': 'crash'},
                ],
              }),
            ],
          );
          expect(office.scene.locked, isTrue);
          expect(office.scene.pendingDecision, isTrue);
          expect(office.manager.activity, OfficeActivity.waiting);
          expect(office.manager.zone, OfficeZone.managerRoom);
          expect(office.actor('T1').activity, OfficeActivity.failed);
          expect(office.actor('T1').tone, OfficeTone.failed);
          expect(office.lockedBanner, findsOneWidget);

          await office.send(
            plan: _plan('executing', [
              _task('T1', 'running'),
              _task('T2', 'queued', deps: ['T1']),
            ]),
            events: [_started(4, 'T1')],
          );
          expect(office.scene.locked, isTrue);
          expect(office.scene.pendingDecision, isFalse);
          expect(office.manager.activity, OfficeActivity.idle);
          expect(office.manager.zone, OfficeZone.managerRoom);
          expect(office.lockedBanner, findsOneWidget);
          office.expectClean();
        },
      );

      testWidgets(
        '(7) verify_requested: trưởng phòng sang phòng QC kiểm chứng',
        (tester) async {
          final office = await _openOffice(
            tester,
            size,
            _plan('executing', [_task('T1', 'running')]),
          );
          await office.send(events: [_started(1, 'T1')]);
          await office.send(
            plan: _plan('executing', [_task('T1', 'completed')]),
            events: [
              _completed(2, 'T1'),
              _event(3, 'verify_requested', {'round': 1, 'maxVerifyRounds': 3}),
            ],
          );
          expect(office.manager.activity, OfficeActivity.inspecting);
          expect(office.manager.zone, OfficeZone.qcRoom);
          expect(
            office.inZone(
              office.targetOf(office.manager.id),
              OfficeZone.qcRoom,
            ),
            isTrue,
          );

          // Máy chủ chuyển plan sang verifying: vẫn giữ nguyên.
          await office.send(
            plan: _plan('verifying', [_task('T1', 'completed')]),
          );
          expect(office.manager.activity, OfficeActivity.inspecting);
          expect(office.manager.zone, OfficeZone.qcRoom);
          expect(office.view.planStatusLabel, 'Đang kiểm chứng');
          expect(office.lockedBanner, findsOneWidget);
          office.expectClean();
        },
      );

      testWidgets('(8) plan_closed: trưởng phòng về phòng, mở khoá chat', (
        tester,
      ) async {
        final office = await _openOffice(
          tester,
          size,
          _plan('verifying', [_task('T1', 'completed')]),
        );
        await office.send(
          events: [
            _completed(1, 'T1'),
            _event(2, 'verify_requested', {'round': 1}),
          ],
        );
        expect(office.manager.zone, OfficeZone.qcRoom);
        expect(office.lockedBanner, findsOneWidget);

        await office.send(
          plan: _plan('completed', [_task('T1', 'completed')]),
          events: [
            _event(3, 'plan_closed', {'verdict': 'pass'}),
          ],
        );
        expect(office.manager.activity, OfficeActivity.idle);
        expect(office.manager.zone, OfficeZone.managerRoom);
        expect(office.scene.locked, isFalse);
        expect(office.scene.pendingDecision, isFalse);
        expect(office.scene.planStatus, 'completed');
        expect(office.scene.doneCount, 1);
        expect(office.scene.loungeCount, 1);
        expect(office.workers, hasLength(1));
        expect(office.actor('T1').zone, OfficeZone.lounge);
        expect(office.actor('T1').activity, OfficeActivity.done);
        expect(office.view.planStatusLabel, 'Hoàn tất 1/1');
        expect(office.lockedBanner, findsNothing);
        office.expectClean();
      });

      testWidgets('(9) superseded/skipped/cancelled không tạo nhân vật', (
        tester,
      ) async {
        final office = await _openOffice(
          tester,
          size,
          _plan('executing', [
            _task('T1', 'superseded'),
            _task('T2', 'skipped'),
            _task('T3', 'cancelled'),
            _task('T4', 'running'),
          ]),
        );
        await office.send(
          events: [
            _event(1, 'task_superseded', {
              'planTaskId': 'T1',
              'replacementPlanTaskId': 'T4',
            }),
            _event(2, 'task_skipped', {'planTaskId': 'T2'}),
            _event(3, 'task_cancelled', {'planTaskId': 'T3'}),
            _started(4, 'T4'),
          ],
        );
        for (final id in ['T1', 'T2', 'T3']) {
          expect(office.hasActor(id), isFalse, reason: id);
          expect(office.actorWidget(id), findsNothing, reason: id);
          expect(
            find.byKey(ValueKey('office-desk-$id')),
            findsNothing,
            reason: id,
          );
        }
        expect(office.hasActor('T4'), isTrue);
        expect(office.workers.length, 1);
        expect(office.scene.lobbyQueueCount, 0);
        expect(office.scene.doneCount, 0);
        expect(office.scene.overflowCount, 0);
        office.expectClean();
      });

      testWidgets('(10) 100 task: tối đa 12 bàn, phần còn lại thành badge', (
        tester,
      ) async {
        final office = await _openOffice(
          tester,
          size,
          _plan('executing', [_task('T001', 'queued')]),
        );

        final tasks = [
          for (var i = 1; i <= 40; i++)
            _task('T${i.toString().padLeft(3, '0')}', 'running'),
          for (var i = 41; i <= 70; i++)
            _task('T${i.toString().padLeft(3, '0')}', 'queued'),
          for (var i = 71; i <= 100; i++)
            _task('T${i.toString().padLeft(3, '0')}', 'completed'),
        ];
        await office.send(
          plan: _plan('executing', tasks),
          events: [
            for (var i = 1; i <= 40; i++)
              _started(i, 'T${i.toString().padLeft(3, '0')}'),
          ],
        );

        final activeWorkers = office.workers
            .where((a) => a.zone != OfficeZone.lounge)
            .toList();
        final loungeWorkers = office.workers
            .where((a) => a.zone == OfficeZone.lounge)
            .toList();
        expect(activeWorkers.length, kMaxDesks);
        expect(loungeWorkers.length, kLoungeCapacity);
        expect(office.workers.length, kMaxDesks + kLoungeCapacity);
        final slots = activeWorkers.map((a) => a.deskSlot).toList();
        expect(slots.every((slot) => slot != null), isTrue);
        expect(slots.toSet().length, kMaxDesks);
        expect(slots.every((slot) => slot! < kMaxDesks), isTrue);
        final loungeSlots = loungeWorkers.map((a) => a.deskSlot).toList();
        expect(loungeSlots.every((slot) => slot != null), isTrue);
        expect(loungeSlots.toSet().length, kLoungeCapacity);
        expect(
          loungeWorkers.every((a) => a.activity == OfficeActivity.done),
          isTrue,
        );
        expect(office.scene.loungeCount, kLoungeCapacity);
        expect(office.scene.overflowCount, 28);
        expect(office.scene.lobbyQueueCount, 30);
        expect(office.scene.doneCount, 30);
        expect(office.scene.runningCount, 40);
        expect(office.scene.totalCount, 100);

        // Giao diện: không quá 12 bàn bấm được, badge hàng chờ và xong hiển thị.
        final desks = find.byWidgetPredicate(
          (w) =>
              w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith('office-desk-'),
        );
        expect(desks.evaluate().length, kMaxDesks);
        expect(
          find.byKey(const ValueKey('office-overflow-badge')),
          findsOneWidget,
        );
        expect(find.text('+28 việc khác'), findsOneWidget);
        expect(office.zoneLabel(OfficeZone.lobby), contains('30'));
        expect(office.zoneLabel(OfficeZone.docsRoom), contains('30'));

        // Mọi nhân vật đều có điểm đến hợp lệ trong văn phòng; 8 cư dân phòng
        // giải trí đứng tại 8 spot khác nhau và đều có hoạt động giải trí.
        await tester.pump(const Duration(seconds: 3));
        final layout = OfficeLayout();
        final loungeSpotPoints = {for (final s in layout.loungeSpots) s.point};
        final loungePoints = <Offset>{};
        for (final actor in office.scene.actors) {
          expect(office.targets.containsKey(actor.id), isTrue);
          if (actor.zone == OfficeZone.lounge) {
            final pt = office.targetOf(actor.id);
            expect(loungeSpotPoints.contains(pt), isTrue, reason: actor.id);
            expect(loungePoints.add(pt), isTrue, reason: actor.id);
            final sprite = tester.widget<OfficeActorSprite>(
              find.descendant(
                of: office.actorWidget(actor.taskId),
                matching: find.byType(OfficeActorSprite),
              ),
            );
            expect(sprite.loungeAction, isNotNull, reason: actor.id);
          }
        }
        expect(loungePoints.length, kLoungeCapacity);
        office.expectClean();
      });

      testWidgets('(11) reduceMotion bật: cảnh đổi ngay, không hoạt cảnh', (
        tester,
      ) async {
        final office = await _openOffice(
          tester,
          size,
          _plan('executing', [_task('T1', 'running')]),
          reduceMotion: true,
        );
        // Nhân viên đang nhận việc tại phòng trưởng phòng.
        final before = tester.getTopLeft(office.actorWidget('T1'));

        // Chỉ pump 2 khung (không settle): vị trí phải về đích ngay.
        await office.send(events: [_started(1, 'T1')], settle: false);
        expect(office.actor('T1').activity, OfficeActivity.working);
        final immediate = tester.getTopLeft(office.actorWidget('T1'));
        expect(immediate, isNot(before));
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(office.actorWidget('T1')), immediate);

        // Đổi sang Đồ thị rồi về Văn phòng cũng tức thời, không fade.
        await tester.tap(find.byKey(const ValueKey('office-hud-graph-button')));
        await tester.pump();
        expect(find.byKey(_graph), findsOneWidget);
        expect(find.byType(OfficeMapView), findsNothing);
        await tester.tap(office.segment('Văn phòng'));
        await tester.pump();
        expect(find.byType(OfficeMapView), findsOneWidget);
        expect(find.byKey(_graph), findsNothing);
        expect(
          find.ancestor(
            of: find.byType(OfficeMapView),
            matching: find.byWidgetPredicate(
              (w) => w is FadeTransition && w.opacity.value < 1,
            ),
          ),
          findsNothing,
        );
        office.expectClean();
      });

      testWidgets('(11b) reduceMotion tắt: nhân vật di chuyển có hoạt cảnh', (
        tester,
      ) async {
        final office = await _openOffice(
          tester,
          size,
          _plan('executing', [_task('T1', 'running')]),
          reduceMotion: false,
        );
        await office.send(events: [_started(1, 'T1')], settle: false);
        final moving = tester.getTopLeft(office.actorWidget('T1'));
        await tester.pumpAndSettle();
        final arrived = tester.getTopLeft(office.actorWidget('T1'));
        // Đối chứng: khi cho phép chuyển động, nhân vật còn đang đi lúc đầu.
        expect(arrived, isNot(moving));
        office.expectClean();
      });

      testWidgets('(12) đổi Đồ thị/Văn phòng giữ nguyên trạng thái', (
        tester,
      ) async {
        final office = await _openOffice(
          tester,
          size,
          _plan('executing', [
            _task('T1', 'running'),
            _task('T2', 'queued', role: 'test', deps: ['T1']),
          ]),
        );
        await office.send(events: [_started(1, 'T1')]);
        final actorsBefore = List<OfficeActor>.of(office.scene.actors);
        final labelBefore = office.view.planStatusLabel;
        expect(office.actor('T1').activity, OfficeActivity.working);

        await office.openGraph();
        expect(find.byKey(const ValueKey('pm-plan-node-T1')), findsOneWidget);
        expect(find.byKey(const ValueKey('pm-plan-node-T2')), findsOneWidget);

        // Khi đang ở Đồ thị, máy chủ vẫn gửi thêm: nhân viên xong, QC bắt đầu.
        await office.send(
          plan: _plan('executing', [
            _task('T1', 'completed'),
            _task('T2', 'running', role: 'test', deps: ['T1']),
          ]),
          events: [_completed(2, 'T1'), _started(3, 'T2')],
        );
        await office.openOffice();
        expect(office.actor('T1').activity, OfficeActivity.awaitingReview);
        expect(office.actor('T2').activity, OfficeActivity.inspecting);
        expect(office.actor('T2').visitActorId, 'task:T1');

        // Qua lại lần nữa mà không có dữ liệu mới: cảnh y nguyên.
        final actorsMid = List<OfficeActor>.of(office.scene.actors);
        await office.openGraph();
        await office.openOffice();
        expect(listEquals(office.scene.actors, actorsMid), isTrue);
        expect(listEquals(actorsMid, actorsBefore), isFalse);
        expect(office.view.planStatusLabel, isNot(labelBefore));
        expect(office.lockedBanner, findsOneWidget);
        office.expectClean();
      });
    });
  }
}
