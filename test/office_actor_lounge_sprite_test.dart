import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_sprite.dart';

OfficeActor _loungeActor({
  String id = 'lounge-1',
  OfficeRank rank = OfficeRank.staff,
  String title = 'Nhân viên nghỉ',
  String provider = 'claude-cli',
  OfficeActivity activity = OfficeActivity.done,
  OfficeTone tone = OfficeTone.done,
}) {
  return OfficeActor(
    id: id,
    rank: rank,
    taskId: 't-lounge',
    title: title,
    role: 'frontend',
    model: '$provider:model',
    provider: provider,
    zone: OfficeZone.lounge,
    deskSlot: 0,
    activity: activity,
    tone: tone,
  );
}

Widget _wrap({
  required Widget child,
  Brightness brightness = Brightness.dark,
  bool disableAnimations = false,
}) {
  return MaterialApp(
    theme: buildAppTheme(seedColor: kDefaultThemeSeed, brightness: brightness),
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(800, 600),
        disableAnimations: disableAnimations,
      ),
      child: Scaffold(body: Center(child: child)),
    ),
  );
}

Future<Uint8List> _renderSpriteBytes({
  required OfficeActor actor,
  OfficeLoungeAction? loungeAction,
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
    loungeAction: loungeAction,
    faceLeft: faceLeft,
  );

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final beforeSaves = canvas.getSaveCount();
  painter.paint(canvas, Size(size, size));
  expect(
    canvas.getSaveCount(),
    beforeSaves,
    reason: 'save/restore phải cân bằng cho $loungeAction faceLeft=$faceLeft',
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(size.ceil(), size.ceil());
  final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  picture.dispose();
  phaseNotifier.dispose();
  return byteData!.buffer.asUint8List();
}

void main() {
  group('OfficeActorSprite phòng giải trí', () {
    testWidgets(
      'mỗi loungeAction dựng được không overflow và Semantics chứa nhãn tiếng Việt',
      (tester) async {
        final handle = tester.ensureSemantics();

        final expectedLabels = <OfficeLoungeAction, String>{
          OfficeLoungeAction.coffee: 'uống cà phê',
          OfficeLoungeAction.movie: 'xem phim',
          OfficeLoungeAction.chat: 'trò chuyện',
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
                  for (final action in OfficeLoungeAction.values)
                    OfficeActorSprite(
                      key: ValueKey('lounge-${action.name}'),
                      actor: _loungeActor(id: 'actor-${action.name}'),
                      loungeAction: action,
                    ),
                ],
              ),
            ),
          );
          await tester.pump();

          expect(
            find.byType(OfficeActorSprite),
            findsNWidgets(OfficeLoungeAction.values.length),
          );
          for (final entry in expectedLabels.entries) {
            expect(officeLoungeActionLabel(entry.key), equals(entry.value));
            expect(
              find.bySemanticsLabel(RegExp(entry.value)),
              findsOneWidget,
              reason:
                  'Semantics cho ${entry.key} ($brightness) phải chứa "${entry.value}"',
            );
          }
          expect(tester.takeException(), isNull);
        }
        handle.dispose();
      },
    );

    testWidgets('faceLeft lật ngang không lỗi ở mọi loungeAction và mọi rank', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          disableAnimations: true,
          child: Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final action in [null, ...OfficeLoungeAction.values])
                for (final faceLeft in [false, true])
                  for (final rank in [
                    OfficeRank.manager,
                    OfficeRank.staff,
                    OfficeRank.qc,
                  ])
                    OfficeActorSprite(
                      actor: _loungeActor(
                        id: '${rank.name}-${action?.name ?? 'none'}-$faceLeft',
                        rank: rank,
                      ),
                      loungeAction: action,
                      faceLeft: faceLeft,
                    ),
            ],
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    test('từng loungeAction và faceLeft vẽ dáng khác nhau và cân bằng save/restore', () async {
      final actor = _loungeActor();
      final plain = await _renderSpriteBytes(actor: actor);
      final coffeeRight = await _renderSpriteBytes(
        actor: actor,
        loungeAction: OfficeLoungeAction.coffee,
      );
      final coffeeLeft = await _renderSpriteBytes(
        actor: actor,
        loungeAction: OfficeLoungeAction.coffee,
        faceLeft: true,
      );
      final movieRight = await _renderSpriteBytes(
        actor: actor,
        loungeAction: OfficeLoungeAction.movie,
      );
      final movieLeft = await _renderSpriteBytes(
        actor: actor,
        loungeAction: OfficeLoungeAction.movie,
        faceLeft: true,
      );
      final chatRight = await _renderSpriteBytes(
        actor: actor,
        loungeAction: OfficeLoungeAction.chat,
      );
      final chatLeft = await _renderSpriteBytes(
        actor: actor,
        loungeAction: OfficeLoungeAction.chat,
        faceLeft: true,
      );

      // Mỗi tư thế nghỉ khác tư thế done mặc định và khác nhau đôi một.
      expect(coffeeRight, isNot(equals(plain)));
      expect(movieRight, isNot(equals(plain)));
      expect(chatRight, isNot(equals(plain)));
      expect(coffeeRight, isNot(equals(movieRight)));
      expect(movieRight, isNot(equals(chatRight)));
      expect(coffeeRight, isNot(equals(chatRight)));

      // faceLeft tạo ảnh lật ngang khác biệt với mặc định nhìn phải.
      expect(coffeeLeft, isNot(equals(coffeeRight)));
      expect(movieLeft, isNot(equals(movieRight)));
      expect(chatLeft, isNot(equals(chatRight)));

      // Kiểm tra chuyển động theo phase cho coffee và chat.
      final coffeeMid = await _renderSpriteBytes(
        actor: actor,
        loungeAction: OfficeLoungeAction.coffee,
        phase: 0.35,
      );
      final chatMid = await _renderSpriteBytes(
        actor: actor,
        loungeAction: OfficeLoungeAction.chat,
        phase: 0.25,
      );
      expect(coffeeMid, isNot(equals(coffeeRight)));
      expect(chatMid, isNot(equals(chatRight)));
    });

    testWidgets(
      'chạy ThrottledTicker khi bật animation và dừng hoàn toàn khi reduceMotion bật',
      (tester) async {
        for (final action in OfficeLoungeAction.values) {
          final actor = _loungeActor(id: 'anim-${action.name}');

          // Khi bật animation: ThrottledTicker tiến pha lên > 0.
          await tester.pumpWidget(
            _wrap(
              disableAnimations: false,
              child: OfficeActorSprite(
                key: ValueKey('sprite-${action.name}'),
                actor: actor,
                loungeAction: action,
                fps: 10,
              ),
            ),
          );
          final paintAnimated = tester.widget<CustomPaint>(
            find.byKey(ValueKey('office-actor-paint-${actor.id}')),
          );
          final painterAnimated =
              paintAnimated.painter! as OfficeActorSpritePainter;
          expect(painterAnimated.phase.value, 0.0);

          await tester.pump(const Duration(milliseconds: 400));
          expect(
            painterAnimated.phase.value,
            greaterThan(0.0),
            reason: '$action phải dùng ThrottledTicker khi bật animation',
          );

          // Khi bật reduceMotion: pha reset về 0, không còn animation lặp hay frame chờ.
          await tester.pumpWidget(
            _wrap(
              disableAnimations: true,
              child: OfficeActorSprite(
                key: ValueKey('sprite-${action.name}'),
                actor: actor,
                loungeAction: action,
                fps: 10,
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 800));
          final paintReduced = tester.widget<CustomPaint>(
            find.byKey(ValueKey('office-actor-paint-${actor.id}')),
          );
          final painterReduced =
              paintReduced.painter! as OfficeActorSpritePainter;
          expect(painterReduced.phase.value, 0.0);
          expect(tester.hasRunningAnimations, isFalse);
          expect(tester.binding.hasScheduledFrame, isFalse);
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets(
      'giữ nguyên hành vi cũ khi loungeAction == null hoặc activity khác done',
      (tester) async {
        final handle = tester.ensureSemantics();

        // 1. done + loungeAction == null: không chạy ticker, Semantics là Hoàn tất.
        final doneActor = _loungeActor(id: 'plain-done');
        await tester.pumpWidget(
          _wrap(
            disableAnimations: false,
            child: OfficeActorSprite(actor: doneActor, fps: 10),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));
        final donePaint = tester.widget<CustomPaint>(
          find.byKey(const ValueKey('office-actor-paint-plain-done')),
        );
        final donePainter = donePaint.painter! as OfficeActorSpritePainter;
        expect(donePainter.phase.value, 0.0);
        expect(find.bySemanticsLabel(RegExp('Hoàn tất')), findsOneWidget);

        // 2. working + loungeAction != null: không kích hoạt dáng nghỉ giải trí.
        final workingActor = _loungeActor(
          id: 'busy-worker',
          activity: OfficeActivity.working,
          tone: OfficeTone.on,
        );
        await tester.pumpWidget(
          _wrap(
            disableAnimations: true,
            child: OfficeActorSprite(
              actor: workingActor,
              loungeAction: OfficeLoungeAction.coffee,
            ),
          ),
        );
        await tester.pump();
        expect(find.bySemanticsLabel(RegExp('Đang làm việc')), findsOneWidget);
        expect(find.bySemanticsLabel(RegExp('uống cà phê')), findsNothing);
        expect(tester.takeException(), isNull);
        handle.dispose();
      },
    );

    testWidgets('chuyển đổi loungeAction qua lại đồng bộ ticker an toàn', (
      tester,
    ) async {
      final actor = _loungeActor(id: 'switch-lounge');

      await tester.pumpWidget(
        _wrap(
          disableAnimations: false,
          child: OfficeActorSprite(
            actor: actor,
            loungeAction: OfficeLoungeAction.coffee,
            fps: 10,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      final p1 =
          tester
                  .widget<CustomPaint>(
                    find.byKey(
                      const ValueKey('office-actor-paint-switch-lounge'),
                    ),
                  )
                  .painter!
              as OfficeActorSpritePainter;
      expect(p1.phase.value, greaterThan(0.0));

      // Đổi sang chat rồi về null -> ticker phải reset về 0 và dừng.
      await tester.pumpWidget(
        _wrap(
          disableAnimations: false,
          child: OfficeActorSprite(
            actor: actor,
            loungeAction: OfficeLoungeAction.chat,
            fps: 10,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      await tester.pumpWidget(
        _wrap(
          disableAnimations: false,
          child: OfficeActorSprite(actor: actor, fps: 10),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      final pNull =
          tester
                  .widget<CustomPaint>(
                    find.byKey(
                      const ValueKey('office-actor-paint-switch-lounge'),
                    ),
                  )
                  .painter!
              as OfficeActorSpritePainter;
      expect(pNull.phase.value, 0.0);
      expect(tester.hasRunningAnimations, isFalse);
      expect(tester.takeException(), isNull);
    });
  });
}
