import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_sprite.dart';
import 'package:muop_agent/features/office_map/presentation/office_map_view.dart';

OfficeScene _fullSnapshotScene() => const OfficeScene(
  actors: [
    OfficeActor(
      id: 'manager',
      rank: OfficeRank.manager,
      taskId: '',
      title: 'Trưởng phòng',
      role: 'coordinator',
      model: 'claude-cli:opus',
      provider: 'claude-cli',
      zone: OfficeZone.managerRoom,
      activity: OfficeActivity.idle,
      tone: OfficeTone.on,
    ),
    OfficeActor(
      id: 'task:lead',
      rank: OfficeRank.leader,
      taskId: 'lead',
      title: 'Kiến trúc API',
      role: 'lead',
      model: 'claude-cli:opus',
      provider: 'claude-cli',
      zone: OfficeZone.codingFloor,
      deskSlot: 0,
      activity: OfficeActivity.handingOver,
      tone: OfficeTone.on,
      visitActorId: 'task:sub',
    ),
    OfficeActor(
      id: 'task:sub',
      rank: OfficeRank.staff,
      taskId: 'sub',
      title: 'Màn hình chính',
      role: 'frontend',
      model: 'agy:pro',
      provider: 'agy',
      zone: OfficeZone.codingFloor,
      deskSlot: 1,
      activity: OfficeActivity.receivingBrief,
      tone: OfficeTone.on,
      visitActorId: 'task:lead',
    ),
    OfficeActor(
      id: 'task:dev1',
      rank: OfficeRank.staff,
      taskId: 'dev1',
      title: 'Tối ưu SQLite',
      role: 'backend',
      model: 'codex:gpt',
      provider: 'codex',
      zone: OfficeZone.codingFloor,
      deskSlot: 4,
      activity: OfficeActivity.working,
      tone: OfficeTone.on,
    ),
    OfficeActor(
      id: 'task:dev2',
      rank: OfficeRank.staff,
      taskId: 'dev2',
      title: 'Giao diện văn phòng',
      role: 'frontend',
      model: 'claude-cli:sonnet',
      provider: 'claude-cli',
      zone: OfficeZone.codingFloor,
      deskSlot: 7,
      activity: OfficeActivity.working,
      tone: OfficeTone.on,
    ),
    OfficeActor(
      id: 'task:dev3',
      rank: OfficeRank.staff,
      taskId: 'dev3',
      title: 'Đồng bộ Socket',
      role: 'backend',
      model: 'agy:pro',
      provider: 'agy',
      zone: OfficeZone.codingFloor,
      deskSlot: 9,
      activity: OfficeActivity.working,
      tone: OfficeTone.on,
    ),
    OfficeActor(
      id: 'task:review',
      rank: OfficeRank.staff,
      taskId: 'review',
      title: 'API phân quyền',
      role: 'backend',
      model: 'codex:gpt',
      provider: 'codex',
      zone: OfficeZone.codingFloor,
      deskSlot: 2,
      activity: OfficeActivity.awaitingReview,
      tone: OfficeTone.on,
    ),
    OfficeActor(
      id: 'task:qc',
      rank: OfficeRank.qc,
      taskId: 'qc',
      title: 'Kiểm thử tích hợp',
      role: 'tester',
      model: 'claude-cli:sonnet',
      provider: 'claude-cli',
      zone: OfficeZone.qcRoom,
      deskSlot: 0,
      activity: OfficeActivity.inspecting,
      tone: OfficeTone.on,
      visitActorId: 'task:review',
    ),
    OfficeActor(
      id: 'task:docs',
      rank: OfficeRank.staff,
      taskId: 'docs',
      title: 'Tài liệu bàn giao',
      role: 'docs',
      model: 'agy:pro',
      provider: 'agy',
      zone: OfficeZone.docsRoom,
      deskSlot: 0,
      activity: OfficeActivity.working,
      tone: OfficeTone.on,
    ),
    OfficeActor(
      id: 'task:auth',
      rank: OfficeRank.staff,
      taskId: 'auth',
      title: 'Xác thực OAuth',
      role: 'backend',
      model: 'claude-cli:sonnet',
      provider: 'claude-cli',
      zone: OfficeZone.lounge,
      deskSlot: 0,
      activity: OfficeActivity.done,
      tone: OfficeTone.done,
    ),
    OfficeActor(
      id: 'task:layout',
      rank: OfficeRank.staff,
      taskId: 'layout',
      title: 'Bố cục phòng',
      role: 'frontend',
      model: 'agy:pro',
      provider: 'agy',
      zone: OfficeZone.lounge,
      deskSlot: 1,
      activity: OfficeActivity.done,
      tone: OfficeTone.done,
    ),
    OfficeActor(
      id: 'task:api',
      rank: OfficeRank.qc,
      taskId: 'api',
      title: 'Kiểm thử API',
      role: 'tester',
      model: 'codex:gpt',
      provider: 'codex',
      zone: OfficeZone.lounge,
      deskSlot: 2,
      activity: OfficeActivity.done,
      tone: OfficeTone.done,
    ),
    OfficeActor(
      id: 'task:schema',
      rank: OfficeRank.leader,
      taskId: 'schema',
      title: 'Thiết kế schema',
      role: 'lead',
      model: 'claude-cli:opus',
      provider: 'claude-cli',
      zone: OfficeZone.lounge,
      deskSlot: 3,
      activity: OfficeActivity.done,
      tone: OfficeTone.done,
    ),
    OfficeActor(
      id: 'task:cache',
      rank: OfficeRank.staff,
      taskId: 'cache',
      title: 'Tối ưu bộ nhớ đệm',
      role: 'frontend',
      model: 'agy:pro',
      provider: 'agy',
      zone: OfficeZone.lounge,
      deskSlot: 4,
      activity: OfficeActivity.done,
      tone: OfficeTone.done,
    ),
    OfficeActor(
      id: 'task:logs',
      rank: OfficeRank.staff,
      taskId: 'logs',
      title: 'Ghi log sự kiện',
      role: 'backend',
      model: 'codex:gpt',
      provider: 'codex',
      zone: OfficeZone.lounge,
      deskSlot: 5,
      activity: OfficeActivity.done,
      tone: OfficeTone.done,
    ),
  ],
  lobbyQueueCount: 4,
  doneCount: 6,
  overflowCount: 0,
  runningCount: 6,
  totalCount: 16,
  planStatus: 'executing',
  locked: true,
  pendingDecision: false,
  loungeCount: 6,
);

