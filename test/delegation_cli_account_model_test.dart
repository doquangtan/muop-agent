import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/account_model.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_model_picker.dart';
import 'package:muop_agent/features/trash/domain/trash_entities.dart';

const _levels = ['low', 'medium', 'high'];
const _claudeMain = 'claude-cli:claude-sonnet-5-5-high';
const _claudeSb = 'claude-cli:claude-sonnet-5-5-high@sb-c1';
const _codexMain = 'codex:gpt-6-sol-high';
const _codexSb = 'codex:gpt-6-sol-high@sb-x1';
const _accountLabels = {'sb-c1': 'Claude Work', 'sb-x1': 'Codex Lab'};

/// Mở picker điều phối từ một nút; [onPicked] nhận id model đã chọn (hoặc null khi đóng).
Future<void> _pumpPickerLauncher(
  WidgetTester tester, {
  required List<String> models,
  required void Function(String?) onPicked,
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
              key: const ValueKey('open'),
              onPressed: () async {
                onPicked(
                  await showDelegationModelPicker(
                    context,
                    models: models,
                    labels: const {},
                    effortLevels: _levels,
                    existing: const {},
                    accountLabels: _accountLabels,
                  ),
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
}

void main() {
  test(
    'splitSandboxModel/qualifySandboxModel tách và ghép cho cả ba provider',
    () {
      final claude = splitSandboxModel(_claudeSb);
      expect(claude.base, _claudeMain);
      expect(claude.account, 'sb-c1');

      final codex = splitSandboxModel(_codexSb);
      expect(codex.base, _codexMain);
      expect(codex.account, 'sb-x1');

      // agy vẫn tách như cũ
      expect(
        splitSandboxModel('agy:gemini-4-neon-high@sb-dev').account,
        'sb-dev',
      );

      // Không có hậu tố, hậu tố `main`, hậu tố sai ký tự hoặc provider lạ: không có tài khoản
      expect(splitSandboxModel(_claudeMain).account, isNull);
      expect(splitSandboxModel('claude-cli:c@main').account, isNull);
      expect(splitSandboxModel('claude-cli:c@bad id').account, isNull);
      expect(splitSandboxModel('unknown:x@sb-1').account, isNull);

      expect(qualifySandboxModel(_claudeMain, 'sb-c1'), _claudeSb);
      expect(qualifySandboxModel(_codexSb, ''), _codexMain);
      expect(qualifySandboxModel(_codexMain, 'main'), _codexMain);
      expect(qualifySandboxModel('unknown:x', 'sb-1'), 'unknown:x');
    },
  );

  test(
    'sandboxModelsFromMeta nhận model Claude và Codex, bỏ id ngoài ba provider',
    () {
      final r = sandboxModelsFromMeta([
        {
          'accountId': 'sb-c1',
          'label': 'Claude Work',
          'modelIds': [_claudeMain, 'unknown:x'],
        },
        {
          'accountId': 'sb-x1',
          'label': 'Codex Lab',
          'modelIds': [_codexMain],
        },
      ]);
      expect(r.models, [_claudeSb, _codexSb]);
      expect(r.accountLabels, {'sb-c1': 'Claude Work', 'sb-x1': 'Codex Lab'});
    },
  );

  test('delegationModelMetaFromBody gộp model sandbox của ba provider, không trùng id', () {
    final meta = delegationModelMetaFromBody({
      'availableModels': [_claudeMain, 'agy:gemini-4-neon-high'],
      'agySandboxModels': [
        {
          'accountId': 'sb-dev',
          'label': 'Dev',
          'modelIds': ['agy:gemini-4-neon-high'],
        },
      ],
      'claudeSandboxModels': [
        {
          'accountId': 'sb-c1',
          'label': 'Claude Work',
          'modelIds': [_claudeMain],
        },
      ],
      'codexSandboxModels': [
        {
          'accountId': 'sb-x1',
          'label': 'Codex Lab',
          'modelIds': [_codexMain],
        },
      ],
    });
    expect(meta.models, [
      _claudeMain,
      'agy:gemini-4-neon-high',
      'agy:gemini-4-neon-high@sb-dev',
      _claudeSb,
      _codexSb,
    ]);
    expect(meta.accountLabels, {
      'sb-dev': 'Dev',
      'sb-c1': 'Claude Work',
      'sb-x1': 'Codex Lab',
    });
  });

  test('shortPmModelName bỏ hậu tố tài khoản của Claude và Codex', () {
    expect(shortPmModelName(_claudeSb), shortPmModelName(_claudeMain));
    expect(shortPmModelName(_claudeSb), 'Claude Sonnet 5.5 (High)');
    expect(shortPmModelName(_codexSb), shortPmModelName(_codexMain));
    expect(shortPmModelName(_codexSb), isNot(contains('@')));
    expect(
      shortPmModelName('agy:gemini-4-neon-high@sb-dev'),
      'Gemini 4 Neon (High)',
    );
  });

  test(
    'modelDisplayOf thêm nhãn tài khoản cho Claude và Codex, giữ mức suy nghĩ',
    () {
      for (final (sb, main, acc) in [
        (_claudeSb, _claudeMain, 'Claude Work'),
        (_codexSb, _codexMain, 'Codex Lab'),
      ]) {
        final base = modelDisplayOf(
          main,
          labels: const {},
          effortLevels: _levels,
        );
        final d = modelDisplayOf(
          sb,
          labels: const {},
          effortLevels: _levels,
          accountLabels: _accountLabels,
        );
        expect(base.name, isNot(contains('·')));
        expect(d.name, '${base.name} · $acc');
        expect(d.effort, 'High');
      }
    },
  );

  test('groupModelsWithAccounts tách nhóm sandbox Claude khỏi nhóm chính, nhãn có · tài khoản', () {
    final groups = groupModelsWithAccounts(
      [_claudeMain, _claudeSb],
      const {},
      effortLevels: _levels,
      accountLabels: _accountLabels,
    );
    expect(groups.length, 2);
    expect(groups.first.label, isNot(contains('·')));
    expect(groups.first.options.map((o) => o.id), [_claudeMain]);
    expect(groups.last.label, endsWith('· Claude Work'));
    expect(groups.last.options.map((o) => o.id), [_claudeSb]);
  });

  test(
    'effortOptionsForModel chỉ trả mức của đúng tài khoản Claude sandbox',
    () {
      final opts = effortOptionsForModel(
        _claudeSb,
        availableModels: const [
          _claudeMain,
          _claudeSb,
          'claude-cli:claude-sonnet-5-5-low@sb-c1',
        ],
        labels: const {},
        effortLevels: _levels,
      );
      expect(opts.map((o) => o.id), [
        'claude-cli:claude-sonnet-5-5-low@sb-c1',
        _claudeSb,
      ]);
    },
  );

  testWidgets(
    'Picker điều phối hiện model Claude sandbox trong nhóm Claude kèm nhãn tài khoản',
    (tester) async {
      String? picked;
      await _pumpPickerLauncher(
        tester,
        models: const [_claudeMain, _claudeSb, _codexMain],
        onPicked: (v) => picked = v,
      );
      expect(find.text('Claude (2)'), findsOneWidget);
      expect(find.text('Codex (1)'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('picker-model-dropdown-claude')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('· Claude Work').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('picker-option-$_claudeSb')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('picker-confirm-btn')));
      await tester.pumpAndSettle();
      expect(picked, _claudeSb);
    },
  );

  testWidgets(
    'Picker điều phối hiện model Codex sandbox trong nhóm Codex kèm nhãn tài khoản',
    (tester) async {
      String? picked;
      await _pumpPickerLauncher(
        tester,
        models: const [_claudeMain, _codexMain, _codexSb],
        onPicked: (v) => picked = v,
      );
      expect(find.text('Codex (2)'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('picker-cli-codex')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('picker-model-dropdown-codex')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('· Codex Lab').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('picker-option-$_codexSb')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('picker-confirm-btn')));
      await tester.pumpAndSettle();
      expect(picked, _codexSb);
    },
  );

  test('TrashConversation đọc accountId và accountLabel; tài khoản chính không có nhãn', () {
    final sb = TrashConversation.fromJson({
      'id': 'c2',
      'title': 'Sandbox',
      'projectName': 'p',
      'projectPath': '/p',
      'source': 'codex',
      'hiddenAt': '2026-12-28T00:00:00Z',
      'accountId': 'sb-x1',
      'accountLabel': 'Codex Lab',
    });
    expect(sb.isSandbox, isTrue);
    expect(sb.accountId, 'sb-x1');
    expect(sb.accountLabel, 'Codex Lab');

    final main = TrashConversation.fromJson({
      'id': 'c1',
      'title': 'Main',
      'projectName': 'p',
      'projectPath': '/p',
      'source': 'claude-cli',
      'hiddenAt': '2026-12-28T00:00:00Z',
    });
    expect(main.isSandbox, isFalse);
    expect(main.accountId, '');
    expect(main.accountLabel, '');
  });
}
