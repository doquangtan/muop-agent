import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_settings_section.dart';

const _desktop = Size(1200, 1000);
const _mobile = Size(360, 640);

const _prefix = 'delegation-quota-ceiling';

/// Repository giả: `saveSettings` ghi lại đối tượng sẽ được serialize
/// (`DelegationRepository.saveSettings` gửi đúng `settings.toJson()`).
class _FakeRepo extends DelegationRepository {
  _FakeRepo(this.server);

  DelegationSettings server;
  DelegationSettings? lastSaved;
  Map<String, dynamic>? lastBody;
  Completer<void>? saveGate;
  String? saveError;
  int saveCalls = 0;
  int fetchCalls = 0;

  @override
  Future<DelegationSettings?> fetchSettings(String address) async {
    fetchCalls++;
    return server;
  }

  @override
  Future<DelegationModelMeta> fetchModelMeta(String address) async =>
      const DelegationModelMeta(models: ['claude-cli:claude-haiku-5-5-low']);

  @override
  Future<String?> saveSettings(
    String address,
    DelegationSettings settings,
  ) async {
    saveCalls++;
    lastSaved = settings;
    lastBody = settings.toJson();
    final g = saveGate;
    if (g != null) await g.future;
    if (saveError != null) return saveError;
    server = settings;
    return null;
  }
}

