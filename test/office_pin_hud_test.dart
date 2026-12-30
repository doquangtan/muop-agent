import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/perf/frame_governor.dart';
import 'package:muop_agent/core/perf/perf_runtime.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_sprite.dart';
import 'package:muop_agent/features/office_map/presentation/office_hud.dart';
import 'package:muop_agent/features/office_map/presentation/office_pin.dart';

OfficeActor _actor({
  String id = 'a1',
  OfficeRank rank = OfficeRank.staff,
  String title = 'Làm giao diện',
  String provider = 'claude-cli',
  OfficeActivity activity = OfficeActivity.working,
  OfficeTone tone = OfficeTone.on,
}) {
  return OfficeActor(
    id: id,
    rank: rank,
    taskId: 't1',
    title: title,
    role: 'frontend',
    model: '$provider:model',
    provider: provider,
    zone: OfficeZone.codingFloor,
    deskSlot: 0,
    activity: activity,
    tone: tone,
  );
}

Widget _wrap({
  required Widget child,
  Size size = const Size(1280, 800),
  Brightness brightness = Brightness.dark,
  bool disableAnimations = false,
  bool highContrast = false,
}) {
  return MaterialApp(
    theme: buildAppTheme(seedColor: kDefaultThemeSeed, brightness: brightness),
    home: MediaQuery(
      data: MediaQueryData(
        size: size,
        disableAnimations: disableAnimations,
        highContrast: highContrast,
      ),
      child: Scaffold(body: child),
    ),
  );
}

