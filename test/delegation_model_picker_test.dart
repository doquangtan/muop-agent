import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_model_picker.dart';

/// Sheet "Thêm model" 3 bước: chọn CLI [Agy/Claude/Codex] → chọn Model → chọn mức suy nghĩ → Thêm.
const _models = [
  'claude-cli:claude-haiku-5-5-low',
  'claude-cli:claude-haiku-5-5-high',
  'agy:gemini-4-hydrogen-low',
  'agy:gemini-4-hydrogen-high',
  'codex:gpt-5.4-medium',
  'codex:gpt-5.4-high',
];

const _labels = {
  'claude-cli:claude-haiku-5-5-low': 'Claude Haiku 5.5 (Low)',
  'claude-cli:claude-haiku-5-5-high': 'Claude Haiku 5.5 (High)',
  'agy:gemini-4-hydrogen-low': 'Gemini Hydrogen (Low)',
  'agy:gemini-4-hydrogen-high': 'Gemini Hydrogen (High)',
  'codex:gpt-5.4-medium': 'GPT-5.4 (Medium)',
  'codex:gpt-5.4-high': 'GPT-5.4 (High)',
};

const _levels = ['low', 'medium', 'high', 'xhigh', 'max'];

void main() {
  /// Mở sheet bằng nút, trả về kết quả chọn vào [result]
  Future<void> openSheet(
    WidgetTester tester, {
    required List<String> models,
    Set<String> existing = const {},
    required void Function(String?) onResult,
  }) async {
    tester.view.physicalSize = const Size(900, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                key: const ValueKey('open-picker'),
                onPressed: () async {
                  final picked = await showDelegationModelPicker(
                    context,
                    models: models,
                    labels: _labels,
                    effortLevels: _levels,
                    existing: existing,
                  );
                  onResult(picked);
                },
                child: const Text('Mở'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open-picker')));
    await tester.pumpAndSettle();
  }

  testWidgets('hiển thị 3 bước: chọn CLI (Agy/Claude/Codex) → chọn Model → chọn mức suy nghĩ', (tester) async {
    await openSheet(tester, models: _models, onResult: (_) {});

    expect(find.text('Chọn CLI'), findsOneWidget);
    expect(find.byKey(const ValueKey('picker-cli-agy')), findsOneWidget);
    expect(find.byKey(const ValueKey('picker-cli-claude')), findsOneWidget);
    expect(find.byKey(const ValueKey('picker-cli-codex')), findsOneWidget);
    expect(find.text('Chọn mức suy nghĩ'), findsOneWidget);

    // Chuyển sang Claude -> chỉ hiện model Claude
    await tester.tap(find.byKey(const ValueKey('picker-cli-claude')));
    await tester.pumpAndSettle();
    expect(find.text('Claude Haiku 5.5'), findsOneWidget);
    expect(find.byKey(const ValueKey('picker-option-claude-cli:claude-haiku-5-5-low')), findsOneWidget);
    expect(find.byKey(const ValueKey('picker-option-claude-cli:claude-haiku-5-5-high')), findsOneWidget);

    // Chuyển sang Codex -> hiện model Codex
    await tester.tap(find.byKey(const ValueKey('picker-cli-codex')));
    await tester.pumpAndSettle();
    expect(find.text('GPT-5.4'), findsOneWidget);
    expect(find.byKey(const ValueKey('picker-option-codex:gpt-5.4-high')), findsOneWidget);
  });

  testWidgets('chọn CLI, mức suy nghĩ rồi bấm Thêm trả về đúng id model kèm mức', (tester) async {
    String? picked;
    await openSheet(tester, models: _models, onResult: (v) => picked = v);

    await tester.tap(find.byKey(const ValueKey('picker-cli-claude')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('picker-option-claude-cli:claude-haiku-5-5-high')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('picker-confirm-btn')));
    await tester.pumpAndSettle();

    expect(picked, 'claude-cli:claude-haiku-5-5-high');
  });

  testWidgets('tất cả mức đã thêm thì chip bị khóa và nút Thêm bị vô hiệu hóa', (tester) async {
    String? picked;
    var closed = false;
    await openSheet(
      tester,
      models: _models,
      existing: const {
        'agy:gemini-4-hydrogen-low',
        'agy:gemini-4-hydrogen-high',
      },
      onResult: (v) {
        picked = v;
        closed = true;
      },
    );

    expect(find.text('High · đã thêm'), findsOneWidget);
    expect(find.text('Low · đã thêm'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('picker-confirm-btn')));
    await tester.pumpAndSettle();

    expect(closed, isFalse);
    expect(picked, isNull);
  });

  test('bảng ưu tiên hiển thị tên nhóm và mức, không hiện id', () {
    final agy = modelDisplayOf(
      'agy:gemini-4-hydrogen-high',
      labels: _labels,
      effortLevels: _levels,
    );
    expect(agy.name, 'Gemini Hydrogen');
    expect(agy.effort, 'High');

    final claude = modelDisplayOf(
      'claude-cli:claude-haiku-5-5-low',
      labels: _labels,
      effortLevels: _levels,
    );
    expect(claude.name, 'Claude Haiku 5.5');
    expect(claude.effort, 'Low');
  });

  test('effortOptionsForModel trả về đủ các mức cùng nhóm', () {
    final opts = effortOptionsForModel(
      'agy:gemini-4-hydrogen-low',
      availableModels: _models,
      labels: _labels,
      effortLevels: _levels,
    );
    expect(opts.map((o) => o.id).toList(), [
      'agy:gemini-4-hydrogen-low',
      'agy:gemini-4-hydrogen-high',
    ]);
  });

  test('model không có hậu tố mức thì không có mức', () {
    final d = modelDisplayOf(
      'claude-cli:claude-sonnet-5-5',
      labels: const {},
      effortLevels: const [],
    );
    expect(d.effort, isNull);
    expect(d.name, isNotEmpty);
  });
}
