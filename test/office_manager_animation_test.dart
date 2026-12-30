import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/domain/office_scene.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_layer.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_sprite.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';
import 'package:muop_agent/features/office_map/presentation/office_lounge_planner.dart';
import 'package:muop_agent/features/office_map/presentation/office_map_view.dart';

PmPlan _plan({
  String status = 'executing',
  List<PmPlanTask> tasks = const [],
}) => PmPlan(
  planId: 'plan-1',
  rootConversationId: 'root-1',
  parentConversationId: 'parent-1',
  projectPath: '/tmp/demo',
  goal: 'Kiểm tra hoạt ảnh trưởng phòng',
  status: status,
  tasks: tasks,
);

ChatTurnStreamState _coordStream({
  String conversationId = 'root-1',
  String step = 'thinking',
  String text = '',
  bool running = true,
  String model = 'claude-cli:claude-sonnet-5-5-high',
}) => ChatTurnStreamState(
  conversationId: conversationId,
  projectPath: '/tmp/demo',
  userPrompt: 'Điều phối kế hoạch',
  streamingText: text,
  isRunning: running,
  activeStepType: step,
  startedAt: DateTime.fromMillisecondsSinceEpoch(0),
  model: model,
);

OfficeActor _managerActor({
  OfficeActivity activity = OfficeActivity.idle,
  OfficeZone zone = OfficeZone.managerRoom,
  OfficeTone tone = OfficeTone.off,
  String action = '',
  String model = 'claude-cli:claude-sonnet-5-5',
  String provider = 'claude-cli',
}) => OfficeActor(
  id: 'manager',
  rank: OfficeRank.manager,
  taskId: '',
  title: 'Trưởng phòng',
  role: 'coordinator',
  model: model,
  provider: provider,
  zone: zone,
  activity: activity,
  tone: tone,
  action: action,
);

Widget _wrap({
  required Widget child,
  Size size = const Size(1280, 800),
  Brightness brightness = Brightness.dark,
  bool disableAnimations = false,
}) => MaterialApp(
  theme: buildAppTheme(seedColor: kDefaultThemeSeed, brightness: brightness),
  home: MediaQuery(
    data: MediaQueryData(size: size, disableAnimations: disableAnimations),
    child: Scaffold(body: child),
  ),
);