void main() {
  group('OfficePin', () {
    testWidgets('hiển thị đủ 5 tone, badge số đếm và Semantics tiếng Việt', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      var tapped = 0;

      await tester.pumpWidget(
        _wrap(
          disableAnimations: true,
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final tone in OfficeTone.values)
                OfficePin(
                  key: ValueKey('pin-${tone.name}'),
                  icon: Icons.meeting_room_outlined,
                  label: 'Phòng ${tone.name}',
                  tone: tone,
                  badgeCount: tone == OfficeTone.off ? 5 : null,
                  badgeText: tone == OfficeTone.on ? 'Hàng chờ 5' : null,
                  onTap: tone == OfficeTone.done ? () => tapped++ : null,
                ),
            ],
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(OfficePin), findsNWidgets(5));
      expect(find.byType(BackdropFilter), findsNothing);
      expect(find.text('5'), findsOneWidget);
      expect(find.text('Hàng chờ 5'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('office-pin-dashed-border')),
        findsOneWidget,
      );

      // Xác nhận Semantics tiếng Việt cho tone off kèm badge.
      expect(find.bySemanticsLabel('Phòng off, 5, Đang nghỉ'), findsOneWidget);
      expect(find.bySemanticsLabel('Phòng blocked, Bị chặn'), findsOneWidget);

      // Chạm vào pin có onTap.
      await tester.tap(find.byKey(const ValueKey('pin-done')));
      await tester.pump();
      expect(tapped, 1);

      expect(tester.takeException(), isNull);
      handle.dispose();
    });

    testWidgets(
      'đổi tone tại chỗ giữ nguyên AnimatedContainer, tắt motion đổi ngay',
      (tester) async {
        // Trường hợp bình thường (có animation).
        await tester.pumpWidget(
          _wrap(
            child: const Center(
              child: OfficePin(
                key: ValueKey('single-pin'),
                icon: Icons.code_rounded,
                label: 'Khu code',
                tone: OfficeTone.off,
              ),
            ),
          ),
        );
        final surfaceBefore = tester.element(
          find.byKey(const ValueKey('office-pin-surface')),
        );
        final animBefore = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('office-pin-surface')),
        );
        expect(animBefore.duration, greaterThan(Duration.zero));

        await tester.pumpWidget(
          _wrap(
            child: const Center(
              child: OfficePin(
                key: ValueKey('single-pin'),
                icon: Icons.code_rounded,
                label: 'Khu code',
                tone: OfficeTone.on,
              ),
            ),
          ),
        );
        final surfaceAfter = tester.element(
          find.byKey(const ValueKey('office-pin-surface')),
        );
        expect(identical(surfaceBefore, surfaceAfter), isTrue);
        expect(
          find.byKey(
            ValueKey(
              'office-pin-glyph-${OfficeTone.on.name}-${Icons.code_rounded.codePoint}',
            ),
          ),
          findsOneWidget,
        );
        await tester.pump(const Duration(milliseconds: 250));

        // Trường hợp reduceMotion bật: duration == Duration.zero, đổi ngay.
        await tester.pumpWidget(
          _wrap(
            disableAnimations: true,
            child: const Center(
              child: OfficePin(
                key: ValueKey('single-pin'),
                icon: Icons.code_rounded,
                label: 'Khu code',
                tone: OfficeTone.failed,
              ),
            ),
          ),
        );
        final animReduced = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('office-pin-surface')),
        );
        expect(animReduced.duration, Duration.zero);
        expect(
          find.byKey(
            ValueKey(
              'office-pin-glyph-${OfficeTone.failed.name}-${Icons.code_rounded.codePoint}',
            ),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('hỗ trợ cả dark và light theme không lỗi', (tester) async {
      for (final brightness in Brightness.values) {
        await tester.pumpWidget(
          _wrap(
            brightness: brightness,
            disableAnimations: true,
            child: const Center(
              child: OfficePin(
                icon: Icons.verified_outlined,
                label: 'Kiểm thử',
                tone: OfficeTone.done,
                badgeCount: 12,
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('12'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });
  });

  group('OfficeActorSprite', () {
    testWidgets(
      'vẽ đủ rank/provider/activity không overflow và dùng màu từ scheme',
      (tester) async {
        final actors = [
          _actor(
            id: 'mgr',
            rank: OfficeRank.manager,
            title: 'Trưởng phòng',
            provider: 'claude-cli',
            activity: OfficeActivity.idle,
            tone: OfficeTone.off,
          ),
          _actor(
            id: 'lead',
            rank: OfficeRank.leader,
            title: 'Trưởng nhóm',
            provider: 'agy',
            activity: OfficeActivity.handingOver,
          ),
          _actor(
            id: 'qc',
            rank: OfficeRank.qc,
            title: 'Kiểm thử',
            provider: 'codex',
            activity: OfficeActivity.inspecting,
          ),
          _actor(
            id: 'staff-work',
            rank: OfficeRank.staff,
            provider: 'claude-cli',
            activity: OfficeActivity.working,
          ),
          _actor(
            id: 'staff-walk',
            rank: OfficeRank.staff,
            provider: 'agy',
            activity: OfficeActivity.walkingToDesk,
          ),
          _actor(
            id: 'staff-deliver',
            rank: OfficeRank.staff,
            provider: 'codex',
            activity: OfficeActivity.delivering,
          ),
          _actor(
            id: 'staff-fail',
            rank: OfficeRank.staff,
            provider: 'claude-cli',
            activity: OfficeActivity.failed,
            tone: OfficeTone.failed,
          ),
          _actor(
            id: 'staff-done',
            rank: OfficeRank.staff,
            provider: 'agy',
            activity: OfficeActivity.done,
            tone: OfficeTone.done,
          ),
          _actor(
            id: 'asst',
            rank: OfficeRank.assistant,
            provider: '',
            activity: OfficeActivity.idle,
            tone: OfficeTone.off,
          ),
        ];

        await tester.pumpWidget(
          _wrap(
            disableAnimations: true,
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final actor in actors) OfficeActorSprite(actor: actor),
              ],
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(OfficeActorSprite), findsNWidgets(actors.length));
        expect(find.byType(BackdropFilter), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'working chạy ThrottledTicker khi bật animation và đứng yên khi reduceMotion',
      (tester) async {
        final worker = _actor(
          id: 'worker-anim',
          activity: OfficeActivity.working,
        );

        // Khi bật animation, phase tiến lên sau các tick.
        await tester.pumpWidget(
          _wrap(
            disableAnimations: false,
            child: Center(child: OfficeActorSprite(actor: worker, fps: 10)),
          ),
        );
        final paintAnimated = tester.widget<CustomPaint>(
          find.byKey(const ValueKey('office-actor-paint-worker-anim')),
        );
        final painterAnimated =
            paintAnimated.painter! as OfficeActorSpritePainter;
        expect(painterAnimated.phase.value, 0.0);

        await tester.pump(const Duration(milliseconds: 300));
        expect(painterAnimated.phase.value, greaterThan(0.0));

        // Khi reduceMotion bật, phase reset về 0 và không đổi dù thời gian trôi.
        await tester.pumpWidget(
          _wrap(
            disableAnimations: true,
            child: Center(child: OfficeActorSprite(actor: worker, fps: 10)),
          ),
        );
        await tester.pump(const Duration(milliseconds: 800));
        final paintReduced = tester.widget<CustomPaint>(
          find.byKey(const ValueKey('office-actor-paint-worker-anim')),
        );
        final painterReduced =
            paintReduced.painter! as OfficeActorSpritePainter;
        expect(painterReduced.phase.value, 0.0);
        expect(tester.hasRunningAnimations, isFalse);
        expect(tester.binding.hasScheduledFrame, isFalse);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('OfficeHud', () {
    for (final viewport in [const Size(1280, 800), const Size(360, 640)]) {
      final label = '${viewport.width.toInt()}x${viewport.height.toInt()}';

      testWidgets('bố cục 4 góc không overflow ở $label', (tester) async {
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var graphCalls = 0;
        var eventsCalls = 0;
        var filterCalls = 0;

        await tester.pumpWidget(
          _wrap(
            size: viewport,
            disableAnimations: true,
            child: OfficeHud(
              done: 3,
              total: 8,
              running: 2,
              planStatusLabel: 'Đang thực thi kế hoạch',
              locked: true,
              onShowGraph: () => graphCalls++,
              onShowEvents: () => eventsCalls++,
              onFilter: () => filterCalls++,
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(BackdropFilter), findsNothing);
        expect(find.text('3/8'), findsOneWidget);
        expect(find.text('2 đang chạy'), findsOneWidget);
        expect(find.text('Đang thực thi kế hoạch'), findsOneWidget);
        expect(find.text('Lọc'), findsOneWidget);
        expect(find.text('Chat đang khoá'), findsOneWidget);
        expect(find.text('Đồ thị'), findsOneWidget);
        expect(find.text('Nhật ký sự kiện'), findsOneWidget);

        // Xác nhận 4 góc đặt đúng vị trí.
        final topLeft = tester.getRect(
          find.byKey(const ValueKey('office-hud-top-left')),
        );
        final topRight = tester.getRect(
          find.byKey(const ValueKey('office-hud-top-right')),
        );
        final bottomLeft = tester.getRect(
          find.byKey(const ValueKey('office-hud-graph-button')),
        );
        final bottomRight = tester.getRect(
          find.byKey(const ValueKey('office-hud-events-button')),
        );
        expect(topLeft.left, lessThan(topRight.right));
        expect(topLeft.top, lessThan(bottomLeft.top));
        expect(bottomLeft.left, lessThan(bottomRight.left));
        expect(topRight.right, lessThanOrEqualTo(viewport.width));
        expect(bottomRight.right, lessThanOrEqualTo(viewport.width));

        await tester.tap(
          find.byKey(const ValueKey('office-hud-filter-button')),
        );
        await tester.tap(find.byKey(const ValueKey('office-hud-graph-button')));
        await tester.tap(
          find.byKey(const ValueKey('office-hud-events-button')),
        );
        await tester.pump();

        expect(filterCalls, 1);
        expect(graphCalls, 1);
        expect(eventsCalls, 1);
        expect(tester.takeException(), isNull);
      });

      testWidgets(
        'trạng thái busy hiện "Đang …" và khoá toàn bộ nút ở $label',
        (tester) async {
          tester.view.physicalSize = viewport;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          var graphCalls = 0;
          var eventsCalls = 0;
          var filterCalls = 0;

          await tester.pumpWidget(
            _wrap(
              size: viewport,
              disableAnimations: true,
              child: OfficeHud(
                done: 1,
                total: 4,
                running: 1,
                planStatusLabel: 'Đang chờ xử lý',
                locked: false,
                busy: true,
                busyLabel: 'Đang chuyển góc nhìn…',
                onShowGraph: () => graphCalls++,
                onShowEvents: () => eventsCalls++,
                onFilter: () => filterCalls++,
              ),
            ),
          );
          await tester.pump();

          expect(find.text('Chat đang khoá'), findsNothing);
          expect(find.text('Đang chuyển góc nhìn…'), findsOneWidget);
          expect(find.byType(ThrottledSpinner), findsOneWidget);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(tester.hasRunningAnimations, isFalse);

          // Bấm vào các nút khi busy không kích hoạt callback.
          await tester.tap(
            find.byKey(const ValueKey('office-hud-filter-button')),
          );
          await tester.tap(
            find.byKey(const ValueKey('office-hud-graph-button')),
          );
          await tester.tap(
            find.byKey(const ValueKey('office-hud-events-button')),
          );
          await tester.pump();

          expect(filterCalls, 0);
          expect(graphCalls, 0);
          expect(eventsCalls, 0);
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets('nhãn rỗng có chữ fallback tiếng Việt', (tester) async {
      await tester.pumpWidget(
        _wrap(
          disableAnimations: true,
          child: const OfficeHud(
            done: 0,
            total: 0,
            running: 0,
            planStatusLabel: '',
            locked: false,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Chưa rõ trạng thái'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'chip Chế độ nhẹ đổi Tự động / Nhẹ tại chỗ, có Semantics tiếng Việt và tôn trọng reduceMotion',
      (tester) async {
        final handle = tester.ensureSemantics();
        final changes = <PerfPreference>[];
        var current = PerfPreference.auto;

        Widget buildHud({
          required bool disableAnimations,
          PerfTier tier = PerfTier.high,
        }) {
          return _wrap(
            disableAnimations: disableAnimations,
            child: StatefulBuilder(
              builder: (context, setState) => OfficeHud(
                done: 2,
                total: 5,
                running: 1,
                planStatusLabel: 'Đang thực thi',
                locked: false,
                preferenceOverride: current,
                tierOverride: tier,
                onPreferenceChanged: (next) {
                  changes.add(next);
                  setState(() => current = next);
                },
              ),
            ),
          );
        }

        // Bật animation: AnimatedSwitcher có duration > 0 và giữ đúng chip tại chỗ.
        await tester.pumpWidget(buildHud(disableAnimations: false));
        expect(find.text('Tự động'), findsOneWidget);
        expect(
          find.bySemanticsLabel('Chế độ nhẹ: Tự động, chạm để bật Chế độ nhẹ'),
          findsOneWidget,
        );
        final chipElementBefore = tester.element(
          find.byKey(const ValueKey('office-hud-light-mode')),
        );
        final switcherAnim = tester.widget<AnimatedSwitcher>(
          find.descendant(
            of: find.byKey(const ValueKey('office-hud-light-mode')),
            matching: find.byType(AnimatedSwitcher),
          ),
        );
        expect(switcherAnim.duration, greaterThan(Duration.zero));

        await tester.tap(find.byKey(const ValueKey('office-hud-light-mode')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(changes, <PerfPreference>[PerfPreference.light]);
        expect(find.text('Nhẹ'), findsOneWidget);
        expect(
          find.bySemanticsLabel('Chế độ nhẹ: Nhẹ, chạm để chuyển sang Tự động'),
          findsOneWidget,
        );
        final chipElementAfter = tester.element(
          find.byKey(const ValueKey('office-hud-light-mode')),
        );
        expect(identical(chipElementBefore, chipElementAfter), isTrue);

        // Khi bật reduceMotion: đổi ngay với duration == Duration.zero.
        await tester.pumpWidget(buildHud(disableAnimations: true));
        final switcherReduced = tester.widget<AnimatedSwitcher>(
          find.descendant(
            of: find.byKey(const ValueKey('office-hud-light-mode')),
            matching: find.byType(AnimatedSwitcher),
          ),
        );
        expect(switcherReduced.duration, Duration.zero);

        await tester.tap(find.byKey(const ValueKey('office-hud-light-mode')));
        await tester.pump();
        // Chờ hiệu ứng gợn của InkWell kết thúc (không phải hoạt cảnh của chip).
        await tester.pumpAndSettle();
        expect(changes, <PerfPreference>[
          PerfPreference.light,
          PerfPreference.auto,
        ]);
        expect(find.text('Tự động'), findsOneWidget);
        expect(tester.hasRunningAnimations, isFalse);

        // Khi tự động bị hạ sang medium/low: hiện dấu chỉ 'Tự động · nhẹ'.
        for (final downgraded in const [PerfTier.medium, PerfTier.low]) {
          await tester.pumpWidget(
            buildHud(disableAnimations: true, tier: downgraded),
          );
          await tester.pump();
          expect(find.text('Tự động · nhẹ'), findsOneWidget);
          expect(
            find.byKey(const ValueKey('office-hud-light-mode-auto-dot')),
            findsOneWidget,
          );
          expect(
            find.bySemanticsLabel(
              'Chế độ nhẹ: Tự động, đang hạ nhẹ, chạm để bật Chế độ nhẹ',
            ),
            findsOneWidget,
          );
        }

        expect(tester.takeException(), isNull);
        handle.dispose();
      },
    );

    for (final viewport in const [Size(1280, 800), Size(360, 640)]) {
      final label = '${viewport.width.toInt()}x${viewport.height.toInt()}';
      testWidgets(
        'chip Chế độ nhẹ không tràn ngang và bị khoá khi busy ở $label',
        (tester) async {
          tester.view.physicalSize = viewport;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          var prefCalls = 0;
          await tester.pumpWidget(
            _wrap(
              size: viewport,
              disableAnimations: true,
              child: OfficeHud(
                done: 3,
                total: 8,
                running: 2,
                planStatusLabel: 'Đang thực thi kế hoạch',
                locked: true,
                busy: true,
                preferenceOverride: PerfPreference.auto,
                tierOverride: PerfTier.medium,
                onPreferenceChanged: (_) => prefCalls++,
              ),
            ),
          );
          await tester.pump();

          expect(find.text('Tự động · nhẹ'), findsOneWidget);
          final chipRect = tester.getRect(
            find.byKey(const ValueKey('office-hud-light-mode')),
          );
          expect(chipRect.right, lessThanOrEqualTo(viewport.width));

          await tester.tap(find.byKey(const ValueKey('office-hud-light-mode')));
          await tester.pump();
          expect(prefCalls, 0);
          expect(tester.takeException(), isNull);
        },
      );
    }
  });
}
