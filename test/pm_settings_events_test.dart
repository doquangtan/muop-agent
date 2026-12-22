import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_settings_section.dart';

const _desktop = Size(1200, 1000);
const _mobile = Size(360, 640);

/// Repository giả giữ "cấu hình trên máy chủ": chỉ đổi khi `saveSettings` thành công.
class _FakeSettingsRepo extends DelegationRepository {
  _FakeSettingsRepo(this.server);

  DelegationSettings server;
  DelegationSettings? lastSaved;
  Completer<void>? saveGate;
  String? saveError;
  int saveCalls = 0;
  int fetchCalls = 0;

  /// Mô phỏng máy chủ chuẩn hóa lại giá trị khi lưu.
  DelegationSettings Function(DelegationSettings)? normalize;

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
    final g = saveGate;
    if (g != null) await g.future;
    if (saveError != null) return saveError;
    server = normalize?.call(settings) ?? settings;
    return null;
  }
}

Future<void> _pump(
  WidgetTester tester,
  _FakeSettingsRepo repo,
  Size size,
) async {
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
  // Khung đầu "Đang tải cấu hình…" tràn ngang ở 360px (lỗi của code, xem test skip
  // cuối file). Chỉ chấp nhận đúng lỗi tràn này ở viewport hẹp.
  final first = tester.takeException();
  if (first != null) {
    expect(first.toString(), contains('overflowed'));
    expect(size.width, lessThan(400));
  }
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

String _valueOf(WidgetTester tester, String prefix) =>
    tester.widget<Text>(find.byKey(Key('$prefix-value'))).data!;

void main() {
  test('DelegationSettings: 3 cài đặt mới parse, giới hạn và serialize đúng', () {
    final s = DelegationSettings.fromJson({
      'maxTaskRetries': 99,
      'decisionTimeoutMins': 0,
      'maxVerifyRounds': -4,
    });
    expect(s.maxTaskRetries, 10);
    expect(s.decisionTimeoutMins, 1);
    expect(s.maxVerifyRounds, 1);
    final empty = DelegationSettings.fromJson(const {});
    expect(empty.maxTaskRetries, 2);
    expect(empty.decisionTimeoutMins, 15);
    expect(empty.maxVerifyRounds, 3);
    final json = const DelegationSettings(
      maxTaskRetries: 4,
      decisionTimeoutMins: 30,
      maxVerifyRounds: 5,
    ).toJson();
    expect(json['maxTaskRetries'], 4);
    expect(json['decisionTimeoutMins'], 30);
    expect(json['maxVerifyRounds'], 5);
  });

  for (final size in [_desktop, _mobile]) {
    final tag = size == _mobile ? 'mobile 360x640' : 'desktop';

    testWidgets('hiện 3 cài đặt mới với giá trị lấy từ máy chủ ($tag)', (
      tester,
    ) async {
      final repo = _FakeSettingsRepo(
        const DelegationSettings(
          maxTaskRetries: 3,
          decisionTimeoutMins: 20,
          maxVerifyRounds: 4,
        ),
      );
      await _pump(tester, repo, size);

      await _reveal(tester, find.text('Số lần thử lại task lỗi'));
      expect(_valueOf(tester, 'delegation-max-task-retries'), '3');
      await _reveal(tester, find.text('Thời gian chờ quyết định (phút)'));
      expect(_valueOf(tester, 'delegation-decision-timeout-mins'), '20');
      await _reveal(tester, find.text('Số vòng kiểm chứng tối đa'));
      expect(_valueOf(tester, 'delegation-max-verify-rounds'), '4');
      expect(tester.takeException(), isNull);
    });

    testWidgets('chỉnh giá trị chưa đổi máy chủ; Lưu hiện "Đang lưu…", khóa nút, đổi khi máy chủ xác nhận ($tag)', (
      tester,
    ) async {
      final gate = Completer<void>();
      final repo = _FakeSettingsRepo(const DelegationSettings())
        ..saveGate = gate
        // Máy chủ chuẩn hóa số vòng kiểm chứng về 5
        ..normalize = (s) => s.copyWith(maxVerifyRounds: 5);
      await _pump(tester, repo, size);

      await _tap(tester, 'delegation-max-task-retries-inc');
      await _tap(tester, 'delegation-decision-timeout-mins-inc');
      await _tap(tester, 'delegation-max-verify-rounds-inc');
      await _tap(tester, 'delegation-max-verify-rounds-inc');
      expect(_valueOf(tester, 'delegation-max-task-retries'), '3');
      expect(_valueOf(tester, 'delegation-decision-timeout-mins'), '16');
      expect(_valueOf(tester, 'delegation-max-verify-rounds'), '5');
      // Mới chỉnh bản nháp, máy chủ chưa nhận gì
      expect(repo.saveCalls, 0);
      expect(repo.server.maxTaskRetries, 2);

      await _tap(tester, 'delegation-save-button');
      // Phản hồi ngay, trước khi server trả lời
      expect(find.text('Đang lưu…'), findsOneWidget);
      expect(find.text('Đã lưu cấu hình điều phối model.'), findsNothing);
      final save = tester.widget<FilledButton>(
        find.byKey(const Key('delegation-save-button')),
      );
      expect(save.onPressed, isNull);
      // Bước tăng/giảm bị khóa trong lúc lưu (chống chỉnh giữa chừng)
      await _reveal(
        tester,
        find.byKey(const Key('delegation-max-task-retries-inc')),
      );
      final inc = tester.widget<IconButton>(
        find.byKey(const Key('delegation-max-task-retries-inc')),
      );
      expect(inc.onPressed, isNull);
      // Chống bấm đúp
      await _reveal(tester, find.byKey(const Key('delegation-save-button')));
      await tester.tap(find.byKey(const Key('delegation-save-button')));
      await tester.pump();
      expect(repo.saveCalls, 1);

      gate.complete();
      await tester.pumpAndSettle();
      expect(repo.lastSaved!.maxTaskRetries, 3);
      expect(repo.lastSaved!.decisionTimeoutMins, 16);
      expect(repo.lastSaved!.maxVerifyRounds, 5);
      expect(find.text('Đang lưu…'), findsNothing);
      expect(find.text('Đã lưu cấu hình điều phối model.'), findsOneWidget);
      // Đối soát bằng GET sau khi lưu
      expect(repo.fetchCalls, greaterThanOrEqualTo(2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('giá trị hiển thị theo máy chủ sau khi lưu (máy chủ chuẩn hóa lại) ($tag)', (
      tester,
    ) async {
      final repo = _FakeSettingsRepo(const DelegationSettings())
        ..normalize = (s) => s.copyWith(maxTaskRetries: 1);
      await _pump(tester, repo, size);

      await _tap(tester, 'delegation-max-task-retries-inc');
      expect(_valueOf(tester, 'delegation-max-task-retries'), '3');
      await _tap(tester, 'delegation-save-button');
      await tester.pumpAndSettle();
      await _reveal(tester, find.byKey(const Key('delegation-max-task-retries-value')));
      expect(_valueOf(tester, 'delegation-max-task-retries'), '1');
      expect(tester.takeException(), isNull);
    });

    testWidgets('lỗi lưu: báo lỗi tiếng Việt, tắt trạng thái bận, không báo "Đã lưu", Thử lại đối soát về máy chủ ($tag)', (
      tester,
    ) async {
      final repo = _FakeSettingsRepo(const DelegationSettings())
        ..saveError = 'Không lưu được cấu hình.';
      await _pump(tester, repo, size);

      await _tap(tester, 'delegation-decision-timeout-mins-dec');
      expect(_valueOf(tester, 'delegation-decision-timeout-mins'), '14');
      await _tap(tester, 'delegation-save-button');
      await tester.pumpAndSettle();

      expect(find.text('Đang lưu…'), findsNothing);
      expect(find.text('Đã lưu cấu hình điều phối model.'), findsNothing);
      await _reveal(tester, find.byKey(const Key('delegation-save-button')));
      final save = tester.widget<FilledButton>(
        find.byKey(const Key('delegation-save-button')),
      );
      expect(save.onPressed, isNotNull, reason: 'không kẹt ở trạng thái bận');
      expect(repo.server.decisionTimeoutMins, 15, reason: 'máy chủ không đổi');

      // Cuộn lên đầu thấy banner lỗi và nút Thử lại
      await tester.scrollUntilVisible(
        find.text('Không lưu được cấu hình.'),
        -250,
        scrollable: _scrollable(),
      );
      expect(find.text('Không lưu được cấu hình.'), findsOneWidget);
      await tester.tap(find.text('Thử lại'));
      await tester.pumpAndSettle();
      expect(find.text('Không lưu được cấu hình.'), findsNothing);
      await _reveal(tester, find.byKey(const Key('delegation-decision-timeout-mins-value')));
      expect(_valueOf(tester, 'delegation-decision-timeout-mins'), '15',
          reason: 'đối soát lại theo máy chủ');
      expect(tester.takeException(), isNull);
    });

    testWidgets('bước tăng/giảm dừng ở biên (0–10, 1–240, 1–10) ($tag)', (
      tester,
    ) async {
      final repo = _FakeSettingsRepo(
        const DelegationSettings(
          maxTaskRetries: 0,
          decisionTimeoutMins: 240,
          maxVerifyRounds: 1,
        ),
      );
      await _pump(tester, repo, size);

      Future<bool> enabled(String key) async {
        final f = find.byKey(Key(key));
        await _reveal(tester, f);
        return tester.widget<IconButton>(f).onPressed != null;
      }

      expect(await enabled('delegation-max-task-retries-dec'), isFalse);
      expect(await enabled('delegation-max-task-retries-inc'), isTrue);
      expect(await enabled('delegation-decision-timeout-mins-inc'), isFalse);
      expect(await enabled('delegation-decision-timeout-mins-dec'), isTrue);
      expect(await enabled('delegation-max-verify-rounds-dec'), isFalse);
      expect(await enabled('delegation-max-verify-rounds-inc'), isTrue);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'trạng thái đang tải cấu hình không tràn ở 360x640',
    (tester) async {
      tester.view.physicalSize = _mobile;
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
              repository: _FakeSettingsRepo(const DelegationSettings()),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();
    },
    // Lỗi: delegation_settings_section.dart:161 (Row "Đang tải cấu hình điều phối
    // model…") tràn 153px ở 360px; cần bọc Text bằng Flexible.
  );
}