Future<void> _pump(WidgetTester tester, _FakeRepo repo, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      home: Scaffold(
        body: DelegationSettingsSection(
          serverAddress: 'localhost:8787',
          repository: repo,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _scrollable() => find.byType(Scrollable).first;

Future<void> _reveal(WidgetTester tester, Finder target) async {
  if (target.evaluate().isNotEmpty) {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    return;
  }
  try {
    await tester.scrollUntilVisible(target, 250, scrollable: _scrollable());
  } on StateError {
    await tester.scrollUntilVisible(target, -250, scrollable: _scrollable());
  }
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String key) async {
  final f = find.byKey(Key(key));
  await _reveal(tester, f);
  await tester.tap(f);
  await tester.pump();
}

String _label(WidgetTester tester) =>
    tester.widget<Text>(find.byKey(const Key('$_prefix-value'))).data!;

bool _enabled(WidgetTester tester, String suffix) {
  final f = find.byKey(Key('$_prefix-$suffix'));
  return tester.widget<IconButton>(f).onPressed != null;
}

void main() {
  group('DelegationSettings.coordinatorQuotaCeilingPct (model)', () {
    test('thiếu trường thì mặc định 0 (tắt)', () {
      final s = DelegationSettings.fromJson(const {});
      expect(s.coordinatorQuotaCeilingPct, 0);
      expect(const DelegationSettings().coordinatorQuotaCeilingPct, 0);
    });

    test('đọc đúng số hợp lệ và kẹp về 0..100', () {
      expect(
        DelegationSettings.fromJson(const {
          'coordinatorQuotaCeilingPct': 75,
        }).coordinatorQuotaCeilingPct,
        75,
      );
      expect(
        DelegationSettings.fromJson(const {
          'coordinatorQuotaCeilingPct': 150,
        }).coordinatorQuotaCeilingPct,
        100,
      );
      expect(
        DelegationSettings.fromJson(const {
          'coordinatorQuotaCeilingPct': -5,
        }).coordinatorQuotaCeilingPct,
        0,
      );
      expect(
        DelegationSettings.fromJson(const {
          'coordinatorQuotaCeilingPct': '40',
        }).coordinatorQuotaCeilingPct,
        40,
      );
    });

    test('toJson ghi đúng khóa camelCase và copyWith giữ/đổi giá trị', () {
      const s = DelegationSettings(coordinatorQuotaCeilingPct: 60);
      expect(s.toJson()['coordinatorQuotaCeilingPct'], 60);
      expect(s.copyWith(maxDepth: 2).coordinatorQuotaCeilingPct, 60);
      expect(
        s.copyWith(coordinatorQuotaCeilingPct: 20).coordinatorQuotaCeilingPct,
        20,
      );
      // Vòng đi về: toJson → fromJson giữ nguyên
      expect(
        DelegationSettings.fromJson(s.toJson()).coordinatorQuotaCeilingPct,
        60,
      );
    });
  });

  for (final size in [_desktop, _mobile]) {
    final tag = size == _mobile ? 'mobile 360x640' : 'desktop';

    testWidgets('nhãn 0 là "Tắt", giá trị khác là "N%" ($tag)', (tester) async {
      final repo = _FakeRepo(const DelegationSettings());
      await _pump(tester, repo, size);
      await _reveal(tester, find.text('Quota 5h còn lại tối thiểu (%)'));
      expect(_label(tester), 'Tắt');
      await _tap(tester, '$_prefix-inc');
      expect(_label(tester), '5%');
      await _tap(tester, '$_prefix-dec');
      expect(_label(tester), 'Tắt');
      expect(tester.takeException(), isNull);
    });

    testWidgets('tăng/giảm theo bước 5 và dừng ở biên 0..100 ($tag)', (
      tester,
    ) async {
      final repo = _FakeRepo(
        const DelegationSettings(coordinatorQuotaCeilingPct: 98),
      );
      await _pump(tester, repo, size);
      await _reveal(tester, find.text('Quota 5h còn lại tối thiểu (%)'));
      expect(_label(tester), '98%');
      // 98 + 5 bị kẹp về 100, sau đó nút tăng khóa
      await _tap(tester, '$_prefix-inc');
      expect(_label(tester), '100%');
      expect(_enabled(tester, 'inc'), isFalse);
      expect(_enabled(tester, 'dec'), isTrue);

      // Giảm 100 → 95 → ... → 0 (bước 5), nút giảm khóa ở 0
      for (var i = 0; i < 20; i++) {
        await _tap(tester, '$_prefix-dec');
      }
      expect(_label(tester), 'Tắt');
      expect(_enabled(tester, 'dec'), isFalse);
      expect(_enabled(tester, 'inc'), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Lưu gửi coordinatorQuotaCeilingPct; bận ngay, đối soát GET ($tag)', (
      tester,
    ) async {
      final gate = Completer<void>();
      final repo = _FakeRepo(const DelegationSettings())..saveGate = gate;
      await _pump(tester, repo, size);

      await _tap(tester, '$_prefix-inc');
      await _tap(tester, '$_prefix-inc');
      expect(_label(tester), '10%');
      expect(repo.saveCalls, 0, reason: 'bản nháp chưa lên máy chủ');

      await _tap(tester, 'delegation-save-button');
      // Phản hồi ngay, trước khi máy chủ trả lời
      expect(find.text('Đang lưu…'), findsOneWidget);
      final save = tester.widget<FilledButton>(
        find.byKey(const Key('delegation-save-button')),
      );
      expect(save.onPressed, isNull);
      // Bước tăng/giảm bị khóa trong lúc lưu
      await _reveal(tester, find.byKey(const Key('$_prefix-inc')));
      expect(
        tester.widget<IconButton>(find.byKey(const Key('$_prefix-inc'))).onPressed,
        isNull,
      );
      expect(repo.saveCalls, 1);
      expect(repo.lastBody!['coordinatorQuotaCeilingPct'], 10);

      gate.complete();
      await tester.pumpAndSettle();
      // Dòng trạng thái nằm cuối ListView (lazy): cuộn tới nút Lưu trước khi kiểm
      await _reveal(tester, find.byKey(const Key('delegation-save-button')));
      expect(find.text('Đang lưu…'), findsNothing);
      expect(find.text('Đã lưu cấu hình điều phối model.'), findsOneWidget);
      expect(repo.server.coordinatorQuotaCeilingPct, 10);
      expect(repo.fetchCalls, greaterThanOrEqualTo(2), reason: 'đối soát GET');
      expect(tester.takeException(), isNull);
    });

    testWidgets('lỗi lưu: không kẹt bận, giá trị máy chủ giữ nguyên ($tag)', (
      tester,
    ) async {
      final repo = _FakeRepo(const DelegationSettings())
        ..saveError = 'Không lưu được cấu hình.';
      await _pump(tester, repo, size);

      await _tap(tester, '$_prefix-inc');
      await _tap(tester, 'delegation-save-button');
      await tester.pumpAndSettle();

      await _reveal(tester, find.byKey(const Key('delegation-save-button')));
      expect(find.text('Đang lưu…'), findsNothing);
      expect(find.text('Đã lưu cấu hình điều phối model.'), findsNothing);
      await _reveal(tester, find.byKey(const Key('delegation-save-button')));
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('delegation-save-button')))
            .onPressed,
        isNotNull,
        reason: 'không kẹt ở trạng thái bận',
      );
      expect(repo.server.coordinatorQuotaCeilingPct, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('hiện giá trị từ máy chủ khi mở ($tag)', (tester) async {
      final repo = _FakeRepo(
        const DelegationSettings(coordinatorQuotaCeilingPct: 45),
      );
      await _pump(tester, repo, size);
      await _reveal(tester, find.text('Quota 5h còn lại tối thiểu (%)'));
      // Máy chủ không phải bội số của 5: nhãn vẫn hiện đúng số
      expect(_label(tester), '45%');
      expect(tester.takeException(), isNull);
    });
  }
}
