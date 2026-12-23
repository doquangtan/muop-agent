import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';

/// Mức suy luận của `codex app-server` (lấy từ `supportedReasoningEfforts`)
const List<String> _codexLevels = [
  'none',
  'minimal',
  'low',
  'medium',
  'high',
  'xhigh',
];

void main() {
  group('Codex: tách mức suy luận khỏi id model', () {
    test('nhận các mức riêng của Codex (none, minimal) dù không có trong danh sách dự phòng', () {
      final minimal = parseModelId('codex:gpt-6-sol-minimal');
      expect(minimal.groupId, 'codex:gpt-6-sol');
      expect(minimal.effort, 'minimal');

      final none = parseModelId('codex:gpt-6-sol-none');
      expect(none.groupId, 'codex:gpt-6-sol');
      expect(none.effort, 'none');
    });

    test('id Codex không có hậu tố mức là nhóm một lựa chọn', () {
      final parsed = parseModelId('codex:plain-model');
      expect(parsed.groupId, 'codex:plain-model');
      expect(parsed.effort, isNull);
    });

    test('tên model có dấu chấm và số (gpt-5.6-luna) không bị tách nhầm', () {
      final parsed = parseModelId('codex:gpt-5.6-luna');
      expect(parsed.groupId, 'codex:gpt-5.6-luna');
      expect(parsed.effort, isNull);
    });

    test('mức lạ do server gửi được giữ lại khi nằm trong danh sách mức của server', () {
      final parsed = parseModelId('codex:gpt-7-ultra', levels: const ['ultra']);
      expect(parsed.groupId, 'codex:gpt-7');
      expect(parsed.effort, 'ultra');
    });
  });

  group('Codex: gom nhóm và mức', () {
    test(
      'các mức của một model Codex nằm trong một nhóm, sắp từ none đến xhigh',
      () {
        final groups = groupModels(
          const [
            'codex:gpt-6-sol-xhigh',
            'codex:gpt-6-sol-low',
            'codex:gpt-6-sol-none',
            'codex:gpt-6-sol-high',
          ],
          const {'codex:gpt-6-sol-high': 'GPT-6 Sol (High)'},
          effortLevels: _codexLevels,
        );

        expect(groups.length, 1);
        final group = groups.single;
        expect(group.id, 'codex:gpt-6-sol');
        // Nhãn từ server bỏ phần "(High)" vì đó là mức
        expect(group.label, 'GPT 6 Sol');
        expect(group.options.map((o) => o.effort).toList(), [
          'none',
          'low',
          'high',
          'xhigh',
        ]);
        expect(group.hasEffortChoices, isTrue);
      },
    );

    test(
      'không có nhãn từ server thì nhãn nhóm lấy từ id, bỏ tiền tố codex:',
      () {
        final groups = groupModels(
          const ['codex:gpt-6-sol-medium'],
          const {},
          effortLevels: _codexLevels,
        );
        expect(groups.single.label, 'GPT 6 Sol');
      },
    );

    test('model Codex không có mức là nhóm không có lựa chọn mức', () {
      final groups = groupModels(
        const ['codex:plain-model'],
        const {'codex:plain-model': 'Plain Model'},
        effortLevels: _codexLevels,
      );
      expect(groups.single.hasEffortChoices, isFalse);
      expect(groups.single.label, 'Plain Model');
    });

    test('chuyển nhóm giữ nguyên mức hiện tại nếu nhóm mới có mức đó', () {
      final group = groupModels(
        const [
          'codex:gpt-6-sol-none',
          'codex:gpt-6-sol-low',
          'codex:gpt-6-sol-high',
          'codex:gpt-6-sol-xhigh',
        ],
        const {},
        effortLevels: _codexLevels,
      ).single;

      expect(group.preferredOption(currentEffort: 'xhigh').effort, 'xhigh');
    });

    test('mức hiện tại không có trong nhóm thì lấy medium, không có nữa thì lấy lựa chọn đầu', () {
      final group = groupModels(
        const [
          'codex:gpt-6-sol-none',
          'codex:gpt-6-sol-low',
          'codex:gpt-6-sol-high',
        ],
        const {},
        effortLevels: _codexLevels,
      ).single;

      // minimal không có trong nhóm, medium cũng không có → lựa chọn đầu (none)
      expect(group.preferredOption(currentEffort: 'minimal').effort, 'none');
      // Có medium thì lấy medium
      final withMedium = groupModels(
        const ['codex:gpt-6-sol-low', 'codex:gpt-6-sol-medium'],
        const {},
        effortLevels: _codexLevels,
      ).single;
      expect(
        withMedium.preferredOption(currentEffort: 'none').effort,
        'medium',
      );
    });

    test('nhãn mức được viết hoa chữ đầu, riêng xhigh thành XHigh', () {
      expect(ModelGroup.effortLabel('none'), 'None');
      expect(ModelGroup.effortLabel('minimal'), 'Minimal');
      expect(ModelGroup.effortLabel('xhigh'), 'XHigh');
    });
  });

  group('Codex: thứ tự khối trong menu chọn model', () {
    test(
      'Claude → Antigravity → Codex của máy chính, rồi cùng thứ tự của máy phụ',
      () {
        final groups = groupModels(
          const [
            'peer:codex:gpt-6-sol-high',
            'codex:gpt-6-sol-high',
            'agy:gemini-4-argon-low',
            'peer:agy:gemini-4-argon-low',
            'claude-cli:claude-sonnet-5-5',
            'peer:claude-cli:claude-haiku-5-5',
          ],
          const {},
          effortLevels: _codexLevels,
        );

        final sorted = sortModelGroupsForSelection(groups)
            .map((g) => g.id)
            .toList();

        expect(sorted, [
          'claude-cli:claude-sonnet-5-5',
          'agy:gemini-4-argon',
          'codex:gpt-6-sol',
          'peer:claude-cli:claude-haiku-5-5',
          'peer:agy:gemini-4-argon',
          'peer:codex:gpt-6-sol',
        ]);
      },
    );
  });
}
