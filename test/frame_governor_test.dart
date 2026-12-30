import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/core/perf/frame_governor.dart';
import 'package:muop_agent/core/perf/perf_runtime.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';

FrameSample _smoothSample() => const FrameSample(
  buildMicros: 4000,
  rasterMicros: 6000,
  totalSpanMicros: 10000,
);

FrameSample _jankyBuildSample() => const FrameSample(
  buildMicros: 20000,
  rasterMicros: 6000,
  totalSpanMicros: 26000,
);

FrameSample _jankyRasterSample() => const FrameSample(
  buildMicros: 5000,
  rasterMicros: 19000,
  totalSpanMicros: 24000,
);

List<FrameSample> _repeat(int count, FrameSample sample) =>
    List<FrameSample>.filled(count, sample);

void main() {
  group('PerfQuality.forTier', () {
    test('trả về đúng bảng thông số cho high, medium, low', () {
      final high = PerfQuality.forTier(PerfTier.high);
      expect(high.spriteFps, 12);
      expect(high.walkFps, 24);
      expect(high.decorativeAnimations, isTrue);
      expect(high.showActorTags, isTrue);
      expect(high.maxBakeLevel, 2);

      final medium = PerfQuality.forTier(PerfTier.medium);
      expect(medium.spriteFps, 8);
      expect(medium.walkFps, 12);
      expect(medium.decorativeAnimations, isFalse);
      expect(medium.showActorTags, isTrue);
      expect(medium.maxBakeLevel, 1);

      final low = PerfQuality.forTier(PerfTier.low);
      expect(low.spriteFps, 4);
      expect(low.walkFps, 8);
      expect(low.decorativeAnimations, isFalse);
      expect(low.showActorTags, isFalse);
      expect(low.maxBakeLevel, 1);
    });
  });

  group('FrameGovernor', () {
    late DateTime clock;

    setUp(() {
      clock = DateTime(2026, 12, 30, 12, 0, 0);
    });

    test('không hạ mức khi chưa đủ 45 mẫu', () {
      final governor = FrameGovernor(now: () => clock);

      governor.addSamples(_repeat(44, _jankyBuildSample()));

      expect(governor.tier, PerfTier.high);
    });

    test('tính quá hạn đúng theo max(build, raster) > budget', () {
      final governor = FrameGovernor(
        budget: const Duration(microseconds: 16700),
        now: () => clock,
      );

      // Đúng bằng ngưỡng budget thì không bị tính quá hạn.
      governor.addSamples(
        _repeat(
          45,
          const FrameSample(
            buildMicros: 16700,
            rasterMicros: 16700,
            totalSpanMicros: 33400,
          ),
        ),
      );
      expect(governor.tier, PerfTier.high);

      // Quá hạn do raster vượt budget.
      governor.addSamples(_repeat(45, _jankyRasterSample()));
      expect(governor.tier, PerfTier.medium);
    });

    test(
      'hạ từng bậc khi giật kéo dài và chặn hạ liên tiếp bởi cooldown 6 giây',
      () {
        final changes = <PerfTier>[];
        final governor = FrameGovernor(now: () => clock);
        governor.listenable.addListener(() => changes.add(governor.tier));

        // 45 mẫu giật -> hạ một bậc high -> medium dù tỷ lệ quá hạn là 100%.
        governor.addSamples(_repeat(90, _jankyBuildSample()));
        expect(governor.tier, PerfTier.medium);
        expect(changes, <PerfTier>[PerfTier.medium]);

        // Trong cooldown 6 giây (mới qua 5 giây): không hạ tiếp.
        clock = clock.add(const Duration(seconds: 5));
        governor.addSamples(_repeat(45, _jankyBuildSample()));
        expect(governor.tier, PerfTier.medium);

        // Đúng 6 giây: hết cooldown, hạ tiếp medium -> low.
        clock = clock.add(const Duration(seconds: 1));
        governor.addSamples(_repeat(45, _jankyBuildSample()));
        expect(governor.tier, PerfTier.low);
        expect(changes, <PerfTier>[PerfTier.medium, PerfTier.low]);
      },
    );

    test('hạ khi đúng 25% mẫu quá hạn và không hạ khi dưới 25%', () {
      final governor = FrameGovernor(now: () => clock);

      // 11/45 = 24.44% < 25% -> giữ nguyên high.
      governor.addSamples(<FrameSample>[
        ..._repeat(11, _jankyBuildSample()),
        ..._repeat(34, _smoothSample()),
      ]);
      expect(governor.tier, PerfTier.high);

      // 12/48 = 25% >= 25% -> hạ xuống medium.
      governor.addSamples(<FrameSample>[
        _jankyBuildSample(),
        _smoothSample(),
        _smoothSample(),
      ]);
      expect(governor.tier, PerfTier.medium);
    });

    test('nâng lại từng bậc khi đủ 90 mẫu mượt (<=3%) và >= 10 giây', () {
      final governor = FrameGovernor(now: () => clock);

      // Đưa về low.
      governor.addSamples(_repeat(45, _jankyBuildSample()));
      expect(governor.tier, PerfTier.medium);
      clock = clock.add(const Duration(seconds: 6));
      governor.addSamples(_repeat(45, _jankyBuildSample()));
      expect(governor.tier, PerfTier.low);

      // Mới qua 9 giây: đủ 90 mẫu mượt nhưng chưa đủ 10 giây.
      clock = clock.add(const Duration(seconds: 9));
      governor.addSamples(_repeat(90, _smoothSample()));
      expect(governor.tier, PerfTier.low);

      // Qua 10 giây: nâng một bậc low -> medium.
      clock = clock.add(const Duration(seconds: 1));
      governor.addSamples(_repeat(1, _smoothSample()));
      expect(governor.tier, PerfTier.medium);

      // Cần thêm đủ 90 mẫu mới (cửa sổ đã bị xóa) và >= 10 giây mới lên high.
      clock = clock.add(const Duration(seconds: 10));
      governor.addSamples(_repeat(89, _smoothSample()));
      expect(governor.tier, PerfTier.medium);
      governor.addSamples(<FrameSample>[..._repeat(1, _smoothSample())]);
      expect(governor.tier, PerfTier.high);
    });

    test('không nâng vượt quá trần ceiling', () {
      final governor = FrameGovernor(
        ceiling: PerfTier.medium,
        now: () => clock,
      );
      expect(governor.tier, PerfTier.medium);

      governor.addSamples(_repeat(45, _jankyBuildSample()));
      expect(governor.tier, PerfTier.low);

      clock = clock.add(const Duration(seconds: 10));
      governor.addSamples(_repeat(90, _smoothSample()));
      expect(governor.tier, PerfTier.medium);

      // Mượt kéo dài thêm nữa vẫn không vượt medium.
      clock = clock.add(const Duration(seconds: 20));
      governor.addSamples(_repeat(90, _smoothSample()));
      expect(governor.tier, PerfTier.medium);
    });

    test('ngưỡng 3% khi nâng: 2/90 nâng được, 3/90 (3.33%) không nâng', () {
      final governor = FrameGovernor(now: () => clock);
      governor.addSamples(_repeat(45, _jankyBuildSample()));
      expect(governor.tier, PerfTier.medium);

      clock = clock.add(const Duration(seconds: 10));
      governor.addSamples(<FrameSample>[
        ..._repeat(3, _jankyBuildSample()),
        ..._repeat(87, _smoothSample()),
      ]);
      expect(governor.tier, PerfTier.medium);

      // Thay 1 mẫu quá hạn ở đầu cửa sổ bằng mẫu mượt -> 2/90 = 2.22% <= 3%.
      governor.addSamples(<FrameSample>[_smoothSample()]);
      expect(governor.tier, PerfTier.high);
    });

    test('không nhấp nháy khi dữ liệu dao động quanh ngưỡng', () {
      final changes = <PerfTier>[];
      final governor = FrameGovernor(now: () => clock);
      governor.listenable.addListener(() => changes.add(governor.tier));

      // Tỷ lệ quá hạn ~15% (nằm trong vùng trễ 3%..25%) kéo dài nhiều chu kỳ.
      for (var i = 0; i < 10; i++) {
        clock = clock.add(const Duration(seconds: 2));
        governor.addSamples(<FrameSample>[
          ..._repeat(3, _jankyBuildSample()),
          ..._repeat(17, _smoothSample()),
        ]);
      }
      expect(governor.tier, PerfTier.high);
      expect(changes, isEmpty);

      // Hạ xuống medium rồi dao động quanh ngưỡng 10% -> đứng yên ở medium.
      governor.addSamples(_repeat(45, _jankyBuildSample()));
      expect(governor.tier, PerfTier.medium);
      for (var i = 0; i < 10; i++) {
        clock = clock.add(const Duration(seconds: 3));
        governor.addSamples(<FrameSample>[
          ..._repeat(2, _jankyBuildSample()),
          ..._repeat(18, _smoothSample()),
        ]);
      }
      expect(governor.tier, PerfTier.medium);
      expect(changes, <PerfTier>[PerfTier.medium]);
    });
  });

  group('PerfRuntime', () {
    late Directory tempDir;
    late DateTime clock;
    late int registerCalls;
    late int unregisterCalls;
    FrameTimingsCallback? registeredCallback;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('muop_perf_test_');
      LocalConfigStore.testDirectoryOverride = tempDir;
      clock = DateTime(2026, 12, 30, 12, 0, 0);
      registerCalls = 0;
      unregisterCalls = 0;
      registeredCallback = null;

      PerfRuntime.resetForTest(
        now: () => clock,
        registerTimings: (cb) {
          registerCalls++;
          registeredCallback = cb;
        },
        unregisterTimings: (cb) {
          unregisterCalls++;
          if (identical(registeredCallback, cb)) {
            registeredCallback = null;
          }
        },
      );
    });

    tearDown(() async {
      await PerfRuntime.instance.flushPersistForTest();
      PerfRuntime.resetForTest();
      LocalConfigStore.resetForTest();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('chế độ light luôn ép tier low và quality low', () {
      final runtime = PerfRuntime.instance;
      expect(runtime.preference.value, PerfPreference.auto);
      expect(runtime.tier.value, PerfTier.high);
      expect(runtime.quality, PerfQuality.high);

      runtime.setPreference(PerfPreference.light);
      expect(runtime.preference.value, PerfPreference.light);
      expect(runtime.tier.value, PerfTier.low);
      expect(runtime.quality, PerfQuality.low);

      // Khi đang ở light, mẫu mượt không được nâng tier hiệu dụng.
      runtime.handleFrameSamples(_repeat(90, _smoothSample()));
      expect(runtime.tier.value, PerfTier.low);

      runtime.setPreference(PerfPreference.auto);
      expect(runtime.tier.value, PerfTier.high);
      expect(runtime.quality, PerfQuality.high);
    });

    test('lưu và nạp bền preference qua LocalConfigStore', () async {
      final runtime = PerfRuntime.instance;
      runtime.setPreference(PerfPreference.light);
      await runtime.flushPersistForTest();

      final file = File('${tempDir.path}/muop_agent_perf_config.json');
      expect(await file.exists(), isTrue);
      expect(await file.readAsString(), contains('"preference":"light"'));

      // Reset trạng thái RAM rồi nạp lại từ file.
      PerfRuntime.resetForTest(now: () => clock);
      expect(runtime.preference.value, PerfPreference.auto);
      await runtime.load();
      expect(runtime.preference.value, PerfPreference.light);
      expect(runtime.tier.value, PerfTier.low);
    });

    test(
      'nạp an toàn về auto khi file cấu hình hỏng hoặc sai định dạng',
      () async {
        final file = File('${tempDir.path}/muop_agent_perf_config.json');
        await file.writeAsString('{json-hong');

        await PerfRuntime.instance.load();
        expect(PerfRuntime.instance.preference.value, PerfPreference.auto);
        expect(PerfRuntime.instance.tier.value, PerfTier.high);

        await file.writeAsString('{"preference":"unknown"}');
        await PerfRuntime.instance.load();
        expect(PerfRuntime.instance.preference.value, PerfPreference.auto);
      },
    );

    test(
      'retain/release đếm tham chiếu, gắn/gỡ callback và đặt lại tier high',
      () {
        final runtime = PerfRuntime.instance;

        runtime.retain();
        expect(runtime.retainCount, 1);
        expect(registerCalls, 1);
        expect(registeredCallback, isNotNull);

        runtime.retain();
        expect(runtime.retainCount, 2);
        expect(registerCalls, 1);

        // Làm hạ tier khi đang được giữ.
        runtime.handleFrameSamples(_repeat(45, _jankyBuildSample()));
        expect(runtime.tier.value, PerfTier.medium);

        runtime.release();
        expect(runtime.retainCount, 1);
        expect(unregisterCalls, 0);
        expect(runtime.tier.value, PerfTier.medium);

        runtime.release();
        expect(runtime.retainCount, 0);
        expect(unregisterCalls, 1);
        expect(registeredCallback, isNull);
        expect(runtime.tier.value, PerfTier.high);

        // Gọi release thừa không gây lỗi hay âm bộ đếm.
        runtime.release();
        expect(runtime.retainCount, 0);
        expect(unregisterCalls, 1);
      },
    );

    test('ghi dòng tóm tắt ~5 giây khi bật cờ perf log', () {
      final logs = <String>[];
      PerfRuntime.resetForTest(
        now: () => clock,
        perfLogEnabled: true,
        logSink: logs.add,
        registerTimings: (_) {},
        unregisterTimings: (_) {},
      );

      final runtime = PerfRuntime.instance;
      runtime.retain();

      runtime.handleFrameSamples(<FrameSample>[
        _smoothSample(),
        _jankyBuildSample(),
      ]);
      expect(logs, isEmpty);

      clock = clock.add(const Duration(seconds: 5));
      runtime.handleFrameSamples(<FrameSample>[_smoothSample()]);

      expect(logs, hasLength(1));
      expect(logs.first, contains('tier=high'));
      expect(logs.first, contains('build=p50:'));
      expect(logs.first, contains('raster=p50:'));
      expect(logs.first, contains('overdue=33.3%'));

      runtime.release();
    });
  });
}