void main() {
  final snapshotDir = Platform.environment['OFFICE_SNAPSHOT_DIR']?.trim();
  final writeSnapshots = snapshotDir != null && snapshotDir.isNotEmpty;
  var fontsLoaded = false;

  Future<void> loadSnapshotFontsIfAvailable() async {
    if (!writeSnapshots || fontsLoaded) return;
    fontsLoaded = true;
    final candidates = <String>[
      if ((Platform.environment['FLUTTER_ROOT'] ?? '').isNotEmpty)
        '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts',
      if ((Platform.environment['HOME'] ?? '').isNotEmpty)
        '${Platform.environment['HOME']}/flutter/bin/cache/artifacts/material_fonts',
    ];
    for (final dir in candidates) {
      final robotoRegular = File('$dir/Roboto-Regular.ttf');
      if (!robotoRegular.existsSync()) continue;
      final robotoLoader = FontLoader('Roboto');
      for (final name in const [
        'Roboto-Regular.ttf',
        'Roboto-Medium.ttf',
        'Roboto-Bold.ttf',
      ]) {
        final f = File('$dir/$name');
        if (f.existsSync()) {
          final bytes = await f.readAsBytes();
          robotoLoader.addFont(Future.value(ByteData.sublistView(bytes)));
        }
      }
      await robotoLoader.load();

      final iconsFile = File('$dir/MaterialIcons-Regular.otf');
      if (iconsFile.existsSync()) {
        final iconLoader = FontLoader('MaterialIcons');
        final bytes = await iconsFile.readAsBytes();
        iconLoader.addFont(Future.value(ByteData.sublistView(bytes)));
        await iconLoader.load();
      }
      return;
    }
  }

  final cases = <({Size size, Brightness brightness, String fileName})>[
    (
      size: const Size(1280, 800),
      brightness: Brightness.dark,
      fileName: 'office_1280x800.png',
    ),
    (
      size: const Size(360, 640),
      brightness: Brightness.dark,
      fileName: 'office_360x640.png',
    ),
    (
      size: const Size(1280, 800),
      brightness: Brightness.light,
      fileName: 'office_1280x800_light.png',
    ),
    (
      size: const Size(360, 640),
      brightness: Brightness.light,
      fileName: 'office_360x640_light.png',
    ),
  ];

  group('OfficeMapView render snapshot', () {
    for (final entry in cases) {
      final mode = entry.brightness == Brightness.dark ? 'tối' : 'sáng';
      final dim = '${entry.size.width.toInt()}x${entry.size.height.toInt()}';
      testWidgets('dựng cảnh đầy đủ ở $dim (chế độ $mode)', (tester) async {
        tester.view.physicalSize = entry.size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.runAsync(loadSnapshotFontsIfAvailable);

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: buildAppTheme(
              seedColor: kDefaultThemeSeed,
              brightness: entry.brightness,
            ),
            home: MediaQuery(
              data: MediaQueryData(size: entry.size, disableAnimations: true),
              child: RepaintBoundary(
                key: boundaryKey,
                child: Scaffold(
                  body: OfficeMapView(
                    scene: _fullSnapshotScene(),
                    planStatusLabel: 'Đang thực thi',
                    clock: () => DateTime.fromMillisecondsSinceEpoch(0),
                    onTaskTap: (_) {},
                    onShowGraph: () {},
                    onShowEvents: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(find.byType(OfficeMapView), findsOneWidget);
        expect(
          find.byKey(const ValueKey('office-actor-manager')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('office-actor-task:lead')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('office-actor-task:qc')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('office-actor-task:dev1')),
          findsOneWidget,
        );
        final loungeActions = <OfficeLoungeAction>{};
        for (final id in const [
          'auth',
          'layout',
          'api',
          'schema',
          'cache',
          'logs',
        ]) {
          final finder = find.byKey(ValueKey('office-actor-task:$id'));
          expect(finder, findsOneWidget);
          final sprite = tester.widget<OfficeActorSprite>(
            find.descendant(
              of: finder,
              matching: find.byType(OfficeActorSprite),
            ),
          );
          expect(sprite.loungeAction, isNotNull);
          loungeActions.add(sprite.loungeAction!);
        }
        expect(loungeActions, equals(OfficeLoungeAction.values.toSet()));
        expect(tester.takeException(), isNull);

        if (writeSnapshots) {
          final bytes = await tester.runAsync(() async {
            final boundary =
                boundaryKey.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary;
            final image = await boundary.toImage(pixelRatio: 1.0);
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            image.dispose();
            final png = data!.buffer.asUint8List();
            final dir = Directory(snapshotDir);
            await dir.create(recursive: true);
            final file = File('${dir.path}/${entry.fileName}');
            await file.writeAsBytes(png, flush: true);
            return png;
          });
          expect(bytes, isNotNull);
          expect(bytes!.length, greaterThan(1000));
          // Chữ ký đầu tệp PNG: 89 50 4E 47.
          expect(bytes.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);
        }
      });
    }
  });
}