Future<Uint8List> _renderSpriteBytes({
  required OfficeActor actor,
  OfficeManagerIdleAction? managerIdleAction,
  bool faceLeft = false,
  double phase = 0.0,
  bool isDark = true,
  double size = 52.0,
}) async {
  final theme = buildAppTheme(
    seedColor: kDefaultThemeSeed,
    brightness: isDark ? Brightness.dark : Brightness.light,
  );
  final status = isDark ? AppStatusColors.dark : AppStatusColors.light;
  final phaseNotifier = ValueNotifier<double>(phase);
  final painter = OfficeActorSpritePainter(
    actor: actor,
    phase: phaseNotifier,
    scheme: theme.colorScheme,
    status: status,
    isDark: isDark,
    managerIdleAction: managerIdleAction,
    faceLeft: faceLeft,
  );

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final beforeSaves = canvas.getSaveCount();
  painter.paint(canvas, Size(size, size));
  expect(
    canvas.getSaveCount(),
    beforeSaves,
    reason: 'save/restore phải cân bằng cho $managerIdleAction',
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(size.ceil(), size.ceil());
  final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  picture.dispose();
  phaseNotifier.dispose();
  return byteData!.buffer.asUint8List();
}

class _FakeDelegationRepo extends DelegationRepository {
  const _FakeDelegationRepo(this.plan);

  final PmPlan plan;

  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async => plan;

  @override
  Future<PmEventsResponse> fetchEvents(
    String address, {
    required String parentConversationId,
  }) async => const PmEventsResponse(ok: true, events: [], nextSeq: 0);

  @override
  Future<List<String>> fetchAvailableModels(String address) async => const [];
}

void main() {
  group('deriveOfficeScene — trưởng phòng làm việc theo luồng live', () {
    OfficeActor managerOf(OfficeScene scene) =>
        scene.actors.singleWhere((actor) => actor.rank == OfficeRank.manager);

    test(
      'khi coordinatorStream đang chạy: working tại managerRoom + action',
      () {
        for (final entry in {
          'thinking': 'Đang suy luận…',
          'tool': 'Đang gọi công cụ…',
          'tool_call': 'Đang gọi công cụ…',
          'tool_use': 'Đang gọi công cụ…',
          'background_wait': 'Đang chờ tác vụ nền…',
        }.entries) {
          final scene = deriveOfficeScene(
            _plan(),
            const [],
            coordinatorStream: _coordStream(step: entry.key),
          );
          final mgr = managerOf(scene);
          expect(mgr.zone, OfficeZone.managerRoom);
          expect(mgr.activity, OfficeActivity.working);
          expect(mgr.tone, OfficeTone.on);
          expect(mgr.action, entry.value);
          expect(mgr.model, 'claude-cli:claude-sonnet-5-5-high');
          expect(mgr.provider, 'claude-cli');
        }

        final textScene = deriveOfficeScene(
          _plan(),
          const [],
          coordinatorStream: _coordStream(
            step: 'text',
            text: 'Dòng cũ\n  Đang   kiểm tra\tAPI  \n\n',
          ),
        );
        expect(managerOf(textScene).action, 'Đang kiểm tra API');

        final emptyTextScene = deriveOfficeScene(
          _plan(),
          const [],
          coordinatorStream: _coordStream(step: 'text', text: '   '),
        );
        expect(managerOf(emptyTextScene).action, 'Đang phản hồi…');
      },
    );

    test(
      'khi đang verifying kèm stream: giữ qcRoom/inspecting và vẫn hiện action',
      () {
        final scene = deriveOfficeScene(
          _plan(status: 'verifying'),
          const [],
          coordinatorStream: _coordStream(step: 'tool_use'),
        );
        final mgr = managerOf(scene);
        expect(mgr.zone, OfficeZone.qcRoom);
        expect(mgr.activity, OfficeActivity.inspecting);
        expect(mgr.action, 'Đang gọi công cụ…');
      },
    );

    test(
      'khi stream dừng hoặc interrupted: quay về nghỉ ngơi idle và action rỗng',
      () {
        final stopped = deriveOfficeScene(
          _plan(),
          const [],
          coordinatorStream: _coordStream(running: false),
        );
        expect(managerOf(stopped).activity, OfficeActivity.idle);
        expect(managerOf(stopped).action, isEmpty);

        final interrupted = deriveOfficeScene(
          _plan(),
          const [],
          coordinatorStream: _coordStream(step: 'interrupted', running: true),
        );
        expect(managerOf(interrupted).activity, OfficeActivity.idle);
        expect(managerOf(interrupted).action, isEmpty);
      },
    );
  });

  group('OfficeLayout.managerIdleSpots & planManagerIdle', () {
    final layout = OfficeLayout();
    final spots = layout.managerIdleSpots;

    test('đủ 4 điểm nghỉ nằm trong phòng trưởng phòng và nối tuyến hợp lệ', () {
      final room = layout.zoneRect(OfficeZone.managerRoom);
      expect(spots, hasLength(4));
      expect(
        spots.map((s) => s.action).toSet(),
        equals(OfficeManagerIdleAction.values.toSet()),
      );

      for (final spot in spots) {
        expect(room.contains(spot.point), isTrue, reason: '${spot.action}');
        expect((spot.point - layout.managerSeat).distance, greaterThan(0.5));
        final fromDesk = layout.route(layout.managerSeat, spot.point);
        expect(fromDesk.first, layout.managerSeat);
        expect(fromDesk.last, spot.point);
      }

      for (var i = 0; i < spots.length; i++) {
        for (var j = i + 1; j < spots.length; j++) {
          expect(
            (spots[i].point - spots[j].point).distance,
            greaterThan(1.0),
            reason: '${spots[i].action} và ${spots[j].action} quá gần',
          );
          final route = layout.route(spots[i].point, spots[j].point);
          expect(route.length, greaterThanOrEqualTo(2));
        }
      }
    });

    test('planManagerIdle xác định, đi đủ 4 hoạt động mỗi vòng và không lặp liền kề', () {
      expect(planManagerIdle(epoch: 0, spots: const []), isNull);
      expect(
        planManagerIdle(epoch: 5, spots: spots),
        equals(planManagerIdle(epoch: 5, spots: spots.reversed.toList())),
      );

      ManagerIdleAssignment? prev;
      for (var cycle = 0; cycle < 15; cycle++) {
        final seenInCycle = <OfficeManagerIdleAction>{};
        for (var step = 0; step < spots.length; step++) {
          final epoch = cycle * spots.length + step;
          final current = planManagerIdle(epoch: epoch, spots: spots)!;
          if (prev != null) {
            expect(
              current.spot.id,
              isNot(equals(prev.spot.id)),
              reason:
                  'epoch $epoch không được lặp lại spot của epoch ${epoch - 1}',
            );
          }
          seenInCycle.add(current.action);
          prev = current;
        }
        expect(
          seenInCycle,
          equals(OfficeManagerIdleAction.values.toSet()),
          reason: 'vòng $cycle phải đi qua đủ 4 hoạt động nghỉ ngơi',
        );
      }

      // Biên n = 2: không lặp giữa 2 epoch liền kề.
      final two = spots.take(2).toList();
      for (var epoch = 0; epoch < 10; epoch++) {
        expect(
          planManagerIdle(epoch: epoch, spots: two)!.spot.id,
          isNot(equals(planManagerIdle(epoch: epoch + 1, spots: two)!.spot.id)),
        );
      }
    });
  });

  group(
    'OfficeActorSprite — trưởng phòng làm việc máy tính & 4 tư thế NPC',
    () {
      testWidgets(
        'vẽ đủ 4 managerIdleAction và Semantics tiếng Việt ở dark/light',
        (tester) async {
          final handle = tester.ensureSemantics();
          final expectedLabels = <OfficeManagerIdleAction, String>{
            OfficeManagerIdleAction.coffee: 'uống cà phê',
            OfficeManagerIdleAction.window: 'ngắm cảnh cửa sổ',
            OfficeManagerIdleAction.board: 'đứng xem bảng biểu',
            OfficeManagerIdleAction.sofa: 'ngồi sofa nghỉ ngơi',
          };

          for (final brightness in Brightness.values) {
            await tester.pumpWidget(
              _wrap(
                brightness: brightness,
                disableAnimations: true,
                child: Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    for (final action in OfficeManagerIdleAction.values)
                      OfficeActorSprite(
                        key: ValueKey('mgr-${action.name}'),
                        actor: _managerActor(),
                        managerIdleAction: action,
                      ),
                    OfficeActorSprite(
                      key: const ValueKey('mgr-working'),
                      actor: _managerActor(
                        activity: OfficeActivity.working,
                        tone: OfficeTone.on,
                      ),
                    ),
                  ],
                ),
              ),
            );
            await tester.pump();

            for (final entry in expectedLabels.entries) {
              expect(officeManagerIdleActionLabel(entry.key), entry.value);
              expect(
                find.bySemanticsLabel(RegExp(entry.value)),
                findsOneWidget,
                reason: 'Semantics cho ${entry.key} ($brightness)',
              );
            }
            expect(
              find.bySemanticsLabel(RegExp('Đang làm việc')),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);
          }
          handle.dispose();
        },
      );

      test('4 tư thế NPC và tư thế làm việc máy tính vẽ khác nhau và động theo phase', () async {
        final idleMgr = _managerActor();
        final workingMgr = _managerActor(
          activity: OfficeActivity.working,
          tone: OfficeTone.on,
        );

        final plainIdle = await _renderSpriteBytes(actor: idleMgr);
        final working0 = await _renderSpriteBytes(
          actor: workingMgr,
          phase: 0.0,
        );
        final workingMid = await _renderSpriteBytes(
          actor: workingMgr,
          phase: 0.25,
        );
        expect(working0, isNot(equals(plainIdle)));
        expect(workingMid, isNot(equals(working0)));

        final rendered = <OfficeManagerIdleAction, Uint8List>{};
        for (final action in OfficeManagerIdleAction.values) {
          final at0 = await _renderSpriteBytes(
            actor: idleMgr,
            managerIdleAction: action,
            phase: 0.0,
          );
          final atMid = await _renderSpriteBytes(
            actor: idleMgr,
            managerIdleAction: action,
            phase: 0.35,
          );
          final flipped = await _renderSpriteBytes(
            actor: idleMgr,
            managerIdleAction: action,
            faceLeft: true,
          );
          expect(
            at0,
            isNot(equals(plainIdle)),
            reason: '$action phải khác idle mặc định',
          );
          expect(
            atMid,
            isNot(equals(at0)),
            reason: '$action phải có chuyển động theo phase',
          );
          expect(
            flipped,
            isNot(equals(at0)),
            reason: '$action phải lật ngang khi faceLeft',
          );
          rendered[action] = at0;
        }

        final actions = OfficeManagerIdleAction.values;
        for (var i = 0; i < actions.length; i++) {
          for (var j = i + 1; j < actions.length; j++) {
            expect(
              rendered[actions[i]],
              isNot(equals(rendered[actions[j]])),
              reason: '${actions[i]} và ${actions[j]} phải có dáng khác nhau',
            );
          }
        }
      });

      testWidgets(
        'chạy ThrottledTicker cho 4 hành động nghỉ và dừng khi reduceMotion',
        (tester) async {
          for (final action in OfficeManagerIdleAction.values) {
            final mgr = _managerActor();
            await tester.pumpWidget(
              _wrap(
                disableAnimations: false,
                child: Center(
                  child: OfficeActorSprite(
                    actor: mgr,
                    managerIdleAction: action,
                    fps: 10,
                  ),
                ),
              ),
            );
            final painter =
                tester
                        .widget<CustomPaint>(
                          find.byKey(
                            const ValueKey('office-actor-paint-manager'),
                          ),
                        )
                        .painter!
                    as OfficeActorSpritePainter;
            expect(painter.phase.value, 0.0);

            await tester.pump(const Duration(milliseconds: 400));
            expect(
              painter.phase.value,
              greaterThan(0.0),
              reason: '$action phải chạy ticker',
            );

            await tester.pumpWidget(
              _wrap(
                disableAnimations: true,
                child: Center(
                  child: OfficeActorSprite(
                    actor: mgr,
                    managerIdleAction: action,
                    fps: 10,
                  ),
                ),
              ),
            );
            await tester.pump(const Duration(milliseconds: 600));
            final reducedPainter =
                tester
                        .widget<CustomPaint>(
                          find.byKey(
                            const ValueKey('office-actor-paint-manager'),
                          ),
                        )
                        .painter!
                    as OfficeActorSpritePainter;
            expect(reducedPainter.phase.value, 0.0);
            expect(tester.hasRunningAnimations, isFalse);
            expect(tester.binding.hasScheduledFrame, isFalse);
          }
        },
      );
    },
  );

  group('OfficeMapView — bong bóng hành động & NPC trưởng phòng', () {
    OfficeScene sceneWithManager(
      OfficeActor manager, {
      List<OfficeActor> others = const [],
    }) => OfficeScene(
      actors: [manager, ...others],
      lobbyQueueCount: 0,
      doneCount: 0,
      overflowCount: 0,
      runningCount: manager.activity == OfficeActivity.working ? 1 : 0,
      totalCount: 1,
      planStatus: 'executing',
      locked: false,
      pendingDecision: false,
    );

    final managerBubble = find.byKey(
      const ValueKey('office-actor-action-manager'),
    );

    for (final size in const [Size(1280, 800), Size(360, 640)]) {
      testWidgets(
        'bong bóng trên đầu trưởng phòng luôn 1 dòng, cắt dấu chấm lửng (${size.width.toInt()}x${size.height.toInt()})',
        (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final longAction =
              'Đang điều phối kế hoạch ${List.filled(40, 'rất_dài').join('/')}';
          await tester.pumpWidget(
            _wrap(
              size: size,
              disableAnimations: true,
              child: OfficeMapView(
                scene: sceneWithManager(
                  _managerActor(
                    activity: OfficeActivity.working,
                    tone: OfficeTone.on,
                    action: longAction,
                  ),
                ),
                onTaskTap: (_) {},
              ),
            ),
          );
          await tester.pump();

          expect(managerBubble, findsOneWidget);
          final text = tester.widget<Text>(
            find.descendant(of: managerBubble, matching: find.byType(Text)),
          );
          expect(text.data, longAction);
          expect(text.maxLines, 1);
          expect(text.softWrap, isFalse);
          expect(text.overflow, TextOverflow.ellipsis);
          expect(tester.getSize(managerBubble).width, lessThanOrEqualTo(150));
          expect(tester.getSize(managerBubble).height, lessThan(24));
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets(
      'khi nghỉ ngơi: trưởng phòng di chuyển qua 4 hoạt động NPC theo epoch và quay về bàn khi làm việc',
      (tester) async {
        const size = Size(1280, 800);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final layout = OfficeLayout();
        final idleScene = sceneWithManager(_managerActor());
        var fakeNow = DateTime.fromMillisecondsSinceEpoch(0);

        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: false,
            child: OfficeMapView(
              scene: idleScene,
              clock: () => fakeNow,
              onTaskTap: (_) {},
            ),
          ),
        );
        await tester.pump();

        OfficeActorSprite managerSprite() => tester.widget<OfficeActorSprite>(
          find.descendant(
            of: find.byKey(const ValueKey('office-actor-manager')),
            matching: find.byType(OfficeActorSprite),
          ),
        );

        final seenActions = <OfficeManagerIdleAction>{};
        for (var epoch = 0; epoch < 4; epoch++) {
          if (epoch > 0) {
            fakeNow = fakeNow.add(const Duration(seconds: kLoungeEpochSeconds));
            await tester.pump(const Duration(seconds: 1));
            await tester.pump(const Duration(seconds: 4));
          }
          final expected = resolveOfficeManagerIdleAssignment(
            layout,
            idleScene,
            epoch: epoch,
          )!;
          final sprite = managerSprite();
          expect(sprite.managerIdleAction, expected.action);
          expect(managerBubble, findsNothing);
          seenActions.add(expected.action);
        }
        expect(seenActions, equals(OfficeManagerIdleAction.values.toSet()));

        // Chuyển sang đang làm việc: trưởng phòng đi về bàn, tắt NPC nghỉ và hiện bong bóng hành động.
        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: false,
            child: OfficeMapView(
              scene: sceneWithManager(
                _managerActor(
                  activity: OfficeActivity.working,
                  tone: OfficeTone.on,
                  action: 'Đang gọi công cụ…',
                ),
              ),
              clock: () => fakeNow,
              onTaskTap: (_) {},
            ),
          ),
        );
        await tester.pump(const Duration(seconds: 4));

        expect(managerSprite().managerIdleAction, isNull);
        expect(managerSprite().actor.activity, OfficeActivity.working);
        expect(managerBubble, findsOneWidget);
        expect(find.text('Đang gọi công cụ…'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    test(
      'có nhân viên vào phòng nhận việc: trưởng phòng ngồi lại bàn làm việc',
      () {
        final layout = OfficeLayout();
        final withVisitor = sceneWithManager(
          _managerActor(),
          others: const [
            OfficeActor(
              id: 'task:brief',
              rank: OfficeRank.staff,
              taskId: 'brief',
              title: 'Nhận việc',
              role: 'backend',
              model: 'claude-cli:sonnet',
              provider: 'claude-cli',
              zone: OfficeZone.managerRoom,
              deskSlot: 0,
              activity: OfficeActivity.receivingBrief,
              tone: OfficeTone.on,
              visitActorId: 'manager',
            ),
          ],
        );
        expect(
          resolveOfficeManagerIdleAssignment(layout, withVisitor, epoch: 0),
          isNull,
        );
        final targets = resolveOfficeActorTargets(
          layout,
          withVisitor,
          epoch: 0,
        );
        expect(targets['manager'], layout.managerSeat);
      },
    );
  });

  group('PmPlanMapScreen — đồng bộ conversation:stream cho trưởng phòng', () {
    testWidgets(
      'nhận conversation:stream thì trưởng phòng làm việc + hiện action, kết thúc thì về nghỉ ngơi',
      (tester) async {
        const size = Size(1280, 800);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final plan = _plan(
          tasks: const [
            PmPlanTask(
              id: 't1',
              title: 'Task 1',
              role: 'coder',
              prompt: '',
              status: 'running',
            ),
          ],
        );
        final planCtrl = StreamController<dynamic>.broadcast();
        final childCtrl = StreamController<dynamic>.broadcast();
        final chatCtrl = StreamController<dynamic>.broadcast();
        final eventCtrl = StreamController<dynamic>.broadcast();
        final reconnectCtrl = StreamController<void>.broadcast();
        addTearDown(() async {
          await planCtrl.close();
          await childCtrl.close();
          await chatCtrl.close();
          await eventCtrl.close();
          await reconnectCtrl.close();
        });

        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: true,
            child: PmPlanMapScreen(
              serverAddress: 'http://127.0.0.1:8787',
              initialPlan: plan,
              repository: _FakeDelegationRepo(plan),
              planStream: planCtrl.stream,
              childStream: childCtrl.stream,
              chatStream: chatCtrl.stream,
              eventStream: eventCtrl.stream,
              connectEvents: reconnectCtrl.stream,
              currentModel: 'claude-cli:claude-sonnet-5-5',
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Chuyển sang chế độ Văn phòng.
        await tester.tap(find.text('Văn phòng'));
        await tester.pumpAndSettle();

        OfficeActor currentManager() => tester
            .widget<OfficeMapView>(find.byType(OfficeMapView))
            .scene
            .actors
            .singleWhere((a) => a.rank == OfficeRank.manager);

        expect(currentManager().activity, OfficeActivity.idle);
        expect(
          find.byKey(const ValueKey('office-actor-action-manager')),
          findsNothing,
        );

        // Phát conversation:stream đang gọi công cụ cho root-1.
        chatCtrl.add({
          'rootId': 'root-1',
          'stream': {
            'conversationId': 'root-1',
            'isRunning': true,
            'activeStepType': 'tool_use',
            'streamingText': '',
            'model': 'claude-cli:claude-sonnet-5-5',
          },
        });
        await tester.pump();
        await tester.pump();

        expect(currentManager().activity, OfficeActivity.working);
        expect(currentManager().action, 'Đang gọi công cụ…');
        expect(
          find.byKey(const ValueKey('office-actor-action-manager')),
          findsOneWidget,
        );
        expect(find.text('Đang gọi công cụ…'), findsOneWidget);

        // Kết thúc lượt (stream: null) -> quay lại nghỉ ngơi idle.
        chatCtrl.add({'rootId': 'root-1', 'stream': null});
        await tester.pump();
        await tester.pump();

        expect(currentManager().activity, OfficeActivity.idle);
        expect(currentManager().action, isEmpty);
        expect(
          find.byKey(const ValueKey('office-actor-action-manager')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });
}
