import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/account_model.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_model_picker.dart';

const _levels = ['low', 'medium', 'high'];
const _labels = {
  'agy:gemini-4-neon-high': 'Gemini 4 Neon (High)',
  'agy:gemini-4-neon-low': 'Gemini 4 Neon (Low)',
};

void main() {
  test('splitAccountModel/qualifyAccountModel khớp quy ước của server', () {
    final s = splitAccountModel('agy:gemini-4-neon-high@sb-dev');
    expect(s.base, 'agy:gemini-4-neon-high');
    expect(s.account, 'sb-dev');
    expect(splitAccountModel('agy:x').account, isNull);
    expect(splitAccountModel('agy:x@main').account, isNull);
    expect(splitAccountModel('claude-cli:c@sb-1').account, isNull);
    expect(qualifyAccountModel('agy:x', 'sb-1'), 'agy:x@sb-1');
    expect(qualifyAccountModel('agy:x@sb-1', ''), 'agy:x');
    expect(qualifyAccountModel('codex:g', 'sb-1'), 'codex:g');
  });

  test('sandboxModelsFromMeta dựng id có hậu tố và nhãn tài khoản', () {
    final r = sandboxModelsFromMeta([
      {
        'accountId': 'sb-dev',
        'label': 'Dev',
        'modelIds': ['agy:gemini-4-neon-high', 'agy:gemini-4-neon-low'],
      },
    ]);
    expect(r.models, [
      'agy:gemini-4-neon-high@sb-dev',
      'agy:gemini-4-neon-low@sb-dev',
    ]);
    expect(r.accountLabels, {'sb-dev': 'Dev'});
    expect(sandboxModelsFromMeta(null).models, isEmpty);
  });

  test('shortPmModelName bỏ hậu tố tài khoản', () {
    expect(
      shortPmModelName('agy:gemini-4-neon-high@sb-dev'),
      'Gemini 4 Neon (High)',
    );
  });

  test('modelDisplayOf thêm nhãn tài khoản và giữ mức suy nghĩ', () {
    final d = modelDisplayOf(
      'agy:gemini-4-neon-high@sb-dev',
      labels: _labels,
      effortLevels: _levels,
      accountLabels: const {'sb-dev': 'Dev'},
    );
    expect(d.name, endsWith('· Dev'));
    expect(d.effort, 'High');
  });

  test('effortOptionsForModel trả mức của đúng tài khoản', () {
    final opts = effortOptionsForModel(
      'agy:gemini-4-neon-high@sb-dev',
      availableModels: const [
        'agy:gemini-4-neon-high',
        'agy:gemini-4-neon-high@sb-dev',
        'agy:gemini-4-neon-low@sb-dev',
      ],
      labels: _labels,
      effortLevels: _levels,
    );
    expect(opts.map((o) => o.id), [
      'agy:gemini-4-neon-low@sb-dev',
      'agy:gemini-4-neon-high@sb-dev',
    ]);
  });

  testWidgets('Picker điều phối thêm được model của tài khoản Dev', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    String? picked;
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
                key: const ValueKey('open'),
                onPressed: () async {
                  picked = await showDelegationModelPicker(
                    context,
                    models: const [
                      'agy:gemini-4-neon-high',
                      'agy:gemini-4-neon-high@sb-dev',
                      'agy:gemini-4-neon-low@sb-dev',
                    ],
                    labels: _labels,
                    effortLevels: _levels,
                    existing: const {},
                    accountLabels: const {'sb-dev': 'Dev'},
                  );
                },
                child: const Text('Mở'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open')));
    await tester.pumpAndSettle();
    // Chọn nhóm model của Dev trong danh sách model của CLI Agy
    await tester.tap(find.byKey(const ValueKey('picker-model-dropdown-agy')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('· Dev').last);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('picker-option-agy:gemini-4-neon-low@sb-dev')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('picker-confirm-btn')));
    await tester.pumpAndSettle();
    expect(picked, 'agy:gemini-4-neon-low@sb-dev');
  });
}
